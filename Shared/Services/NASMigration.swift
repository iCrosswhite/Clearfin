//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Defaults
import Foundation

/// The Jellyfin and ClearFin servers moved from the Raspberry Pi to the NAS
/// (2026-12). Every install already has the Pi's addresses saved, so on first
/// launch of a build that knows about the move, rewrite them in place:
/// the saved Jellyfin connections and the ClearFin server addresses. Signed-in
/// users are kept, because the move keeps Jellyfin's own server ID.
///
/// Done once. Afterwards the addresses can be edited in Settings as usual.
enum NASMigration {

    /// Old host -> new host.
    static let hostMap: [String: String] = [
        "10.0.4.44": "10.0.4.71",
        "100.119.198.91": "100.66.46.75",
    ]

    private static let flag = "didMigrateToNAS-2026-12"

    static func runIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: flag) else { return }
        UserDefaults.standard.set(true, forKey: flag)

        // ClearFin server addresses (Settings).
        var addresses = Defaults[.clearFinServerAddresses]
        for index in addresses.indices {
            if let url = URL(string: addresses[index].urlString), let moved = moved(url) {
                addresses[index].urlString = moved.absoluteString
            }
        }
        Defaults[.clearFinServerAddresses] = addresses

        // Jellyfin connections of every saved server.
        for server in StoredValues[.Server.servers] {
            let connections = server.serverConnections.map { connection -> ServerConnection in
                guard let url = moved(connection.url) else { return connection }
                return ServerConnection(
                    id: connection.id,
                    name: connection.name,
                    url: url,
                    interface: connection.interface,
                    wifiSSIDs: connection.wifiSSIDs,
                    priority: connection.priority
                )
            }
            server.serverConnections = connections
        }
    }

    private static func moved(_ url: URL) -> URL? {
        guard let host = url.host, let newHost = hostMap[host],
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        components.host = newHost
        return components.url
    }
}
