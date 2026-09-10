//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI

extension VideoPlayer.PlaybackControls.Toolbar.ActionButtons {

    struct NextChapter: View {

        @EnvironmentObject
        private var manager: MediaPlayerManager

        private var nextChapterStart: Duration? {
            manager.item.fullChapterInfo?
                .compactMap(\.chapterInfo.startSeconds)
                .filter { $0 > manager.seconds }
                .min()
        }

        var body: some View {
            Button(
                "Next Chapter",
                systemImage: VideoPlayerActionButton.nextChapter.systemImage
            ) {
                guard let start = nextChapterStart else { return }
                manager.proxy?.setSeconds(start)
            }
            .disabled(nextChapterStart == nil)
        }
    }
}
