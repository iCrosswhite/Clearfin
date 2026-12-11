//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Combine
import Foundation

// MARK: - MediaSegmentObserver

/// Fetches ClearFin skip/mute segments for the current item and enforces
/// them during playback via the MediaPlayerManager.
///
/// Segment type convention (set by the ClearFin web interface):
///   - `Commercial`  → **mute**  (audio silenced; video continues playing)
///   - All other types (Intro, Outro, Preview, Recap, Unknown) → **skip** (jump to end of segment)
class MediaSegmentObserver: ViewModel, MediaPlayerObserver {

    // MARK: - Properties

    weak var manager: MediaPlayerManager? {
        didSet {
            if let manager {
                setup(with: manager)
            }
        }
    }

    private var segments: [ClearFinService.Segment] = []
    private var isMuted = false
    private var skippedUntil: Duration?
    private let itemID: String

    // MARK: - Init

    init(item: MediaPlayerItem) {
        self.itemID = item.baseItem.id ?? ""
        super.init()
    }

    // MARK: - Setup

    private func setup(with manager: MediaPlayerManager) {
        cancellables = []

        // Fetch segments now that we have an authenticated client
        Task { await fetchSegments() }

        // Monitor playback position every time it updates
        manager.secondsBox.$value
            .sink { [weak self] seconds in
                self?.handlePlaybackPosition(seconds)
            }
            .store(in: &cancellables)

        // Clean up on stop
        manager.actions
            .sink { [weak self] in self?.didReceive(action: $0) }
            .store(in: &cancellables)

        // Reset state when a new item loads
        manager.$playbackItem
            .sink { [weak self] _ in
                guard let self else { return }
                self.skippedUntil = nil
                if self.isMuted {
                    self.isMuted = false
                    manager.proxy?.setMuted(false)
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Fetch

    private func fetchSegments() async {
        guard itemID.isNotEmpty else { return }

        // Best-effort by design: no segments and an unreachable server are
        // treated the same here, since live enforcement simply has nothing
        // to act on either way. Downloads need to tell those apart and use
        // `ClearFinService.hasSegments` instead.
        self.segments = await ClearFinService.segments(itemID: itemID)

        logger.debug("ClearFin: loaded \(self.segments.count) segment(s) for item \(self.itemID)")
    }

    // MARK: - Playback Position Handling

    private func handlePlaybackPosition(_ currentSeconds: Duration) {
        guard let manager, !segments.isEmpty else { return }

        // Stand down when AVPlayer has already fully handled this item:
        // either the filtered file is playing (segments baked in), or a
        // non-Kids profile explicitly chose to watch the original —
        // in both cases there is nothing for this observer to enforce.
        // Only "liveEnforcement" (server-side filtering unavailable) and
        // "none" (not yet determined / VLC path) fall through below.
        if let avProxy = manager.proxy as? AVMediaPlayerProxy {
            switch avProxy.clearFinMode {
            case .filteredNative, .originalByChoice, .offline:
                // A mute may have been applied while the player was still
                // deciding which file to play; standing down must not leave
                // the sound off.
                if isMuted {
                    isMuted = false
                    avProxy.setMuted(false)
                }
                return
            case .none, .liveEnforcement:
                break
            }
        }

        // Don't enforce while paused — let the user scrub freely
        guard manager.playbackRequestStatus == .playing else { return }

        // Wait for a pending skip seek to land before processing again.
        // During a seek the player still reports positions inside the segment,
        // which would cause repeated setSeconds calls and a stutter loop.
        if let until = skippedUntil {
            if currentSeconds >= until {
                skippedUntil = nil
            } else {
                return
            }
        }

        for segment in segments {
            guard currentSeconds >= segment.startDuration, currentSeconds < segment.endDuration else { continue }

            if segment.isMute {
                // Mute segment: silence audio, keep playing
                if !isMuted {
                    isMuted = true
                    manager.proxy?.setMuted(true)
                }
            } else {
                // Skip segment: jump to its end, and suppress re-triggering until we land there.
                // fastSeek uses keyframe-aligned tolerance so AVPlayer doesn't have to decode
                // every frame between the last keyframe and the target — this makes the skip
                // feel nearly instantaneous on a network stream.
                skippedUntil = segment.endDuration
                manager.proxy?.fastSeek(segment.endDuration)
            }
            return
        }

        // Not inside any segment — restore audio if we were muting
        if isMuted {
            isMuted = false
            manager.proxy?.setMuted(false)
        }
    }

    // MARK: - Action Handling

    private func didReceive(action: MediaPlayerManager._Action) {
        switch action {
        case .stop:
            // Restore audio before teardown
            if isMuted {
                manager?.proxy?.setMuted(false)
                isMuted = false
            }
            skippedUntil = nil
            cancellables = []
        default:
            break
        }
    }
}
