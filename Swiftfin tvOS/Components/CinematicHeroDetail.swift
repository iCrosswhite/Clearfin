//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import JellyfinAPI
import SwiftUI

/// A small rounded badge, matching Abyss's `.countIndicator`
/// (`rgba(55,55,55,0.8)`, 10px radius, bold).
struct ClearfinPill<Content: View>: View {

    @ViewBuilder
    let content: Content

    var body: some View {
        content
            .font(.caption)
            .fontWeight(.semibold)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(ClearfinTheme.indicator)
            }
    }
}

/// The metadata + actions block shown over the home screen's hero backdrop.
///
/// DECISION (2026-08): added to match the Abyss theme's "Spotlight" banner,
/// which shows the current Continue Watching item with its logo, metadata
/// pills, overview and a resume button. Previously the tvOS home hero showed
/// only a logo — you had to open the item to learn anything about it or to
/// start playing.
struct CinematicHeroDetail: View {

    @Router
    private var router

    @FocusState
    private var isPlayFocused: Bool

    let item: BaseItemDto

    /// Resolves a playable item on demand, mirroring how the queue builds
    /// providers for next/previous episodes. Building it lazily means the
    /// home screen never does playback negotiation for items nobody plays.
    private func play() {
        let provider = MediaPlayerItemProvider(item: item) { item, modifyItem in
            try await MediaPlayerItem.build(for: item) { built in
                modifyItem?(&built)
            }
        }

        router.route(to: .videoPlayer(provider: provider))
    }

    @ViewBuilder
    private var pills: some View {
        HStack(spacing: 8) {
            if let officialRating = item.officialRating {
                ClearfinPill {
                    Text(officialRating)
                }
            }

            if let runtime = item.runtime {
                ClearfinPill {
                    Label {
                        Text(runtime, format: .hourMinuteAbbreviated)
                    } icon: {
                        Image(systemName: "clock")
                    }
                }
            }

            if let communityRating = item.communityRating {
                ClearfinPill {
                    Label {
                        // Matches how ItemView+AttributeHStack formats this —
                        // communityRating is a Float, and the specifier form
                        // is what the rest of the codebase uses.
                        // swiftlint:disable:next hard_coded_display_string
                        Text("\(communityRating, specifier: "%.01f")")
                    } icon: {
                        Image(systemName: "star.fill")
                    }
                }
            }
        }
        .labelStyle(.titleAndIcon)
        .foregroundStyle(.primary)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {

            pills

            if let overview = item.overview, overview.isNotEmpty {
                Text(overview)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: 720, alignment: .leading)
            }

            Button {
                play()
            } label: {
                Label(
                    // "Resume" vs "Play" depending on whether there's a
                    // saved position — the server already tracks this.
                    item.playButtonLabel,
                    systemImage: "play.fill"
                )
                .font(.callout)
                .fontWeight(.semibold)
                // Inverts on focus: the fill goes solid near-white and the
                // triangle and label go near-black. Without this the button
                // had no focus indication at all — `BasicHoverButtonStyle`
                // no longer applies the platform's lift effect, deliberately,
                // so every button now owns its own focus appearance.
                .foregroundStyle(isPlayFocused ? ClearfinTheme.onAccent : .primary)
                .padding(.horizontal, 26)
                .padding(.vertical, 14)
                // Flat and squared to match the detail page's buttons.
                .background {
                    RoundedRectangle(
                        cornerRadius: ClearfinTheme.buttonRadius,
                        style: .continuous
                    )
                    .fill(isPlayFocused ? ClearfinTheme.accent : ClearfinTheme.raised)
                }
                .animation(ClearfinTheme.ease, value: isPlayFocused)
            }
            .focused($isPlayFocused)
            .buttonStyle(BasicHoverButtonStyle())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
