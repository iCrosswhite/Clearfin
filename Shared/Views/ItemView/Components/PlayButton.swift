//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import JellyfinAPI
import Logging
import SwiftUI

struct PlayButton: View {

    @ObservedObject
    var provider: ItemContentGroupProvider

    /// Renders as a bare triangle with no label or fill, matching the other
    /// action icons beside it.
    ///
    /// DECISION (2026-08): the tvOS detail page shows play as one icon in an
    /// evenly-spaced row (play / shuffle / played / favourite / more), the
    /// way the reference does. A labelled pill there was both visually
    /// heavier than its neighbours and broke the even rhythm of the row.
    /// Opt-in rather than default because the iOS headers still want a
    /// labelled button, where it's the page's primary action.
    var iconOnly: Bool = false

    @Router
    private var router

    @FocusState
    private var isPlayFocused: Bool

    @FocusState
    private var isVersionFocused: Bool

    private var mediaSource: String? {
        guard provider.mediaPlayerItemProvider?.item.mediaSources?.count ?? 0 > 1 else { return nil }
        return provider.mediaPlayerItemProvider?.mediaSource?.displayTitle
    }

    private var mediaSourceSelection: Binding<MediaSourceInfo?> {
        Binding(
            get: { provider.mediaPlayerItemProvider?.mediaSource },
            set: provider.selectMediaSource
        )
    }

    private func play(fromBeginning: Bool = false) {
        let mediaPlayerItemProvider = if fromBeginning {
            provider.mediaPlayerItemProvider?.modifyingItem {
                $0.userData?.playbackPositionTicks = 0
            }
        } else {
            provider.mediaPlayerItemProvider
        }

        guard let mediaPlayerItemProvider else {
            provider.logger.error("Play selected with no playback item provider")
            return
        }

        let queue: (any MediaPlayerQueue)? = mediaPlayerItemProvider.item.type == .episode ?
            EpisodeMediaPlayerQueue(episode: mediaPlayerItemProvider.item) : nil

        router.route(
            to: .videoPlayer(
                provider: mediaPlayerItemProvider,
                queue: queue
            )
        )
    }

    @ViewBuilder
    private var versionMenu: some View {
        if let mediaSources = provider.mediaPlayerItemProvider?.item.mediaSources,
           mediaSources.count > 1
        {
            Menu {
                Picker(
                    L10n.version,
                    sources: mediaSources,
                    selection: mediaSourceSelection,
                    noneStyle: nil
                )
            } label: {
                let shape: RoundedRectangle = .rect(
                    cornerRadius: ClearfinTheme.buttonRadius,
                    style: .continuous
                )

                Label {
                    Text(L10n.version)
                } icon: {
                    Image(systemName: "ellipsis")
                    #if os(tvOS)
                        .rotationEffect(.degrees(90))
                    #endif
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // Matches the play button beside it: flat fill, squared
                // corners, no glass, and the same focus inversion.
                .foregroundStyle(isVersionFocused ? ClearfinTheme.onAccent : .primary)
                .background {
                    shape.fill(isVersionFocused ? ClearfinTheme.accent : ClearfinTheme.raised)
                }
                .animation(ClearfinTheme.ease, value: isVersionFocused)
            }
            .font(.title3)
            .fontWeight(.semibold)
            .menuStyle(.button)
            .labelStyle(.iconOnly)
            .focused($isVersionFocused)
            .buttonStyle(BasicHoverButtonStyle())
            #if !os(tvOS)
                .aspectRatio(1, contentMode: .fit)
            #else
                .frame(width: 60)
            #endif
        }
    }

    @ViewBuilder
    private var playButton: some View {
        Button {
            play()
        } label: {
            HStack {
                Image(systemName: "play.fill")

                if !iconOnly {
                    VStack(spacing: 2) {
                        Text(provider.mediaPlayerItemProvider?.item.playButtonLabel ?? L10n.play)

                        if let mediaSource {
                            Marquee(mediaSource, speed: 40, delay: 3, fade: 5)
                                .font(.caption)
                                .fontWeight(.medium)
                        }
                    }
                }
            }
            .font(.callout)
            .fontWeight(.semibold)
            .foregroundStyle(iconOnly && isPlayFocused ? ClearfinTheme.onAccent : .primary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Flat fill in a squared-off rectangle rather than a glass
            // capsule. The glass treatment renders as a glossy pill on
            // tvOS 26; Abyss keeps buttons rectangular and matte, reserving
            // round shapes for tab bars.
            //
            // In icon-only mode there's no resting fill at all — the icon
            // sits bare on the page like its neighbours, and focus inverts
            // it to a solid near-white block.
            .background {
                RoundedRectangle(
                    cornerRadius: ClearfinTheme.buttonRadius,
                    style: .continuous
                )
                .fill(iconOnly ? (isPlayFocused ? ClearfinTheme.accent : .clear) : ClearfinTheme.raised)
            }
            .animation(ClearfinTheme.ease, value: isPlayFocused)
        }
        .focused($isPlayFocused)
        .buttonStyle(BasicHoverButtonStyle())
        .coordinatedFocus(ItemView.Component.play)
        .contextMenu {
            if provider.mediaPlayerItemProvider?.item.userData?.playbackPositionTicks != 0 {
                Button(L10n.playFromBeginning, systemImage: "gobackward") {
                    play(fromBeginning: true)
                }
            }
        }
        .disabled(provider.mediaPlayerItemProvider == nil)
    }

    var body: some View {
        HStack(alignment: .center, spacing: UIDevice.isTV ? ClearfinTheme.actionButtonSpacing : 10) {
            playButton

            versionMenu
        }
        .frame(height: UIDevice.isTV ? 75 : 44)
    }
}
