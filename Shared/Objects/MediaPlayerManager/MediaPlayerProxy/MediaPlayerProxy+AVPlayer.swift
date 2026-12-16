//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import AVFoundation

// For `AVPlayerItem.navigationMarkerGroups` (chapters in the native player),
// which AVKit adds rather than AVFoundation.
import AVKit
import Combine
import Defaults
import FactoryKit
import Foundation
@preconcurrency import JellyfinAPI
import SwiftUI

// TODO: After NativeVideoPlayer is removed, can move bindings and
//       observers to AVPlayerView, like the VLC delegate
//       - wouldn't need to have MediaPlayerProxy: MediaPlayerObserver
// TODO: report playback information, see VLCUI.PlaybackInformation (dropped frames, etc.)
// TODO: report buffering state
// TODO: have set seconds with completion handler

// MARK: - SegmentTimelineMap

/// Maps between source-file time and composition time when ClearFin skip
/// segments have been edited out of the playing timeline.
///
/// All app-facing positions (progress reporting, scrubbing, resume) use
/// source time; the underlying AVPlayer plays a composition whose timeline
/// excludes the skipped ranges.
struct SegmentTimelineMap {

    /// Skipped ranges in source time, sorted, non-overlapping.
    let skips: [(start: Double, end: Double)]

    /// Convert a source-file position to the equivalent composition position.
    /// Positions inside a skipped range map to the cut point.
    func toComposition(_ sourceSeconds: Double) -> Double {
        var removed = 0.0
        for skip in skips {
            if sourceSeconds >= skip.end {
                removed += skip.end - skip.start
            } else if sourceSeconds > skip.start {
                removed += sourceSeconds - skip.start
            } else {
                break
            }
        }
        return sourceSeconds - removed
    }

    /// Convert a composition position back to the equivalent source-file position.
    func toSource(_ compositionSeconds: Double) -> Double {
        var result = compositionSeconds
        for skip in skips {
            if result >= skip.start {
                result += skip.end - skip.start
            } else {
                break
            }
        }
        return result
    }
}

// MARK: - AVMediaPlayerProxy

@MainActor
class AVMediaPlayerProxy: VideoMediaPlayerProxy {

    let isBuffering: PublishedBox<Bool> = .init(initialValue: false)

    /// How far ahead of the playhead the player has downloaded, in source-file
    /// time (the same clock as the progress bar). Equal to the playhead when
    /// nothing is buffered ahead. The playback bar draws this so a stall that
    /// is about to happen is visible beforehand.
    let bufferedSeconds: PublishedBox<Duration> = .init(initialValue: .zero)

    /// The "Skip Intro" / "Skip Credits" offer that applies right now, if
    /// playback is inside one. The player screen turns it into a button.
    let activeSkip: PublishedBox<ClearFinService.SkipOffer?> = .init(initialValue: nil)
    private var skipOffers: [ClearFinService.SkipOffer] = []
    var isScrubbing: Binding<Bool> = .constant(false)
    var scrubbedSeconds: Binding<Duration> = .constant(.zero)
    var videoSize: PublishedBox<CGSize> = .init(initialValue: .zero)
    let droppedFrames: PublishedBox<Int> = .init(initialValue: 0)
    let corruptedFrames: PublishedBox<Int> = .init(initialValue: 0)

    let avPlayerLayer: AVPlayerLayer
    let player: AVPlayer

//    private var rateObserver: NSKeyValueObservation!
    private var statusObserver: NSKeyValueObservation!
    private var timeControlStatusObserver: NSKeyValueObservation!
    private var loadedTimeRangesObserver: NSKeyValueObservation?
    private var playedToEndObserver: NSObjectProtocol?

    /// Non-nil while a slow connection is being played from the on-device
    /// copy (see `ClearFinPrefetch`). Removed when playback ends.
    private var prefetchProxy: PrefetchProxy?

    /// The same cushion for an unfiltered movie that the server streams in
    /// pieces (Apple TV only). Removed when playback ends.
    private var hlsProxy: HLSPrefetchProxy?

    // Stall log: when playback runs dry mid-movie, note when, where and how
    // long, and tell the server (see `noteTimeControl`).
    private var stallItemID: String?
    private var stallStartedAt: Date?
    private var stallPosition = 0.0
    private var stallAhead = 0.0
    private var hasPlayedYet = false
    private var lastSeekAt = Date.distantPast

    // Sound check: a record of anything that touched the audio, sent to the
    // server when the viewer skips back (what they do when the sound drops).
    private var audioEvents: [String] = []
    private var audioObservers: [NSKeyValueObservation] = []
    private var audioNotifications: Set<AnyCancellable> = []
    private var lastReportedPosition: Double?
    private var timeObserver: Any!
    private var managerItemObserver: AnyCancellable?
    private var managerStateObserver: AnyCancellable?

    /// Non-nil when the current item plays a composition with skip segments
    /// edited out. Used to convert between source time and composition time.
    private var skipMap: SegmentTimelineMap?

    enum ClearFinPlaybackMode {
        /// No ClearFin segments exist for this item.
        case none
        /// Playing the server-filtered file with segments already cut/muted in.
        /// MediaSegmentObserver must stand down entirely.
        case filteredNative
        /// A non-Kids profile explicitly chose to watch the original,
        /// unfiltered version. MediaSegmentObserver must stand down —
        /// this was a deliberate choice, not a fallback.
        case originalByChoice
        /// Segments exist but server-side filtering was unavailable
        /// (e.g. Pi unreachable). MediaSegmentObserver enforces live as before.
        case liveEnforcement
        /// Playing a downloaded file. Whatever filtering the user chose was
        /// applied at download time and is baked into the file on disk;
        /// the ClearFin server is not consulted (and is typically
        /// unreachable). MediaSegmentObserver must stand down.
        case offline
    }

    private(set) var clearFinMode: ClearFinPlaybackMode = .none

    /// Kids Jellyfin account username — always forced to the filtered
    /// version with no choice, never shown the filtered/original prompt.
    ///
    /// Defined in `ParentalGate`, which also decides whose PIN may unlock the
    /// protected settings. Two independent copies of "who is a child" would
    /// eventually disagree, and the failure would be silent.
    private static var kidsUsername: String {
        ParentalGate.kidsUsername
    }

    weak var manager: MediaPlayerManager? {
        didSet {
            for var o in observers {
                o.manager = manager
            }

            if let manager {
                managerItemObserver = manager.$playbackItem
                    .sink { playbackItem in
                        if let playbackItem {
                            self.playNew(item: playbackItem)
                        }
                    }

                managerStateObserver = manager.$state
                    .sink { state in
                        switch state {
                        case .stopped:
                            self.playbackStopped()
                        default: break
                        }
                    }
            } else {
                managerItemObserver?.cancel()
                managerStateObserver?.cancel()
            }
        }
    }

    var observers: [any MediaPlayerObserver] = [
        NowPlayableObserver(),
    ]

    init() {
        self.player = AVPlayer()
        self.avPlayerLayer = AVPlayerLayer(player: player)

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 1, preferredTimescale: 1000),
            queue: .main
        ) { newTime in
            // Report positions in source-file time so progress, scrubbing,
            // and resume all stay consistent with the original file.
            let sourceSeconds = self.skipMap?.toSource(newTime.seconds) ?? newTime.seconds
            let newSeconds = Duration.seconds(sourceSeconds)

            self.checkForSkipBack(to: sourceSeconds)

            if !self.isScrubbing.wrappedValue {
                self.scrubbedSeconds.wrappedValue = newSeconds
            }

            self.manager?.seconds = newSeconds
            self.updateBuffered()
            self.updateSkip(at: sourceSeconds)
        }
    }

    /// Shows the skip button while the playhead is inside an offered stretch.
    private func updateSkip(at sourceSeconds: Double) {
        let current = skipOffers.first { sourceSeconds >= $0.startSeconds - 0.5 && sourceSeconds < $0.endSeconds - 1 }
        if current?.id != activeSkip.value?.id {
            activeSkip.value = current
        }
    }

    /// Jumps to the end of the offered stretch (the very end of the movie for credits that run to it).
    func skip(_ offer: ClearFinService.SkipOffer) {
        let duration = player.currentItem?.duration.seconds
        var target = offer.endSeconds
        if let duration, duration.isFinite {
            let inSource = skipMap?.toSource(duration) ?? duration
            target = min(target, inSource - 0.5)
        }
        activeSkip.value = nil
        setSeconds(.seconds(max(0, target)))
    }

    /// Whether this proxy is still the one whose playback is wanted.
    var isCurrentPlayback: Bool {
        guard let manager, manager.state != .stopped else { return false }
        return manager === Container.shared.mediaPlayerManager()
    }

    private func playbackReachedEnd() {
        guard let manager else { return }
        // The manager only treats an ending as natural when the position is at
        // the runtime; a filtered copy's last reported position can fall a
        // little short of it (skipped credits, cut scenes), so say so plainly.
        if let runtime = manager.item.runtime {
            manager.seconds = runtime
        }
        manager.ended()
    }

    /// Reads how much of the current item is downloaded past the playhead.
    private func updateBuffered() {
        guard let item = player.currentItem else {
            bufferedSeconds.value = .zero
            return
        }

        let now = player.currentTime().seconds
        guard now.isFinite else { return }

        var end = now
        for value in item.loadedTimeRanges {
            let range = value.timeRangeValue
            if range.start.seconds - 0.5 <= now, now <= range.end.seconds + 0.5 {
                end = max(end, range.end.seconds)
            }
        }

        // When playing from the on-device copy, what's been downloaded ahead
        // is far more than the player's own ~40 seconds; show that, and keep
        // the downloader working just ahead of where the viewer is.
        if let prefetchProxy, let duration = player.currentItem?.duration.seconds, duration.isFinite, duration > 0 {
            let offset = Int64(Double(prefetchProxy.size) * min(max(now / duration, 0), 1))
            prefetchProxy.setPlayhead(offset)
            end = max(end, prefetchProxy.contiguousFraction(from: offset) * duration)
        }
        if let hlsProxy {
            // Only while playing: before a resume has landed the player still
            // reads zero, which would send the download back to the start.
            if player.timeControlStatus == .playing {
                hlsProxy.setPlayhead(now)
            }
            end = max(end, now + hlsProxy.secondsAhead(of: now))
        }

        let source = skipMap?.toSource(end) ?? end
        if abs(source - bufferedSeconds.value.seconds) > 0.5 {
            bufferedSeconds.value = .seconds(source)
        }
    }

    /// Watches for the picture freezing mid-movie (the spinner) and reports
    /// each one, so patchy Wi-Fi can be diagnosed afterwards. The first start,
    /// seeks and pauses are not stalls.
    private func noteTimeControl(_ status: AVPlayer.TimeControlStatus) {
        switch status {
        case .playing:
            if let started = stallStartedAt {
                stallStartedAt = nil
                let seconds = Date().timeIntervalSince(started)
                if seconds >= 1.5, let itemID = stallItemID {
                    let position = stallPosition
                    let ahead = stallAhead
                    let mode = stallMode
                    Task {
                        await ClearFinService.reportStall(
                            itemID: itemID,
                            position: position,
                            seconds: seconds,
                            ahead: ahead,
                            mode: mode
                        )
                    }
                }
            }
            hasPlayedYet = true
        case .waitingToPlayAtSpecifiedRate:
            guard hasPlayedYet, stallStartedAt == nil, Date().timeIntervalSince(lastSeekAt) > 4 else { return }
            let now = player.currentTime().seconds
            guard now.isFinite else { return }
            stallStartedAt = Date()
            stallPosition = skipMap?.toSource(now) ?? now
            stallAhead = secondsAhead(at: now)
        case .paused:
            stallStartedAt = nil
        @unknown default: ()
        }
    }

    private func secondsAhead(at now: Double) -> Double {
        var end = now
        for value in player.currentItem?.loadedTimeRanges ?? [] {
            let range = value.timeRangeValue
            if range.start.seconds - 0.5 <= now, now <= range.end.seconds + 0.5 {
                end = max(end, range.end.seconds)
            }
        }
        if let prefetchProxy, let duration = player.currentItem?.duration.seconds, duration.isFinite, duration > 0 {
            let offset = Int64(Double(prefetchProxy.size) * min(max(now / duration, 0), 1))
            end = max(end, prefetchProxy.contiguousFraction(from: offset) * duration)
        }
        if let hlsProxy {
            end = max(end, now + hlsProxy.secondsAhead(of: now))
        }
        return max(0, end - now)
    }

    private var stallMode: String {
        if let prefetchProxy {
            return prefetchProxy.isWindowed ? "cushion" : "download-ahead"
        }
        if hlsProxy != nil {
            return "cushion"
        }
        return clearFinMode == .filteredNative ? "direct-filtered" : "direct"
    }

    func play() {
        player.play()
    }

    // MARK: - Sound check

    private func noteAudioEvent(_ text: String) {
        let time = Date().formatted(date: .omitted, time: .standard)
        audioEvents = Array((audioEvents + ["\(time) \(text)"]).suffix(8))
        manager?.logger.info("ClearFin sound: \(text)")
    }

    private func startSoundCheck(for item: AVPlayerItem) {
        audioEvents = []
        audioNotifications = []
        audioObservers = [
            player.observe(\.isMuted, options: [.new]) { [weak self] player, _ in
                let muted = player.isMuted
                DispatchQueue.main.async { self?.noteAudioEvent("player muted=\(muted)") }
            },
            player.observe(\.volume, options: [.new]) { [weak self] player, _ in
                let volume = player.volume
                DispatchQueue.main.async { self?.noteAudioEvent("player volume=\(volume)") }
            },
        ]

        let names: [(Notification.Name, String)] = [
            (AVAudioSession.routeChangeNotification, "audio route changed"),
            (AVAudioSession.interruptionNotification, "audio interrupted"),
            (AVAudioSession.mediaServicesWereResetNotification, "media services reset"),
            (AVAudioSession.silenceSecondaryAudioHintNotification, "other audio started or stopped"),
            (AVPlayerItem.newErrorLogEntryNotification, "player error logged"),
            (AVPlayerItem.playbackStalledNotification, "playback stalled"),
        ]
        for (name, text) in names {
            NotificationCenter.default.publisher(for: name)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.noteAudioEvent(text) }
                .store(in: &audioNotifications)
        }

        // Skips made with Apple's own controls don't pass through `setSeconds`;
        // without this the buffering after one would be logged as a stall.
        NotificationCenter.default.publisher(for: AVPlayerItem.timeJumpedNotification, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.lastSeekAt = Date()
                self?.stallStartedAt = nil
            }
            .store(in: &audioNotifications)
    }

    /// A short jump backwards is what a viewer does when the sound has gone, so
    /// send the player's audio state as it was found at that moment.
    private func checkForSkipBack(to position: Double) {
        defer { lastReportedPosition = position }
        guard let previous = lastReportedPosition, let itemID = stallItemID,
              previous - position > 3, previous - position < 90 else { return }

        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs
            .map { "\($0.portType.rawValue) \($0.portName) \($0.channels?.count ?? 0)ch" }
            .joined(separator: ", ")
        let error = player.currentItem?.errorLog()?.events.last
        let detail = [
            "muted=\(player.isMuted)",
            "volume=\(player.volume)",
            "output=\(outputs.isEmpty ? "none" : outputs)",
            "channels=\(session.outputNumberOfChannels)",
            error.map { "error=\($0.errorStatusCode) \($0.errorComment ?? "")" },
        ]
            .compactMap(\.self)
            .joined(separator: " · ")
        let text = ([detail] + audioEvents).joined(separator: " | ")
        let mode = stallMode
        let ahead = secondsAhead(at: player.currentTime().seconds)
        Task {
            await ClearFinService.reportStall(
                itemID: itemID,
                position: previous,
                seconds: 0,
                ahead: ahead,
                mode: mode,
                detail: text
            )
        }
    }

    func pause() {
        player.pause()
    }

    func stop() {
        player.pause()
    }

    func jumpForward(_ seconds: Duration) {
        lastSeekAt = Date()
        let currentTime = player.currentTime()
        let newTime = currentTime + CMTime(seconds: seconds.seconds, preferredTimescale: 1000)
        player.seek(to: newTime, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func jumpBackward(_ seconds: Duration) {
        lastSeekAt = Date()
        let currentTime = player.currentTime()
        let newTime = max(.zero, currentTime - CMTime(seconds: seconds.seconds, preferredTimescale: 1000))
        player.seek(to: newTime, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func setSeconds(_ seconds: Duration) {
        lastSeekAt = Date()
        // Incoming positions are in source-file time; convert to composition time.
        let target = skipMap?.toComposition(seconds.seconds) ?? seconds.seconds
        let time = CMTime(seconds: target, preferredTimescale: 1000)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func fastSeek(_ seconds: Duration) {
        lastSeekAt = Date()
        let target = skipMap?.toComposition(seconds.seconds) ?? seconds.seconds
        let time = CMTime(seconds: target, preferredTimescale: 1000)
        player.seek(to: time, toleranceBefore: .positiveInfinity, toleranceAfter: .positiveInfinity) { [weak self] finished in
            guard finished, let self else { return }
            self.player.play()
        }
    }

    func setMuted(_ muted: Bool) {
        player.isMuted = muted
    }

    // TODO: complete
    func setRate(_ rate: Float) {}
    func setAudioStream(_ stream: MediaStream) {}
    func setSubtitleStream(_ stream: MediaStream) {}

    func setAspectFill(_ aspectFill: Bool) {
        avPlayerLayer.videoGravity = aspectFill ? .resizeAspectFill : .resizeAspect
    }

    var videoPlayerBody: some View {
        AVPlayerView()
            .environmentObject(self)
    }
}

// MARK: - ClearFin Server-Side Filtering

//
// ClearFin segments are cut out of the movie *before* playback starts, by
// the clearfin-web server on the Pi (ffmpeg stream-copy remux — fast, no
// re-encode). The app just plays the resulting file straight through, so
// there is no seek or composition boundary to glitch on at play time.
//
// SegmentTimelineMap is kept only so progress/resume/scrubbing can be
// reported in original source-file time even though the filtered file's
// internal timeline is shorter.

extension AVMediaPlayerProxy {

    /// Asks the ClearFin server to build (or fetch from cache) a filtered
    /// copy of this item with skip segments already cut out. Blocking —
    /// the remux is fast (stream copy, no re-encode). Returns nil if there
    /// are no segments or preparation fails, in which case the original
    /// stream is used and MediaSegmentObserver falls back to live enforcement.
    ///
    /// Streaming intentionally swallows the failure reason here; the
    /// fallback to live enforcement is a reasonable outcome. Downloads
    /// can't fall back that way, so they call `ClearFinService` directly
    /// and surface the error instead.
    private func prepareFilteredURL(itemID: String) async -> URL? {
        // Show the waiting state immediately. The server only starts
        // reporting real progress once ffmpeg is underway, and for a cached
        // copy it never reports at all — so seed a 0% state rather than
        // leaving the screen blank for the first poll interval.
        await MainActor.run {
            manager?.clearFinBuildProgress = .init(percent: 0, label: L10n.clearFinPreparing)
        }

        // Poll alongside the blocking prepare call. Cancelled in `defer`
        // below, so it can't outlive the request it's reporting on.
        let progressTask = Task { [weak manager] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }

                guard let progress = await ClearFinService.buildProgress(itemID: itemID) else {
                    continue
                }

                await MainActor.run {
                    manager?.clearFinBuildProgress = progress
                }
            }
        }

        defer {
            progressTask.cancel()
            Task { @MainActor [weak manager] in
                manager?.clearFinBuildProgress = nil
            }
        }

        guard let result = try? await ClearFinService.prepareFilteredCopy(itemID: itemID),
              case let .filtered(url) = result
        else { return nil }

        return url
    }

    /// Builds the AVPlayerItem for playback.
    ///
    /// If ClearFin segments exist for this item:
    ///   - Kids profile (username "Children") is always forced to the
    ///     filtered version — no prompt, no choice.
    ///   - Any other profile is shown a "Watch Filtered" / "Watch Original"
    ///     prompt and their choice is respected exactly, with no live
    ///     enforcement fallback if they pick original.
    ///
    /// Falls back to the original stream (with live segment enforcement via
    /// MediaSegmentObserver) only if server-side filtering itself fails.
    private func makePlayerItem(for item: MediaPlayerItem) async -> AVPlayerItem {
        skipMap = nil
        clearFinMode = .none
        stopPrefetch()

        // Offline playback: the filter decision was made and applied at
        // download time, so the file on disk is already what the user
        // asked for. Re-running this chain would stall on an unreachable
        // ClearFin server and, if it somehow succeeded, would filter an
        // already-filtered file. Nothing to do but play it.
        if item.isOffline {
            clearFinMode = .offline
            return AVPlayerItem(asset: AVURLAsset(url: item.url))
        }

        guard let itemID = item.baseItem.id else {
            return await unfilteredItem(for: item)
        }

        let segments = await ClearFinService.segments(itemID: itemID)
        guard !segments.isEmpty else {
            return await unfilteredItem(for: item)
        }

        let username = manager?.userSession?.user.username
        let isKidsProfile = username == Self.kidsUsername

        if !isKidsProfile {
            let wantsFiltered = await manager?.requestClearFinFilterChoice(
                title: item.baseItem.displayTitle
            ) ?? true

            guard wantsFiltered else {
                clearFinMode = .originalByChoice
                manager?.logger.debug("ClearFin: profile '\(username ?? "unknown")' chose original, unfiltered")
                return await unfilteredItem(for: item)
            }
        }

        guard let filteredURL = await prepareFilteredURL(itemID: itemID) else {
            manager?.logger.debug("ClearFin: server-side filtering unavailable, falling back to live enforcement")
            clearFinMode = .liveEnforcement
            return await unfilteredItem(for: item)
        }

        // Build the skip map (for time reporting only) from the skip-type
        // segments, matching the padding the server applied when cutting.
        var skips: [(start: Double, end: Double)] = []
        var lastEnd = 0.0
        for segment in segments where !segment.isMute {
            let start = max(segment.startSeconds - 1, lastEnd)
            let end = max(start, segment.endSeconds + 1)
            skips.append((start: start, end: end))
            lastEnd = end
        }

        skipMap = skips.isEmpty ? nil : SegmentTimelineMap(skips: skips)
        clearFinMode = .filteredNative
        manager?.logger.debug("ClearFin: playing server-filtered file with \(skips.count) cut(s) for profile '\(username ?? "unknown")'")

        // On a connection too slow for the movie, download ahead first and
        // play from the on-device copy; otherwise play straight from the server.
        let sourceRuntime = item.baseItem.runtime?.seconds ?? 0
        let removed = skips.reduce(0.0) { $0 + ($1.end - $1.start) }
        let fileDuration = sourceRuntime - removed
        let resume = max(0, (item.baseItem.startSeconds?.seconds ?? 0) - Double(Defaults[.VideoPlayer.resumeOffset]))
        let startInFile = skipMap?.toComposition(resume) ?? resume

        switch await ClearFinPrefetch.prepare(url: filteredURL, duration: fileDuration, start: startInFile, manager: manager) {
        case .direct:
            break
        case let .prefetch(proxy):
            prefetchProxy = proxy
            return AVPlayerItem(asset: AVURLAsset(url: proxy.localURL))
        case .cancelled:
            break
        }
        return AVPlayerItem(asset: AVURLAsset(url: filteredURL))
    }

    /// The original movie, with the same ten-minute cushion a filtered copy
    /// gets on the Apple TVs. Anything that goes wrong setting it up leaves the
    /// player talking to the server directly, as before.
    private func unfilteredItem(for item: MediaPlayerItem) async -> AVPlayerItem {
        let direct = { AVPlayerItem(asset: AVURLAsset(url: item.url)) }

        #if os(tvOS)
        let duration = item.baseItem.runtime?.seconds ?? 0
        let resume = max(0, (item.baseItem.startSeconds?.seconds ?? 0) - Double(Defaults[.VideoPlayer.resumeOffset]))

        // A file the player can read as it is.
        guard item.url.pathExtension.lowercased() == "m3u8" else {
            guard case let .prefetch(proxy) = await ClearFinPrefetch.prepare(
                url: item.url,
                duration: duration,
                start: resume,
                manager: manager
            ) else { return direct() }
            prefetchProxy = proxy
            return AVPlayerItem(asset: AVURLAsset(url: proxy.localURL))
        }

        // One the server repackages into pieces as it goes (most MKVs).
        PrefetchProxy.clearStaleFiles()
        let proxy = HLSPrefetchProxy(remoteURL: item.url, startAt: resume, ahead: PrefetchGate.cushionSeconds)
        do {
            try await proxy.start()
        } catch {
            proxy.stop()
            manager?.logger.debug("ClearFin prefetch: no cushion for this stream (\(error))")
            return direct()
        }
        hlsProxy = proxy
        return AVPlayerItem(asset: AVURLAsset(url: proxy.localURL))
        #else
        return direct()
        #endif
    }

    private func stopPrefetch() {
        prefetchProxy?.stop()
        prefetchProxy = nil
        hlsProxy?.stop()
        hlsProxy = nil
    }
}

// MARK: - Playback Lifecycle

extension AVMediaPlayerProxy {

    private func playbackStopped() {
        player.pause()

        if let timeObserver {
            DispatchQueue.main.async {
                self.player.removeTimeObserver(timeObserver)
                self.timeObserver = nil
            }
        }

        if let statusObserver {
            statusObserver.invalidate()
            self.statusObserver = nil
        }

        if let timeControlStatusObserver {
            timeControlStatusObserver.invalidate()
            self.timeControlStatusObserver = nil
        }

        if let playedToEndObserver {
            NotificationCenter.default.removeObserver(playedToEndObserver)
            self.playedToEndObserver = nil
        }
        loadedTimeRangesObserver?.invalidate()
        loadedTimeRangesObserver = nil
        bufferedSeconds.value = .zero
        stopPrefetch()
    }

    private func playNew(item: MediaPlayerItem) {
        Task { @MainActor in
            await self.startPlayback(of: item)
        }
    }

    private func startPlayback(of item: MediaPlayerItem) async {
        let baseItem = item.baseItem

        let newAVPlayerItem = await makePlayerItem(for: item)

        // The viewer may have closed the player during a long wait (building the
        // filtered copy, waiting on a slow connection) and may even have started
        // something else since. A playback that has been abandoned or replaced
        // must not start now: it would play underneath whatever is on screen.
        // (A manager that is gone altogether counts as abandoned; checking only
        // for "stopped" let exactly that case through.)
        guard isCurrentPlayback else {
            stopPrefetch()
            return
        }
        newAVPlayerItem.externalMetadata = baseItem.avMetadata

        // Let the server know which version this is, for the parent's Controls screen.
        if clearFinMode != .offline {
            let filtered = clearFinMode == .filteredNative
            let reportedItemID = baseItem.id
            Task { await ClearFinService.reportPlayMode(itemID: reportedItemID, filtered: filtered) }
        }
        stallItemID = baseItem.id
        hasPlayedYet = false
        stallStartedAt = nil
        lastReportedPosition = nil
        startSoundCheck(for: newAVPlayerItem)

        // Chapters for the native player. `makePlayerItem` has just decided
        // whether this is the original file or a ClearFin-cut copy and set
        // `skipMap` accordingly, so the mapping below has to be read after it
        // returns, not before.
        //
        // On a filtered copy the removed ranges shift everything after them
        // earlier, and a chapter that begins inside a cut no longer exists at
        // all — `toComposition` collapses such a position onto the cut point,
        // which is detected here and dropped rather than shown as a
        // zero-length chapter sitting on a seam.
        //
        // tvOS only: `navigationMarkerGroups` and `AVNavigationMarkersGroup`
        // aren't part of AVKit on iOS, where `AVPlayerViewController` has no
        // chapter list. See `BaseItemDto+NavigationMarkers`.
        #if os(tvOS)
        newAVPlayerItem.navigationMarkerGroups = {
            let group: AVNavigationMarkersGroup? = if let skipMap {
                baseItem.avNavigationMarkersGroup { sourceSeconds in
                    let isInsideCut = skipMap.skips.contains { skip in
                        sourceSeconds > skip.start && sourceSeconds < skip.end
                    }
                    return isInsideCut ? nil : skipMap.toComposition(sourceSeconds)
                }
            } else {
                baseItem.avNavigationMarkersGroup()
            }

            return group.map { [$0] } ?? []
        }()
        #endif

        player.replaceCurrentItem(with: newAVPlayerItem)

        skipOffers = []
        activeSkip.value = nil
        if clearFinMode != .offline {
            let itemID = baseItem.id
            Task { [weak self] in
                let offers = await ClearFinService.skipOffers(itemID: itemID)
                await MainActor.run { self?.skipOffers = offers }
            }
        }

        // This player never told the app the movie had ended (only the VLC one
        // did), so at the end of a film nothing closed the player and Apple's
        // controls were left to start it over. Report the ending, which closes
        // the player and goes back to the movie's page (or on to the next episode).
        player.actionAtItemEnd = .pause
        if let playedToEndObserver {
            NotificationCenter.default.removeObserver(playedToEndObserver)
        }
        playedToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: newAVPlayerItem,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.playbackReachedEnd() }
        }

        loadedTimeRangesObserver?.invalidate()
        loadedTimeRangesObserver = player.observe(\.currentItem?.loadedTimeRanges, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.updateBuffered() }
        }

        // TODO: protect against paused
//        rateObserver = player.observe(\.rate, options: [.new, .initial]) { _, value in
//            DispatchQueue.main.async {
//                self.manager?.set(rate: value.newValue ?? 1.0)
//            }
//        }

        timeControlStatusObserver = player.observe(\.timeControlStatus, options: [.new, .initial]) { player, _ in
            let timeControlStatus = player.timeControlStatus

            DispatchQueue.main.async {
                self.noteTimeControl(timeControlStatus)
                switch timeControlStatus {
                case .paused:
                    self.manager?.setPlaybackRequestStatus(status: .paused)
                case .waitingToPlayAtSpecifiedRate: ()
                // TODO: buffering
                case .playing:
                    self.manager?.setPlaybackRequestStatus(status: .playing)
                @unknown default: ()
                }
            }
        }

        // TODO: proper handling of none/unknown states
        statusObserver = player.observe(\.currentItem?.status, options: [.new, .initial]) { _, value in
            guard let newValue = value.newValue else { return }
            switch newValue {
            case .failed:
                if let error = self.player.error {
                    DispatchQueue.main.async {
                        self.manager?.error(ErrorMessage("AVPlayer error: \(error.localizedDescription)"))
                    }
                }
            case .none, .readyToPlay, .unknown:
                let startSeconds = max(.zero, (baseItem.startSeconds ?? .zero) - Duration.seconds(Defaults[.VideoPlayer.resumeOffset]))

                DispatchQueue.main.async {
                    // Resume position is in source-file time; convert to
                    // composition time if skips are edited out.
                    let target = self.skipMap?.toComposition(startSeconds.seconds) ?? startSeconds.seconds

                    self.player.seek(
                        to: CMTime(seconds: target, preferredTimescale: 600),
                        toleranceBefore: .zero,
                        toleranceAfter: .zero,
                        completionHandler: { _ in
                            self.play()
                        }
                    )
                }
            @unknown default: ()
            }
        }
    }
}

// MARK: - AVPlayerView

extension AVMediaPlayerProxy {

    struct AVPlayerView: PlatformViewRepresentable {

        @EnvironmentObject
        private var proxy: AVMediaPlayerProxy
        @EnvironmentObject
        private var scrubbedSeconds: PublishedBox<Duration>

        func makeUIView(context: Context) -> UIView {
//            proxy.isScrubbing = context.environment.isScrubbing
//            proxy.scrubbedSeconds = $scrubbedSeconds.value
            UIAVPlayerView(proxy: proxy)
        }

        func updateUIView(_ uiView: UIView, context: Context) {}
    }

    private class UIAVPlayerView: UIView {

        let proxy: AVMediaPlayerProxy

        init(proxy: AVMediaPlayerProxy) {
            self.proxy = proxy
            super.init(frame: .zero)
            layer.addSublayer(proxy.avPlayerLayer)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            proxy.avPlayerLayer.frame = bounds
        }
    }
}
