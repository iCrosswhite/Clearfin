//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Defaults
import Foundation
import JellyfinAPI
import Logging

extension MediaPlayerItem {

    /// Builds a `MediaPlayerItem` for a completed download, playing the
    /// file on this device.
    ///
    /// DECISION (2026-08): this is deliberately a separate builder from
    /// `build(for:)` rather than a flag on it, because the online builder
    /// is a chain of four sequential network calls — full item fetch,
    /// chapters, a bandwidth test, and playback-info negotiation — none of
    /// which can succeed offline, and none of which are needed when the
    /// file is already sitting on disk. Everything required here was
    /// captured into the download folder at download time.
    ///
    /// Not `async` and not `throws`-on-network: the only failure mode is a
    /// missing/corrupt download.
    static func buildOffline(for downloadTask: DownloadTask) throws -> MediaPlayerItem {

        let logger = Logger.swiftfin()
        var item = downloadTask.item

        // Resume from where the movie was last left on this device. The
        // position saved in the download's metadata is from the moment it
        // was downloaded and says nothing about offline viewing since.
        let savedTicks = OfflineProgressStore.positionTicks(for: item)
        item.userData?.playbackPositionTicks = savedTicks

        guard let url = downloadTask.getMediaURL() else {
            logger.error("No local media file for downloaded item: \(item.displayTitle)")
            throw ErrorMessage(L10n.unknownError)
        }

        // The media source was captured in Metadata/Item.json when the
        // item was downloaded. It's used for track listings; an empty
        // fallback still plays, just without selectable audio/subtitle
        // tracks.
        let mediaSource = item.mediaSources?.first ?? MediaSourceInfo()

        // A downloaded file is played directly off disk, so no transcode
        // negotiation happens and no bitrate ceiling applies. `.max` also
        // avoids `getMaxBitrate`, which would otherwise run a bandwidth
        // test against a server we can't reach.
        let deviceProfile = DeviceProfile.build(
            for: Defaults[.VideoPlayer.videoPlayerType],
            compatibilityMode: .directPlay,
            maxBitrate: nil
        )

        return .init(
            baseItem: item,
            mediaSource: mediaSource,
            // No server play session exists for offline playback.
            playSessionID: "",
            url: url,
            requestedBitrate: .max,
            deviceProfile: deviceProfile,
            thumbnailProvider: nil,
            isOffline: true
        )
    }
}
