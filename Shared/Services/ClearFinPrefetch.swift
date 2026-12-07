//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Foundation

/// Decides, when a movie starts, whether this connection can play it straight
/// from the server or needs to download ahead first — and if so, holds
/// playback with an honest "ready in N minutes" until the rest of the movie
/// can arrive faster than it plays.
///
/// DECISION (2026-10): AVPlayer only buffers about 40 seconds ahead, so on a
/// connection slower than the movie it stalls over and over and nothing the
/// app does to the player can build a cushion. See `PrefetchProxy`; the
/// decision itself is in `PrefetchGate`.
enum ClearFinPrefetch {

    typealias Outcome = PrefetchGate.Outcome

    /// Apple TVs keep a rolling ten-minute cushion; Apple's own player only
    /// holds about 40 seconds, which a Wi-Fi dip can outlast.
    private static var wantsCushion: Bool {
        #if os(tvOS)
        true
        #else
        false
        #endif
    }

    /// - Parameters:
    ///   - duration: length of the file being fetched, in seconds.
    ///   - start: where playback will begin, in seconds into that file.
    @MainActor
    static func prepare(
        url: URL,
        duration: Double,
        start: Double,
        manager: MediaPlayerManager?
    ) async -> Outcome {
        manager?.clearFinStartNowRequested = false

        let outcome = await PrefetchGate.run(
            url: url,
            duration: duration,
            start: start,
            cushion: Self.wantsCushion,
            isCancelled: { Task.isCancelled || manager == nil || manager?.state == .stopped },
            startNowRequested: { manager?.clearFinStartNowRequested == true },
            report: { status in
                manager?.clearFinBuildProgress = status.map {
                    .init(percent: $0.percent, label: $0.detail, title: $0.title, canStartNow: true)
                }
            },
            log: { manager?.logger.debug("ClearFin prefetch: \($0)") }
        )

        manager?.clearFinStartNowRequested = false
        return outcome
    }
}
