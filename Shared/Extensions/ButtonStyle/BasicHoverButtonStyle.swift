//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI

#if os(tvOS)
struct BasicHoverButtonStyle: ButtonStyle {

    /// DECISION (2026-08): no `.hoverEffect(.lift)`.
    ///
    /// The lift effect raises a focused button and casts a drop shadow, so
    /// it appears to float off the page. That's Apple's house style, not
    /// Abyss's — Abyss signals focus by inverting the button to a solid
    /// near-white fill with near-black content, flat against the background.
    ///
    /// Lift also made focus genuinely hard to read on the detail page: a
    /// slight raise on an already-dark button is nearly invisible on a TV,
    /// whereas an inverted block is unmistakable.
    ///
    /// Callers own their focus appearance now; this style just strips the
    /// platform's default chrome so nothing is imposed on top of it.
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}
#else
typealias BasicHoverButtonStyle = BorderlessButtonStyle
#endif
