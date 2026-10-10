//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import UIKit
import UserNotifications

/// Exists only so iOS can wake the app when a background download finishes.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // A movie being downloaded ahead for a slow connection leaves its
        // copy on disk if the app was killed mid-movie; clear it out.
        PrefetchProxy.clearStaleFiles()

        // "An Apple TV is watching …" notifications.
        UNUserNotificationCenter.current().delegate = self
        PushRegistration.start()
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { await PushRegistration.sync() }
        }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushRegistration.didReceive(deviceToken: deviceToken)
    }

    /// Show the banner even when the app is open.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        // Touching `shared` also recreates the session, which is what makes
        // the system deliver the finished transfers.
        BackgroundTransfers.shared.backgroundCompletionHandler = completionHandler
    }
}
