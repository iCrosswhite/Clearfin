//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import JellyfinAPI
import SwiftUI

struct PillGroup<Element: Displayable>: ContentGroup {

    private let action: (Router.Wrapper, Element) -> Void
    private let displayTitle: String
    private let elements: [Element]
    let id: String

    var _shouldBeResolved: Bool {
        elements.isNotEmpty
    }

    init(
        displayTitle: String,
        id: String,
        elements: [Element],
        action: @escaping (Router.Wrapper, Element) -> Void
    ) {
        self.action = action
        self.displayTitle = displayTitle
        self.id = id
        self.elements = elements
    }

    func body(with viewModel: Empty) -> Body {
        Body(
            action: action,
            displayTitle: displayTitle,
            elements: elements
        )
    }

    struct Body: View {

        @Router
        private var router

        /// DECISION (2026-08): tvOS pills use `ClearfinFlatButtonStyle`
        /// rather than `.buttonStyle(.card)` + `.buttonBorderShape(.capsule)`.
        ///
        /// The capsule/card pairing produced the same glossy, rounded look
        /// that was already removed from the play and action buttons — so
        /// Genres and Studios were the last places on the detail page still
        /// showing it. Matching the flat style keeps one focus language
        /// across the whole page: a solid near-white fill with near-black
        /// text, no scale and no glow.
        ///
        /// tvOS focus state lives outside a `ButtonStyle`, so it has to be
        /// tracked here and handed to the style. Other platforms keep the
        /// stock treatment — the flat style is a tvOS design decision and
        /// iOS has its own idiom.
        ///
        /// Focus is keyed on the display title rather than the element's ID:
        /// `Element` is only constrained to `Displayable`, so an ID isn't
        /// guaranteed to exist, and titles are unique within a single pill
        /// group anyway.
        #if os(tvOS)
        @FocusState
        private var focusedElement: String?
        #endif

        let action: (Router.Wrapper, Element) -> Void
        let displayTitle: String
        let elements: [Element]

        @ViewBuilder
        private func label(for element: Element) -> some View {
            if let imageable = element as? SystemImageable {
                Label(element.displayTitle, systemImage: imageable.systemImage)
            } else {
                EmptyLabel(element.displayTitle)
            }
        }

        @ViewBuilder
        private func pill(for element: Element) -> some View {
            Button {
                action(router, element)
            } label: {
                label(for: element)
            }
            .font(.callout)
            .fontWeight(.semibold)
            #if os(tvOS)
                // The oval is the button style's own fill (so the highlight is an
                // oval too); the label only supplies the padding. The glass oval
                // that CapsuleLabelStyle draws would otherwise sit inside a
                // rectangular highlight.
                    .labelStyle(FlatPillLabelStyle())
                    .buttonStyle(
                        ClearfinFlatButtonStyle(isFocused: focusedElement == element.displayTitle, isCapsule: true)
                    )
                    .focused($focusedElement, equals: element.displayTitle)
            #else
                    .labelStyle(CapsuleLabelStyle())
                    .foregroundStyle(.primary, .secondary)
                    .buttonBorderShape(.capsule)
                    .buttonStyle(.card)
            #endif
        }

        var body: some View {
            ContentGroupSection {
                ScrollView(.horizontal) {
                    HStack(spacing: PosterHStackMetrics.itemSpacing) {
                        ForEach(elements) { element in
                            pill(for: element)
                        }
                    }
                    .edgePadding(.horizontal)
                }
                .scrollIndicators(.hidden)
                .backport
                .scrollClipDisabled()
            } header: {
                if displayTitle.isNotEmpty {
                    Text(displayTitle)
                        .font(.title2)
                        .fontWeight(.semibold)
                        .accessibility(addTraits: [.isHeader])
                        .edgePadding(.horizontal)
                }
            }
            .focusSection()
            .accessibilityElement(children: .contain)
            .accessibilityLabel(displayTitle)
        }
    }
}

#if os(tvOS)
/// Icon and title with the pill's padding, and nothing drawn behind them.
private struct FlatPillLabelStyle: LabelStyle {

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.icon
            configuration.title
        }
        .padding(CapsuleLabelStyle.defaultInsets)
    }
}
#endif
