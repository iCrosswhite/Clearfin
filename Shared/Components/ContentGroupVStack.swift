//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI

struct ContentGroupVStack: View {

    let groups: [any ContentGroup]

    /// Leading inset applied to every group *except* the first.
    ///
    /// DECISION (2026-08): on the tvOS detail page the poster sits in its own
    /// left column and deliberately draws taller than it claims in layout,
    /// overflowing downward so the text beside it isn't pushed far down the
    /// page. That only holds if everything below the header is indented clear
    /// of the poster — otherwise sections like Genres and Studios render
    /// straight over the artwork, which is exactly what happened.
    ///
    /// The first group is the header, which owns its own padding and carries
    /// a full-bleed backdrop, so it must not be inset.
    var contentLeadingInset: CGFloat = 0

    private var spacing: CGFloat {
        #if os(tvOS)
        60
        #else
        20
        #endif
    }

    @ViewBuilder
    private func makeGroupBody(_ group: some ContentGroup) -> some View {
        group.body(with: group.viewModel)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                makeGroupBody(group)
                    .eraseToAnyView()
                    .coordinatedFocus(group.id)
                    .padding(.leading, index == 0 ? 0 : contentLeadingInset)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}
