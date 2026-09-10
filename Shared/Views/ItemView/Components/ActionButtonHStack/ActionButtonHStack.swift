//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI

extension ItemView {

    struct ActionButtonHStack: View {

        /// Which action currently has focus, so the label can invert.
        private enum Action: Hashable {
            case played
            case favorite
            case trailers
            case more
        }

        @ObservedObject
        var provider: ItemContentGroupProvider

        @Router
        private var router

        @FocusState
        private var focusedAction: Action?

        @StoredValue(.User.enabledTrailers)
        private var enabledTrailers: TrailerSelection

        private var hasTrailers: Bool {
            if enabledTrailers.contains(.local), provider.localTrailers.isNotEmpty {
                return true
            }

            if enabledTrailers.contains(.external), provider.item.remoteTrailers?.isNotEmpty == true {
                return true
            }

            return false
        }

        // Bare icons with an inverted focus state.
        //
        // DECISION (2026-08): the reference shows these as plain icons on the
        // page — no persistent box. A permanent fill made a row of five
        // buttons read as a heavy slab. Focus is signalled by inverting to a
        // solid near-white fill with near-black content, which is Abyss's
        // signature interaction and, unlike the platform's lift effect, is
        // unambiguous in a screenshot and doesn't cast a shadow that makes
        // the button appear to float off the page.
        @ViewBuilder
        private func materialLabel(
            _ title: String,
            systemImage: String,
            isHighlighted: Bool = false,
            tint: Color,
            isFocused: Bool = false,
            isRotated: Bool = false
        ) -> some View {
            let foreground: Color = {
                if isFocused {
                    return ClearfinTheme.onAccent
                }
                if isHighlighted {
                    return tint
                }
                return .primary
            }()

            Label {
                Text(title)
            } icon: {
                Image(systemName: systemImage)
                    .rotationEffect(isRotated ? .degrees(90) : .degrees(0))
            }
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            #if os(tvOS)
                .background {
                    RoundedRectangle(
                        cornerRadius: ClearfinTheme.buttonRadius,
                        style: .continuous
                    )
                    .fill(isFocused ? ClearfinTheme.accent : .clear)
                }
                .animation(ClearfinTheme.ease, value: isFocused)
            #endif
        }

        var body: some View {
            if (UIDevice.isTV && provider.item.canEdit) ||
                provider.item.canBePlayed ||
                provider.item.canBeFavorited ||
                hasTrailers
            {
                contentView
            }
        }

        @ViewBuilder
        private var contentView: some View {
            HStack(alignment: .center, spacing: UIDevice.isTV ? ClearfinTheme.actionButtonSpacing : 10) {

                // MARK: Played

                if provider.item.canBePlayed {
                    let isPlayed = provider.item.userData?.isPlayed == true

                    Button {
                        Task { await provider.toggleIsPlayed() }
                    } label: {
                        materialLabel(
                            L10n.played,
                            systemImage: "checkmark",
                            isHighlighted: isPlayed,
                            tint: .clearfinAccent,
                            isFocused: focusedAction == .played
                        )
                    }
                    .focused($focusedAction, equals: .played)
                }

                // MARK: Favorite

                if provider.item.canBeFavorited {
                    let isFavorited = provider.item.userData?.isFavorite == true

                    Button {
                        Task { await provider.toggleIsFavorite() }
                    } label: {
                        materialLabel(
                            L10n.favorited,
                            systemImage: isFavorited ? "heart.fill" : "heart",
                            isHighlighted: isFavorited,
                            tint: ClearfinTheme.favorite,
                            isFocused: focusedAction == .favorite
                        )
                    }
                    .isSelected(isFavorited)
                    .focused($focusedAction, equals: .favorite)
                }

                // MARK: Trailer

                if hasTrailers {
                    TrailerMenu(
                        localTrailers: provider.localTrailers,
                        externalTrailers: provider.item.remoteTrailers ?? []
                    ) {
                        materialLabel(
                            L10n.trailers,
                            systemImage: "movieclapper",
                            tint: .primary,
                            isFocused: focusedAction == .trailers
                        )
                    }
                    .focused($focusedAction, equals: .trailers)
                }

                // MARK: tvOS Options

                #if os(tvOS)
                if provider.item.canEdit || provider.item.canDeleteItem {
                    EditItemMenu(item: provider.item) {
                        materialLabel(
                            L10n.advanced,
                            systemImage: "ellipsis",
                            tint: .primary,
                            isFocused: focusedAction == .more,
                            isRotated: true
                        )
                    }
                    .frame(width: 60)
                    .focused($focusedAction, equals: .more)
                }
                #endif
            }
            .frame(height: UIDevice.isTV ? 75 : 44)
            .labelStyle(.iconOnly)
            .buttonStyle(BasicHoverButtonStyle())
            .font(.title3)
            .fontWeight(.regular)
        }
    }
}
