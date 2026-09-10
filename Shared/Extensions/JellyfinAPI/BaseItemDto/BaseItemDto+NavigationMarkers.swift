//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

// AVKit, not AVFoundation: `AVNavigationMarkersGroup` and the
// `AVPlayerItem.navigationMarkerGroups` property it feeds both live in AVKit,
// even though everything else here (`AVTimedMetadataGroup`,
// `AVMutableMetadataItem`, `CMTime`) comes from AVFoundation.
import AVKit
import JellyfinAPI

// tvOS only. `AVNavigationMarkersGroup` and `navigationMarkerGroups` exist on
// tvOS and visionOS but not iOS — iPhone's `AVPlayerViewController` has no
// chapter list to feed, so Apple never shipped the API there. Compiling this
// into the iOS target fails with "cannot find type in scope".
//
// Nothing is lost on iOS: chapters there come from Swiftfin's own player UI
// (`MediaChaptersSupplement`), which is the path this file exists to
// substitute for on the TV.
#if os(tvOS)

extension BaseItemDto {

    /// Chapters expressed as an `AVNavigationMarkersGroup`, for the native
    /// `AVPlayerViewController`.
    ///
    /// DECISION (2026-08): chapters were missing during playback because the
    /// app has two players and only one of them had chapter support.
    ///
    /// Swiftfin's own player renders chapters through
    /// `MediaChaptersSupplement` and the markers drawn on `PlaybackProgress`.
    /// Clearfin defaults `videoPlayerType` to `.native` (VLC can't mute, and
    /// muting is what the whole filtering feature depends on), so none of
    /// that UI is ever on screen — `AVPlayerViewController` draws its own
    /// controls. The chapter data was arriving correctly the whole time; it
    /// simply had nowhere to go.
    ///
    /// `navigationMarkerGroups` is AVKit's supported route for this: given a
    /// group of `AVTimedMetadataGroup`s, the native player builds a Chapters
    /// list and marks the scrub bar itself. Each marker needs a real time
    /// *range*, not just a start, so a chapter runs until the next one begins
    /// and the last runs to the end of the item.
    ///
    /// - Parameter mapSeconds: Converts a position on Jellyfin's timeline to
    ///   a position on the timeline actually being played, returning `nil` to
    ///   drop the chapter entirely. This exists for ClearFin's filtered
    ///   copies, where cuts mean the file is shorter than the item Jellyfin
    ///   describes and unmapped chapter times would drift further off with
    ///   every cut. Defaults to the identity mapping for unfiltered playback.
    func avNavigationMarkersGroup(
        mapSeconds: (Double) -> Double? = { $0 }
    ) -> AVNavigationMarkersGroup? {

        guard let chapters, chapters.isNotEmpty else { return nil }

        let ordered = chapters
            .compactMap { chapter -> (start: Double, title: String)? in
                guard let startSeconds = chapter.startSeconds else { return nil }
                return (startSeconds.seconds, chapter.displayTitle)
            }
            .sorted { $0.start < $1.start }

        guard ordered.isNotEmpty else { return nil }

        let runtimeSeconds = runtime?.seconds

        let markers: [AVTimedMetadataGroup] = ordered
            .enumerated()
            .compactMap { index, chapter in

                // A chapter ends where the next one starts; the final chapter
                // ends with the item. Without a known runtime there's nothing
                // sensible to close the last one with, so it's dropped rather
                // than given an arbitrary length.
                let rawEnd = index + 1 < ordered.count
                    ? ordered[index + 1].start
                    : runtimeSeconds

                guard let start = mapSeconds(chapter.start),
                      let rawEnd,
                      let end = mapSeconds(rawEnd),
                      end > start
                else { return nil }

                let title = AVMutableMetadataItem()
                title.identifier = .commonIdentifierTitle
                title.value = chapter.title as NSString
                title.extendedLanguageTag = "und"

                return AVTimedMetadataGroup(
                    items: [title],
                    timeRange: CMTimeRange(
                        start: CMTime(seconds: start, preferredTimescale: 600),
                        end: CMTime(seconds: end, preferredTimescale: 600)
                    )
                )
            }

        guard markers.isNotEmpty else { return nil }

        return AVNavigationMarkersGroup(
            title: nil,
            timedNavigationMarkers: markers
        )
    }
}

#endif
