//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import JellyfinAPI
import SwiftUI

// TODO: tvOS black background if not enhanced?

extension ItemView {

    struct ContentGroupScrollView: View {

        @ObservedObject
        var provider: ItemContentGroupProvider

        let groups: [any ContentGroup]
        let isEnhanced: Bool

        /// Indents everything below the header past the poster column.
        ///
        /// Only the enhanced layout has a poster to clear; the simple header
        /// doesn't, so it stays flush.
        private var contentLeadingInset: CGFloat {
            #if os(tvOS)
            isEnhanced ? ClearfinTheme.detailContentInset : 0
            #else
            0
            #endif
        }

        var body: some View {
            ZStack {
                #if os(tvOS)
                // The backdrop image now lives inside the header content
                // group itself as a contained banner (matching Jellyfin
                // web's layout — backdrop strip up top, solid background
                // below it), not as a permanent full-screen layer behind
                // everything. This is just the base fill so nothing but
                // the banner ever shows raw image content.
                if isEnhanced {
                    Color.black.ignoresSafeArea()
                }
                #endif

                ScrollView {
                    ContentGroupVStack(
                        groups: groups,
                        contentLeadingInset: contentLeadingInset
                    )
                    .edgePadding(.bottom)
                }
                .trackingFrame(for: .scrollView)
                .ignoresSafeArea(edges: isEnhanced ? .all : .horizontal)
                .scrollIndicators(.hidden)
            }
        }
    }
}
