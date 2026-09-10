//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI

/// A plain, low-profile icon button — no persistent background box.
/// The icon sits directly on whatever it's over; a focus/press state
/// gets a brief, minimal indicator instead of every icon permanently
/// sitting in a filled rounded-square, which is the "cartoonish" look
/// this replaces (see item-detail action row and toolbar icons).
///
/// Distinct from `OverlayButtonStyle` (which is scoped to the video
/// player's scrubbing-aware overlay controls) — this one is for
/// general-purpose icon buttons elsewhere in the app (item actions,
/// toolbar icons) and supports an on/off "highlighted" tint for toggle
/// buttons like Favorite/Played.
struct LowProfileIconButtonStyle: ButtonStyle {

    @Environment(\.isEnabled)
    private var isEnabled
    @Environment(\.isFocused)
    private var isFocused

    var isHighlighted: Bool = false
    var tint: Color = .primary

    private var iconColor: Color {
        guard isEnabled else { return .secondary }
        #if os(tvOS)
        if isFocused {
            return .black
        }
        #endif
        return isHighlighted ? tint : .secondary
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(iconColor)
        #if os(tvOS)
            .padding(14)
            .backport
            .glassEffect(
                isFocused ? .regular.tint(.white) : .identity,
                in: .circle
            )
            .scaleEffect(configuration.isPressed ? 0.9 : isFocused ? 1.12 : 1)
            .animation(.easeOut(duration: 0.15), value: isFocused)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
        #else
            .opacity(configuration.isPressed ? 0.5 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
        #endif
    }
}
