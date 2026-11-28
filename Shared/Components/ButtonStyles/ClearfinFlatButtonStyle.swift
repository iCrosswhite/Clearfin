//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI

/// Flat, rectangular button in Abyss's idiom.
///
/// DECISION (2026-08): replaces the glass/capsule treatment on item detail
/// actions. The previous look leaned on `.glassEffect(in: .capsule)`, which
/// on tvOS 26 renders as a glossy pill — read as "bulbous". Abyss instead
/// uses a plain dark fill (`rgba(40,40,40,0.8)`), a 12px-ish radius, and
/// reserves fully-round shapes for tab bars only.
///
/// Focus inverts the button to a solid near-white fill with near-black
/// content. That inversion is the theme's signature interaction and is the
/// entire focus signal here — there is no scaling, glow or shadow, which is
/// also why nothing can grow over a neighbouring view.
struct ClearfinFlatButtonStyle: ButtonStyle {

    /// Whether this button currently has focus. tvOS focus lives outside the
    /// button style, so callers pass it in.
    var isFocused: Bool = false

    /// Corner radius of the fill.
    ///
    /// Defaults to the button radius. Larger surfaces that use this style —
    /// the About cards, for instance — pass `ClearfinTheme.radius` instead,
    /// since 8pt on a 400pt-tall panel reads as a square rather than a
    /// deliberately soft corner.
    var cornerRadius: CGFloat = ClearfinTheme.buttonRadius

    /// Fill the whole thing as an oval instead of a rounded rectangle, for
    /// buttons that are themselves ovals (the Genres and Studios pills): the
    /// focus highlight has to be the same shape as the button, or a box shows
    /// around it.
    var isCapsule: Bool = false

    private var shape: SwiftUI.AnyShape {
        isCapsule
            ? SwiftUI.AnyShape(Capsule())
            : SwiftUI.AnyShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isFocused ? ClearfinTheme.onAccent : .primary)
            .background {
                shape.fill(isFocused ? ClearfinTheme.accent : ClearfinTheme.raised)
            }
            .clipShape(shape)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(ClearfinTheme.ease, value: isFocused)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}
