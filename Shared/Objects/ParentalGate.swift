//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import FactoryKit
import Foundation

/// Checks an adult's PIN before letting settings that protect the Kids
/// profile be changed.
///
/// DECISION (2026-09): the sign-out settings needed a lock.
///
/// Advanced settings hang off the profile picker's toolbar, which is reached
/// *before* anyone signs in — so they were editable by whoever picked up the
/// remote. That made the sign-out controls self-defeating: a child could set
/// the background interval to two hours (or turn sign-out off entirely), wait
/// for an adult to use the app, and then walk straight into that session with
/// filtering disabled. The protection was guarding the front door while its
/// own key sat on the porch.
///
/// This deliberately checks the PIN directly rather than going through
/// `LocalUserAuthenticationAction`. That machinery authenticates *a specific
/// user* as part of signing them in; here nobody is signing in, and the only
/// question is "does the person holding the remote know a grown-up's PIN".
enum ParentalGate {

    /// The Kids profile's Jellyfin username.
    ///
    /// Also consulted by `AVMediaPlayerProxy` to force filtered playback.
    /// Shared here so the two places that define who counts as a child can't
    /// drift apart.
    static let kidsUsername = "Children"

    /// Accounts whose PIN unlocks protected settings: every PIN-protected
    /// user that isn't the Kids profile.
    ///
    /// The Kids profile is excluded even when it has a PIN of its own — a
    /// child knows their own PIN, and accepting it here would reopen the very
    /// hole this closes.
    static var guardians: [UserState] {
        StoredValues[.User.users].filter { user in
            user.username != kidsUsername && user.accessPolicy == .requirePin
        }
    }

    /// Whether any adult PIN exists to check against.
    ///
    /// When no one has set a PIN there is nothing to verify, and locking the
    /// settings would strand the owner outside their own app. In that case
    /// the gate stays open — there's no security to preserve yet.
    static var isConfigured: Bool {
        guardians.isNotEmpty
    }

    /// Whether `pin` matches any guardian's stored PIN.
    ///
    /// Read straight from the keychain rather than `UserState.pin`, whose
    /// getter trips an `assertionFailure` when a PIN is absent — an expected
    /// condition here, not a programming error.
    static func verify(pin: String) -> Bool {
        guard pin.isNotEmpty else { return false }

        let keychain = Container.shared.keychainService()

        return guardians.contains { user in
            keychain.get("\(user.id)-pin") == pin
        }
    }
}
