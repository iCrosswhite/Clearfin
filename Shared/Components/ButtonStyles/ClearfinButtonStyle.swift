//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Defaults
import SwiftUI

/// Clearfin's standard treatment for standalone action buttons (Settings
/// actions, dialog buttons, primary CTAs).
///
/// This deliberately does NOT reinvent glass rendering — the app already
/// has a proper frosted-glass primitive (`.backport.buttonStyle(.glass)`
/// / `.glassProminent`, which map straight to native tvOS/iOS 26 glass
/// buttons). What was missing was consistency: every call site was
/// re-deriving `.tint(accentColor)` + `.fontWeight(.semibold)` by hand
/// (see the old "Switch User" button in Settings). This collects that
/// into one call.
///
/// Not for `List`/`Form` rows — those already get their own native row
/// chrome from the system. Use `ChevronButton` there.
enum ClearfinButtonProminence {
    /// Neutral glass — secondary actions.
    case standard
    /// Accent-filled glass — the one primary action on a screen.
    case prominent
}

private struct ClearfinButtonStyleModifier: ViewModifier {

    @Default(.accentColor)
    private var accentColor

    let prominence: ClearfinButtonProminence

    @ViewBuilder
    func body(content: Content) -> some View {
        switch prominence {
        case .standard:
            content
                .fontWeight(.semibold)
                .backport
                .buttonStyle(.glass)
                .tint(accentColor)
        case .prominent:
            content
                .fontWeight(.semibold)
                .backport
                .buttonStyle(.glassProminent.shadow(false))
                .tint(accentColor)
        }
    }
}

extension View {

    /// Applies Clearfin's standard frosted-glass button treatment,
    /// pre-tinted with the user's configured accent color.
    func clearfinButtonStyle(_ prominence: ClearfinButtonProminence = .standard) -> some View {
        modifier(ClearfinButtonStyleModifier(prominence: prominence))
    }
}
