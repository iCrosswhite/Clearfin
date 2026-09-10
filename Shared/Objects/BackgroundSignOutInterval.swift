//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Foundation

/// How long Clearfin may sit in the background before the signed-in user is
/// dropped and the PIN is required again.
///
/// DECISION (2026-09): this replaces the free-form `HourMinutePicker` that
/// used to configure `backgroundSignOutInterval`, and the separate
/// "Sign out on background" toggle folds into it as the `never` case.
///
/// The old arrangement defaulted to an hour, which is far too generous for
/// the job this app actually does. tvOS suspends rather than terminates when
/// the TV button is pressed, so `signOutOnClose` almost never fires — the
/// background interval is the only thing standing between a child reopening
/// Clearfin and landing in an adult profile with filtering off. An hour of
/// grace defeats the entire point of the Kids profile.
///
/// A fixed list is used rather than an arbitrary duration because the choice
/// that matters here is coarse — "always ask", "give me a moment", or "never
/// ask" — and a minute-precision picker invites fiddling over a number that
/// doesn't reward precision.
// Deliberately not `Storable`: this is a presentation layer over the two
// existing defaults, never persisted itself, so it doesn't need `Codable` or
// `Defaults.Serializable`.
enum BackgroundSignOutInterval: TimeInterval, CaseIterable, Displayable, Identifiable {

    /// Sign out as soon as the app leaves the foreground.
    case immediately = 0

    case oneMinute = 60
    case threeMinutes = 180
    case fiveMinutes = 300
    case tenMinutes = 600
    case thirtyMinutes = 1800
    case fortyFiveMinutes = 2700
    case twoHours = 7200

    /// Never sign out from backgrounding.
    ///
    /// Stored as a negative sentinel so the whole setting still round-trips
    /// through the existing `TimeInterval` default; the settings layer maps
    /// this onto `signOutOnBackground = false` so `UserSessionManager` is
    /// unchanged and never has to know about the sentinel.
    case never = -1

    var id: TimeInterval {
        rawValue
    }

    var displayTitle: String {
        switch self {
        case .immediately:
            L10n.signOutImmediately
        case .never:
            L10n.never
        default:
            Duration.seconds(rawValue).formatted(.hourMinuteAbbreviated)
        }
    }

    /// The interval `UserSessionManager` compares against, or `nil` when the
    /// user has opted out of background sign-out entirely.
    var timeInterval: TimeInterval? {
        self == .never ? nil : rawValue
    }

    /// Resolves the pair of stored defaults back into a single case.
    ///
    /// Any interval that doesn't match a listed case — a value left behind by
    /// the old free-form picker, for instance — rounds *down* to the nearest
    /// one. Rounding down is deliberate: an unrecognised setting should err
    /// toward asking for the PIN sooner, not later.
    static func resolve(
        isEnabled: Bool,
        interval: TimeInterval
    ) -> Self {
        guard isEnabled else { return .never }

        if let exact = Self(rawValue: interval), exact != .never {
            return exact
        }

        return allCases
            .filter { $0 != .never && $0.rawValue <= interval }
            .max { $0.rawValue < $1.rawValue }
            ?? .immediately
    }
}
