//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import CoreStore
import FactoryKit
import Foundation
import JellyfinAPI
import KeychainSwift
import Logging
import Pulse
import UIKit

extension SwiftfinStore.State {

    struct User: Hashable, Identifiable, Codable {
        let id: String
        let serverID: String
        let username: String
    }
}

extension UserState {

    typealias Key = StoredValues.Key

    var accessToken: String {
        get {
            // CORRECTION (2026-09): this used to `assertionFailure` here,
            // which is a hard crash in every Debug build — the build both
            // platforms actually run day to day. UserSessionManager now
            // catches the missing-token case earlier, in
            // `resolveStoredSession()`, and routes it to a normal sign-out
            // instead of letting it reach this getter. This fallback stays
            // defensive rather than fatal for any other path that reads a
            // token directly: an empty string fails authentication the same
            // way Release builds already handled this, which is a
            // re-login prompt, not a crash.
            //
            // CORRECTION (2026-09): that alone traded the crash for a new,
            // quieter failure — confirmed against the live server's own
            // logs ("Token is required. URL GET /socket") immediately
            // after a fresh sign-in that had *just* written this exact
            // token moments earlier in the same call chain. This looked
            // at first like the classic write/read race and got a small
            // bounded retry here as a defensive measure. It wasn't one:
            // instrumenting the write side (see the setter below) showed
            // `KeychainSwift.set` returning `false` with `lastResultCode
            // == errSecMissingEntitlement (-34018)` every single time,
            // immediately, no delay involved — a hard permission failure,
            // not a timing gap. Traced to the app having no
            // `keychain-access-groups` entitlement at all; see
            // `Swiftfin.entitlements`, added alongside this. The retry
            // stays as cheap insurance against any other transient cause,
            // but it was never what was actually failing here.
            let keychain = Container.shared.keychainService()
            let key = "\(id)-accessToken"

            for attempt in 0 ..< 3 {
                if let accessToken = keychain.get(key), accessToken.isNotEmpty {
                    return accessToken
                }

                if attempt < 2 {
                    Thread.sleep(forTimeInterval: 0.02)
                }
            }

            return ""
        }
        nonmutating set {
            let keychain = Container.shared.keychainService()
            let key = "\(id)-accessToken"

            if !keychain.set(newValue, forKey: key) {
                // See the DECISION above the getter: a `false` here has
                // been an actual permission failure (missing keychain
                // entitlement) at least once, not a fluke — worth a real
                // log line rather than failing silently, since every
                // caller downstream just sees an empty token with no clue
                // why.
                Logger.swiftfin().error(
                    "Failed to write keychain access token",
                    metadata: ["resultCode": .stringConvertible(keychain.lastResultCode)]
                )
            }
        }
    }

    var data: UserDto {
        get {
            StoredValues[.User.data(id: id)]
        }
        nonmutating set {
            StoredValues[.User.data(id: id)] = newValue
        }
    }

    var pin: String {
        get {
            guard let pin = Container.shared.keychainService().get("\(id)-pin") else {
                assertionFailure("pin missing in keychain")
                return ""
            }

            return pin
        }
        nonmutating set {
            Container.shared.keychainService().set(newValue, forKey: "\(id)-pin")
        }
    }

    var pinHint: String {
        get {
            StoredValues[.User.pinHint(id: id)]
        }
        nonmutating set {
            StoredValues[.User.pinHint(id: id)] = newValue
        }
    }

    var accessPolicy: LocalUserAccessPolicy {
        get {
            StoredValues[.User.accessPolicy(id: id)]
        }
        nonmutating set {
            StoredValues[.User.accessPolicy(id: id)] = newValue
        }
    }
}

extension UserState {

    /// Deletes the model that this state represents and
    /// all settings from `Defaults` `Keychain`, and `StoredValues`
    func delete() throws {
        var users = StoredValues[.User.users]
        users.removeAll { $0.id == id }
        StoredValues[.User.users] = users

        try deleteSettings()

        var servers = StoredValues[.Server.servers]
        if let index = servers.firstIndex(where: { $0.id == serverID }) {
            let currentServer = servers[index]

            servers[index] = ServerState(
                urls: currentServer.urls,
                currentURL: currentServer.currentURL,
                name: currentServer.name,
                id: currentServer.id,
                userIDs: currentServer.userIDs.filter { $0 != id }
            )

            StoredValues[.Server.servers] = servers
        }

        let keychain = Container.shared.keychainService()
        keychain.delete("\(id)-pin")
    }

    /// Deletes user settings from `UserDefaults` and `StoredValues`
    func deleteSettings() throws {
        try AnyStoredData.deleteAll(ownerID: id)
        UserDefaults.userSuite(id: id).removeAll()
    }

    /// Must pass the server to create a JellyfinClient
    /// with an access token
    func getUserData(server: ServerState) async throws -> UserDto {
        let client = JellyfinClient(
            configuration: .swiftfinConfiguration(url: server.effectiveServerURL, accessToken: accessToken),
            sessionConfiguration: .swiftfin,
            sessionDelegate: URLSessionProxyDelegate(logger: NetworkLogger.swiftfin())
        )

        let request = Paths.getCurrentUser
        let response = try await client.send(request)

        return response.value
    }

    @MainActor
    func updateUserData(server: ServerState) async throws {
        let users = StoredValues[.User.users]
        guard let currentUser = users.first(where: { $0.id == id }) else { return }

        let userData = try await getUserData(server: server)
        let updatedUsername = userData.name ?? currentUser.username

        let updatedUser = UserState(
            id: currentUser.id,
            serverID: currentUser.serverID,
            username: updatedUsername
        )

        StoredValues[.User.users] = users.map { $0.id == id ? updatedUser : $0 }
        StoredValues[.User.data(id: currentUser.id)] = userData
    }

    func profileImageSource(
        client: JellyfinClient
    ) -> ImageSource {
        ImageSource(
            url: client.url(
                with: Paths.getUserImage(
                    parameters: Paths.GetUserImageParameters(
                        userID: id,
                        tag: data.primaryImageTag
                    )
                )
            )
        )
    }
}
