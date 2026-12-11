//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import CoreStore
import Defaults
import FactoryKit
import Foundation
import JellyfinAPI
import Pulse

extension SwiftfinStore.State {

    struct Server: Hashable, Identifiable, Codable {

        @available(*, message: "Use connections instead")
        let urls: Set<URL>
        @available(*, message: "Use connections instead")
        let currentURL: URL
        let name: String
        let id: String
        let userIDs: [String]

        /// - Note: Since this is created from a server, it does not
        ///         have a user access token.
        var client: JellyfinClient {
            JellyfinClient(
                configuration: .swiftfinConfiguration(url: effectiveServerURL),
                sessionConfiguration: .swiftfin,
                sessionDelegate: URLSessionProxyDelegate(logger: NetworkLogger.swiftfin())
            )
        }
    }
}

extension ServerState {

    var activeServerConnection: ServerConnection? {
        get {
            let connections = serverConnections
            let activeConnectionID = StoredValues[.Server.activeConnectionID(id: id)]

            if activeConnectionID.isNotEmpty,
               let connection = connections.first(where: { $0.id == activeConnectionID })
            {
                return connection
            }

            let normalizedCurrentURL = currentURL.normalizedServerConnectionURL ?? currentURL
            return connections.first { $0.url == normalizedCurrentURL } ?? connections.first
        }
        nonmutating set {
            StoredValues[.Server.activeConnectionID(id: id)] = newValue?.id ?? .empty
        }
    }

    /// Deletes the model that this state represents and
    /// all settings from `StoredValues`.
    func delete() throws {
        let users = StoredValues[.User.users]
            .filter { $0.serverID == id }

        for user in users {
            try AnyStoredData.deleteAll(ownerID: user.id)
        }
        try AnyStoredData.deleteAll(ownerID: id)
        UserDefaults.userSuite(id: id).removeAll()

        var storedUsers = StoredValues[.User.users]
        storedUsers.removeAll { $0.serverID == id }
        StoredValues[.User.users] = storedUsers

        var servers = StoredValues[.Server.servers]
        servers.removeAll { $0.id == id }
        StoredValues[.Server.servers] = servers

        for user in users {
            UserDefaults.userSuite(id: user.id).removeAll()
        }
    }

    var effectiveServerURL: URL {
        activeServerConnection?.url ?? currentURL
    }

    /// DECISION (2026-10): the household reaches the Pi away from home over
    /// Tailscale, at a fixed tailnet address. Rather than ask everyone to
    /// add that as a second connection by hand, a server that lives on the
    /// home network gets it added once, after its home address, with
    /// automatic switching turned on — at home the home address answers
    /// first; anywhere else it falls through to Tailscale. Done once per
    /// server (remembered), so removing it later in Settings sticks.
    static let tailscaleHost = "100.66.46.75" // the NAS (was the Pi, 100.119.198.91)

    func ensureTailscaleConnection() {
        let flag = "didSeedTailscaleConnection-\(id)"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }

        var connections = ensureServerConnections()
        let isHomeServer = connections.contains { $0.url.host?.hasPrefix("10.0.") == true }
        guard isHomeServer else { return }

        UserDefaults.standard.set(true, forKey: flag)

        guard !connections.contains(where: { $0.url.host == Self.tailscaleHost }),
              let url = URL(string: "http://\(Self.tailscaleHost):8096")
        else { return }

        connections.append(
            ServerConnection(
                id: UUID().uuidString,
                name: "Tailscale",
                url: url,
                interface: .any,
                priority: connections.count
            )
        )
        serverConnections = connections
        isAutoSwitchEnabled = true
        Defaults[.Experimental.serverConnectionAutoSwitch] = true
    }

    func ensureServerConnections() -> [ServerConnection] {
        let connections = StoredValues[.Server.connections(id: id)]
        guard connections.isEmpty else { return ServerConnection.ordered(connections) }

        let defaultConnections = defaultServerConnections
        serverConnections = defaultConnections
        return defaultConnections
    }

    func getPublicSystemInfo() async throws -> PublicSystemInfo {

        let request = Paths.getPublicSystemInfo
        let response = try await client.send(request)

        return response.value
    }

    func hasServerConnection(url: URL) -> Bool {
        let normalizedURL = url.normalizedServerConnectionURL ?? url
        return serverConnections.contains { $0.url == normalizedURL }
    }

    var isAutoSwitchEnabled: Bool {
        get {
            StoredValues[.Server.isAutoSwitchEnabled(id: id)]
        }
        nonmutating set {
            StoredValues[.Server.isAutoSwitchEnabled(id: id)] = newValue
        }
    }

    /// Upstream Swiftfin compares the connected server's version against
    /// `client.version` from the JellyfinAPI SDK package, which tracks the
    /// Jellyfin API spec the SDK was generated against — not this app's own
    /// version. That produces a false "incompatible" warning for Clearfin,
    /// which targets one specific, already-confirmed-working family server
    /// (Jellyfin 10.11.11). Since Clearfin isn't distributed for arbitrary
    /// servers, this check isn't meaningful here — always report compatible.
    var isVersionCompatible: Bool {
        true
    }

    var serverConnections: [ServerConnection] {
        get {
            let connections = StoredValues[.Server.connections(id: id)]

            guard connections.isNotEmpty else {
                return defaultServerConnections
            }

            return ServerConnection.ordered(connections)
        }
        nonmutating set {
            StoredValues[.Server.connections(id: id)] = ServerConnection.ordered(newValue, preservingOrder: true)
        }
    }

    var splashScreenImageSource: ImageSource {
        ImageSource(url: client.url(with: Paths.getSplashscreen()))
    }

    private var defaultServerConnections: [ServerConnection] {
        let urls = [currentURL] + self.urls
            .subtracting([currentURL])
            .sorted(using: \.absoluteString)

        return urls.enumerated().map { index, url in
            let normalizedURL = url.normalizedServerConnectionURL ?? url

            return ServerConnection(
                id: UUID().uuidString,
                name: url == currentURL ? L10n.currentURL : normalizedURL.absoluteString,
                url: normalizedURL,
                interface: .any,
                priority: index
            )
        }
    }

    @MainActor
    func updateServerInfo() async throws {
        let servers = StoredValues[.Server.servers]
        guard let currentServer = servers.first(where: { $0.id == id }) else { return }

        let publicInfo = try await getPublicSystemInfo()
        let updatedName = publicInfo.serverName ?? currentServer.name

        let updatedServer = ServerState(
            urls: currentServer.urls,
            currentURL: currentServer.currentURL,
            name: updatedName,
            id: currentServer.id,
            userIDs: currentServer.userIDs
        )

        StoredValues[.Server.servers] = servers.map { $0.id == id ? updatedServer : $0 }
        StoredValues[.Server.publicInfo(id: currentServer.id)] = publicInfo
    }
}
