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

/// Keeps this device in step with a parent's lock.
///
/// While the app is open it asks the ClearFin server every few seconds
/// whether this device is locked, and shows the lock screen (and stops any
/// video) while the answer is yes. The last answer is remembered on the
/// device: a locked Apple TV that loses its connection stays locked rather than
/// quietly unlocking, and a lock is in force from the first frame when the
/// app is opened.
@MainActor
final class DeviceLock {

    static let shared = DeviceLock()

    private static let cacheKey = "clearFinDeviceLockMessage"
    private static let defaultMessage = "A parent has locked this for now."

    private var timer: Timer?
    private var started = false

    func start() {
        guard !started else { return }
        started = true

        if let cached = UserDefaults.standard.string(forKey: Self.cacheKey) {
            ParentOverlay.shared.setLock(cached)
        }

        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.beginPolling() }
        }
        center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.stopPolling() }
        }
    }

    /// Apple TVs always check. A phone or iPad checks only while the Kids
    /// profile is in use, so a parent's phone isn't asking all day (or locked
    /// by a mistake) and a child's tablet is covered.
    private var shouldPoll: Bool {
        #if os(tvOS)
        true
        #else
        Container.shared.userSessionManager().currentSession?.user.username == ParentalGate.kidsUsername
        #endif
    }

    private func beginPolling() {
        stopPolling()
        check()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
    }

    private func stopPolling() {
        timer?.invalidate()
        timer = nil
    }

    private func check() {
        guard shouldPoll else {
            // Not a device we police right now; make sure a stale lock isn't left up.
            if ParentOverlay.shared.lockText != nil {
                apply(locked: false, message: nil)
            }
            return
        }

        Task {
            guard let status = await ClearFinService.lockStatus() else { return } // unreachable: keep what we had
            apply(locked: status.locked, message: status.message)
        }
    }

    private func apply(locked: Bool, message: String?) {
        if locked {
            let text = (message?.isEmpty == false ? message : nil) ?? Self.defaultMessage
            UserDefaults.standard.set(text, forKey: Self.cacheKey)
            ParentOverlay.shared.setLock(text)

            // A video must not keep playing behind the lock screen.
            let manager = Container.shared.userSessionManager()
            if manager.hasActivePlayback {
                manager.mediaPlayerManager?.stop()
            }
        } else {
            UserDefaults.standard.removeObject(forKey: Self.cacheKey)
            ParentOverlay.shared.setLock(nil)
        }
    }
}
