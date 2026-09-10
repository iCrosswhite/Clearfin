//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI

extension VideoPlayer.PlaybackControls.Toolbar.ActionButtons {

    struct PreviousChapter: View {

        @EnvironmentObject
        private var manager: MediaPlayerManager

        /// A small buffer so pressing this near the start of a chapter jumps
        /// to the *previous* chapter rather than re-seeking to the same one.
        private static let rewatchBuffer: Duration = .seconds(3)

        private var previousChapterStart: Duration? {
            manager.item.fullChapterInfo?
                .compactMap(\.chapterInfo.startSeconds)
                .filter { $0 < manager.seconds - Self.rewatchBuffer }
                .max()
        }

        var body: some View {
            Button(
                "Previous Chapter",
                systemImage: VideoPlayerActionButton.previousChapter.systemImage
            ) {
                guard let start = previousChapterStart else { return }
                manager.proxy?.setSeconds(start)
            }
            .disabled(previousChapterStart == nil)
        }
    }
}
