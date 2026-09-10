//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI

struct CinematicContentGroupContainer<Content: View>: View {

    @Environment(\.frameForParentView)
    private var frameForParentView

    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    /// Gap left between the hero's content and the bottom of the viewport.
    ///
    /// DECISION (2026-08): the hero must never exceed the viewport height.
    /// An earlier attempt extended past it to push the poster row lower;
    /// that worked visually but made the page scrollable, and tvOS only
    /// scrolls far enough to reveal whatever just took focus. Moving down to
    /// the posters scrolled the backdrop's top off-screen, and moving back
    /// up to Play didn't scroll back — Play was already visible, so there
    /// was nothing to reveal. The artwork stayed clipped.
    ///
    /// The dead space that prompted that change was inside the poster row
    /// itself, not here. See `CinematicItemSelector`.
    ///
    /// Computed rather than a stored `static let`: this type is generic over
    /// its content, and Swift doesn't allow static stored properties in
    /// generic types.
    private static var bottomInset: CGFloat {
        24
    }

    private var resolvedHeight: CGFloat {
        let parentHeight = frameForParentView[.scrollView, default: .zero].frame.height

        return max(parentHeight - Self.bottomInset, 0)
    }

    var body: some View {
        content
            .frame(height: resolvedHeight, alignment: .bottomLeading)
            .frame(maxWidth: .infinity)
    }
}
