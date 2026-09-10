//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import JellyfinAPI
import SwiftUI

struct CinematicItemSelector<Item: Poster, TopContent: View>: View {

    @Environment(\.frameForParentView)
    private var frameForParentView

    @FocusState
    private var isSectionFocused

    @FocusedValue(\.focusedPoster)
    private var focusedPoster

    @State
    private var selectedPoster: AnyPoster?

    private let action: (Item) -> Void
    private let items: [Item]
    private let topContent: (Item) -> TopContent

    init(
        items: [Item],
        action: @escaping (Item) -> Void,
        @ViewBuilder topContent: @escaping (Item) -> TopContent
    ) {
        self.items = items
        self.action = action
        self.topContent = topContent
    }

    private var parentFrame: CGRect {
        frameForParentView[.scrollView, default: .zero].frame
    }

    private var resolvedSelectedPoster: AnyPoster? {
        selectedPoster ?? items.first.map { AnyPoster($0) }
    }

    private var selectedItem: Item? {
        resolvedSelectedPoster?._poster as? Item
    }

    private func updateSelectedPoster() {
        guard isSectionFocused, let focusedPoster else { return }
        selectedPoster = focusedPoster
    }

    var body: some View {
        CinematicContentGroupContainer {
            // Generous gap between the title block and the poster row.
            //
            // The content is bottom-aligned, so widening this lifts the
            // logo/metadata/play group upward and opens a band of clear
            // backdrop between it and the posters — which is the whole
            // point of having a full-bleed hero image.
            VStack(alignment: .leading, spacing: 56) {

                if let selectedItem {
                    topContent(selectedItem)
                        .id(selectedItem.hashValue)
                        .transition(.opacity)
                }

                // TODO: fix intrinsic content sizing without frame
                PosterHStack(
                    elements: items,
                    displayType: .landscape,
                    size: .medium
                ) { item, _ in
                    action(item)
                }
                // Sized to the row's actual content rather than the old
                // hardcoded 400.
                //
                // Posters render ~317pt wide, so ~178pt tall at 16:9, plus
                // roughly 50pt of title beneath — about 228pt in total. The
                // extra ~170pt of the old frame was empty, and because this
                // whole block is bottom-aligned that emptiness sat *under*
                // the posters, holding everything higher up the screen and
                // hiding the backdrop. This was the real cause of the gap,
                // not the container's height.
                .frame(height: 270)
            }
        }
        .background(alignment: .top) {
            FadeContentTransitionView(
                item: resolvedSelectedPoster,
                debounce: 0.5
            ) { item in
                ImageView(item?.landscapeImageSources(environment: .default) ?? [])
                    .failure {
                        EmptyView()
                    }
                    .aspectRatio(contentMode: .fill)
                // NOT `clearfinBackdrop()`. Abyss's heavy blur/dim rule
                // targets `#itemDetailPage .backdropImage` — the detail
                // page — while the Spotlight home banner shows its
                // backdrop clean and bright, carrying the whole top of
                // the screen. Dimming it here made the hero murky and
                // lost the point of having a cinematic image at all.
                // The gradient mask below already darkens just the lower
                // portion, where the text and poster row sit.
            }
            .overlay {
                Color.black
                    .mask(gradient: .linear) {
                        (location: 0.5, opacity: 0)
                        (location: 0.6, opacity: 0.4)
                        (location: 1, opacity: 1)
                    }
            }
            .frame(height: parentFrame.height)
            .mask(gradient: .linear) {
                (location: 0.82, opacity: 1)
                (location: 0.94, opacity: 0.55)
                (location: 1, opacity: 0)
            }
        }
        .onChange(of: focusedPoster) {
            updateSelectedPoster()
        }
        .onChange(of: isSectionFocused) {
            updateSelectedPoster()
        }
        .focusSection()
        .focused($isSectionFocused)
    }
}

extension CinematicItemSelector where TopContent == EmptyView {

    init(
        items: [Item],
        action: @escaping (Item) -> Void = { _ in }
    ) {
        self.init(
            items: items,
            action: action
        ) { _ in
            EmptyView()
        }
    }
}
