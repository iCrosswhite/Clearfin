//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import JellyfinAPI
import SwiftUI

extension SeriesEpisodeContentGroup {

    struct EpisodeCard: View {

        @Environment(\.enabledPosterIndicators)
        private var indicators

        @Namespace
        private var namespace

        @Router
        private var router

        let episode: BaseItemDto

        @ViewBuilder
        private var overlayView: some View {
            if indicators.contains(.progress), let progressLabel = episode.progressLabel {
                ProgressIndicator(
                    title: progressLabel,
                    progress: (episode.userData?.playedPercentage ?? 0) / 100,
                    posterDisplayType: .landscape
                )
            } else if indicators.contains(.played), episode.userData?.isPlayed ?? false {
                PlayedIndicator()
                    .frame(width: UIDevice.isTV ? 45 : 25, height: UIDevice.isTV ? 45 : 25)
                    .padding(3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }

        private var episodeContent: String {
            if episode.isUnaired {
                episode.airDateLabel ?? L10n.noOverviewAvailable
            } else {
                episode.overview ?? L10n.noOverviewAvailable
            }
        }

        var body: some View {
            EpisodeCardLayout(
                header: episode.displayTitle,
                subHeader: episode.episodeLocator ?? .emptyDash,
                content: episodeContent,
                artworkAction: {
                    guard let provider = episode.getPlaybackItemProvider(userSession: nil) else {
                        return
                    }

                    router.route(
                        to: .videoPlayer(
                            provider: provider,
                            queue: EpisodeMediaPlayerQueue(episode: episode)
                        )
                    )
                },
                contentAction: {
                    router.route(to: .item(item: episode), in: namespace)
                },
                contextMenuItem: episode
            ) {
                ImageView(episode.landscapeImageSources(
                    environment: .init(maxWidth: 250)
                ))
                .failure {
                    SystemImageContentView(systemName: episode.systemImage)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .bottom) {
                    overlayView
                }
                .contentShape(.contextMenuPreview, Rectangle())
                .posterStyle(.landscape)
                .subtleShadow()
                .backport
                .matchedTransitionSource(id: "item", in: namespace)
            }
        }
    }

    struct EpisodeStateCard: View {

        let title: String
        let subHeader: String
        let content: String
        let systemImage: String?
        let action: () -> Void

        var body: some View {
            EpisodeCardLayout(
                header: title,
                subHeader: subHeader,
                content: content,
                artworkAction: action,
                contentAction: action
            ) {
                Rectangle()
                    .fill(.complexSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay {
                        if let systemImage {
                            RelativeSystemImageView(systemName: systemImage)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .posterStyle(.landscape)
                    .subtleShadow()
            }
        }
    }

    private struct EpisodeCardLayout<Artwork: View>: View {

        private enum FocusedElement: Hashable {
            case artwork
            case content
        }

        @FocusState
        private var focusedElement: FocusedElement?

        let header: String
        let subHeader: String
        let content: String
        let artworkAction: () -> Void
        let contentAction: () -> Void
        let contextMenuItem: BaseItemDto?
        let artwork: Artwork

        init(
            header: String,
            subHeader: String,
            content: String,
            artworkAction: @escaping () -> Void,
            contentAction: @escaping () -> Void,
            contextMenuItem: BaseItemDto? = nil,
            @ViewBuilder artwork: () -> Artwork
        ) {
            self.header = header
            self.subHeader = subHeader
            self.content = content
            self.artworkAction = artworkAction
            self.contentAction = contentAction
            self.contextMenuItem = contextMenuItem
            self.artwork = artwork()
        }

        @ViewBuilder
        private var artworkButton: some View {
            let button = Button(action: artworkAction) {
                artwork
            }
            .foregroundStyle(.primary, .secondary)
            .buttonStyle(.card)
            .focused($focusedElement, equals: .artwork)

            if let contextMenuItem {
                button.posterContextMenu(for: contextMenuItem) {
                    artwork
                }
            } else {
                button
            }
        }

        @ViewBuilder
        private var metadataButton: some View {
            Button(action: contentAction) {
                EpisodeMetadataView(
                    header: header,
                    subHeader: subHeader,
                    content: content
                )
            }
            .foregroundStyle(.primary, .secondary)
            #if os(tvOS)
                .buttonStyle(
                    EpisodeContentButtonStyle(
                        isFocused: focusedElement == .content
                    )
                )
            #endif
                .focused($focusedElement, equals: .content)
        }

        /// DECISION (2026-08): tvOS lays episodes out as a horizontal row —
        /// thumbnail on the left, text beside it — matching the Abyss theme's
        /// episode list. iOS keeps the stacked card, because a row that wide
        /// doesn't fit a phone.
        ///
        /// The artwork gets a fixed width so every row's text column starts at
        /// the same x-position; a proportional width would make the list edge
        /// look ragged as thumbnails vary in aspect ratio.
        @ViewBuilder
        private var episodeLayout: some View {
            #if os(tvOS)
            HStack(alignment: .top, spacing: EpisodeRowLayout.spacing) {
                artworkButton
                    .frame(width: EpisodeRowLayout.artworkWidth)

                metadataButton
                    .frame(maxWidth: EpisodeRowLayout.metadataMaxWidth)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            #else
            VStack(alignment: .leading) {
                artworkButton

                metadataButton
            }
            #endif
        }

        var body: some View {
            episodeLayout
                .focusSection()
                .backport
                .defaultFocus(
                    $focusedElement,
                    .artwork,
                    priority: .userInitiated
                )
        }
    }

    #if os(tvOS)
    enum EpisodeRowLayout {
        /// The reference works out to 382pt at 1080p, but that reads too
        /// heavy on an actual TV — a browser screenshot is viewed from a
        /// desk, a TV from across a room, and the still doesn't need to
        /// carry the row. Pulled back to keep the artwork supporting the
        /// text rather than competing with the show poster above it.
        static let artworkWidth: CGFloat = 310

        /// Gap between the still and the text beside it.
        ///
        /// Deliberately wide. The artwork uses tvOS's `.card` button style,
        /// which scales the thumbnail up on focus — its *visual* bounds then
        /// exceed its *layout* frame by roughly 56pt, while the description
        /// panel is positioned off the layout frame. At 28pt the focused
        /// thumbnail grew straight over the panel. This gap has to clear the
        /// focus growth, not just look like a comfortable margin.
        static let spacing: CGFloat = 70

        /// Caps the text block instead of letting it stretch to the screen
        /// edge.
        ///
        /// Without a cap the block fills every available point, which is what
        /// kept the list looking too wide even after the column was indented.
        ///
        /// The reference's rows span ~62% of screen width; this targets 52%
        /// (1000pt at 1080p) for the same reason the artwork is smaller —
        /// shorter line lengths read better at TV viewing distance.
        static let rowWidth: CGFloat = 1000

        static let metadataMaxWidth: CGFloat = rowWidth - artworkWidth - spacing

        /// Height of a row, tied to the 16:9 still so the text block and the
        /// artwork always line up even if the width changes.
        static let rowHeight: CGFloat = artworkWidth * 9 / 16
    }
    #endif

    private struct EpisodeMetadataView: View {

        let header: String
        let subHeader: String
        let content: String

        var body: some View {
            VStack(alignment: .leading, spacing: 4) {
                Text(subHeader)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Text(header)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                SeeMoreText(content)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(3, reservesSpace: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    #if os(tvOS)
    private struct EpisodeContentButtonStyle: ButtonStyle {

        let isFocused: Bool

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .frame(
                    maxWidth: .infinity,
                    maxHeight: .infinity,
                    alignment: .topLeading
                )
                // Matches the artwork's height beside it so the row reads as
                // one band rather than two mismatched blocks. Derived from
                // the artwork width at 16:9 rather than hardcoded — the two
                // fell out of sync once the thumbnail was resized.
                .frame(height: EpisodeRowLayout.rowHeight)
                // No glass panel behind the text.
                //
                // The old card layout used a material to give the text block
                // a defined edge under the artwork. In a list that reads as a
                // stray box floating beside the thumbnail, which is not what
                // the reference does — its rows are plain text on the page.
                // Focus is signalled by the artwork (which scales) plus the
                // brightness lift below.
                //
                // The 28pt padding went with it: it existed to inset text
                // from the panel's edge, and without a panel it just pushed
                // the description away from the thumbnail it belongs to.
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .brightness(isFocused ? 0.08 : 0)
                .opacity(configuration.isPressed ? 0.85 : 1)
                .animation(.easeOut(duration: 0.15), value: isFocused)
                .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
        }
    }
    #endif
}
