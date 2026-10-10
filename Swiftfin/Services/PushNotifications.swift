//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import FactoryKit
import Foundation
import UIKit
import UserNotifications

/// Lets the ClearFin server send this phone "Master Bedroom Apple TV is
/// watching …" notifications.
///
/// DECISION (2026-10): only an adult's phone is registered. If the signed-in
/// profile is the Kids one, this phone is taken off the list instead, so a
/// child holding a parent's phone doesn't get (or hide) the household's
/// viewing alerts. Registration is re-checked every time the app comes to the
/// front, since the profile can change between launches.
enum PushRegistration {

    private static let tokenKey = "clearFinPushDeviceToken"

    private static var token: String? {
        get { UserDefaults.standard.string(forKey: tokenKey) }
        set { UserDefaults.standard.set(newValue, forKey: tokenKey) }
    }

    /// Asks for permission (the system only prompts once) and, if granted,
    /// asks Apple for this phone's push address.
    @MainActor
    static func start() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            DispatchQueue.main.async {
                UIApplication.shared.registerForRemoteNotifications()
            }
        }
    }

    static func didReceive(deviceToken data: Data) {
        token = data.map { String(format: "%02x", $0) }.joined()
        Task { await sync() }
    }

    /// Tells the server whether this phone should get notifications right now.
    static func sync() async {
        guard let token,
              let username = Container.shared.currentUserSession()?.user.username
        else { return }

        let wanted = username != ParentalGate.kidsUsername
        guard let url = URL(string: ClearFinService.baseURLString + (wanted ? "/api/push/register" : "/api/push/unregister")) else {
            return
        }

        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Debug builds are signed for Apple's test push service, store builds for the real one.
        #if DEBUG
        let environment = "sandbox"
        #else
        let environment = "production"
        #endif
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["token": token, "env": environment])
        _ = try? await URLSession.shared.data(for: request)
    }
}
