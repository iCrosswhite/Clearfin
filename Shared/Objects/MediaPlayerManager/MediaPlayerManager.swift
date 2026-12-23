//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Combine
import Defaults
import FactoryKit
import Foundation
import JellyfinAPI
import VLCUI

// TODO: proper error catching
// TODO: be a UserSessionService?

typealias MediaPlayerManagerPublisher = LegacyEventPublisher<MediaPlayerManager?>

extension Scope {
    static let session = Cached()
}

extension Container {

    var mediaPlayerManagerPublisher: Factory<MediaPlayerManagerPublisher> {
        self { MediaPlayerManagerPublisher() }
            .singleton
    }

    var mediaPlayerManager: Factory<MediaPlayerManager> {
        self { @MainActor in
            .init(
                playbackItem: .init(
                    baseItem: .init(),
                    mediaSource: .init(),
                    playSessionID: "",
                    url: URL(string: "/")!,
                    deviceProfile: .init()
                )
            )
        }
        .scope(.session)
    }
}

import StatefulMacros

@MainActor
@Stateful
final class MediaPlayerManager: ViewModel {

    @CasePathable
    enum Action {
        case ended
        case error
        case playNewItem(provider: MediaPlayerItemProvider)
        case setBitrate(bitrate: PlaybackBitrate)
        case setPlaybackRequestStatus(status: PlaybackRequestStatus)
        case setRate(rate: Float)
        case setTrack(type: MediaStreamType, from: Int?, to: Int? = nil)
        case start
        case stop
        case togglePlayPause

        var transition: Transition {
            switch self {
            case .error:
                .to(.error)
                    .invalid(.stopped)
            case .playNewItem, .start:
                .to(.loadingItem, then: .playback)
                    .invalid(.stopped)
            case .stop:
                .to(.stopped)
            default:
                .none
                    .invalid(.stopped)
            }
        }
    }

    enum State {
        case error
        case initial
        case loadingItem
        case playback
        case stopped
    }

    /// A status indicating the player's request for media playback.
    enum PlaybackRequestStatus {

        /// The player requests media playback
        case playing

        /// The player is paused
        case paused
    }

    @Published
    var playbackItem: MediaPlayerItem? = nil {
        didSet {
            if let playbackItem {
                self.item = playbackItem.baseItem
                seconds = playbackItem.baseItem.startSeconds ?? .zero
                playbackItem.manager = self
                setSupplements()

                logger.info(
                    "Playing new item",
                    metadata: [
                        "itemID": .stringConvertible(playbackItem.baseItem.id ?? "Unknown"),
                        "itemTitle": .stringConvertible(playbackItem.baseItem.displayTitle),
                        "url": .stringConvertible(playbackItem.url.absoluteString),
                        "isTranscoding": .stringConvertible(playbackItem.mediaSource.transcodingURL != nil),
                        // Chapter diagnostics, kept after the "no chapters on tvOS"
                        // investigation closed. `rawChapters` is what the server sent;
                        // `fullChapterInfo` is what Swiftfin's own player gates on.
                        //
                        // Note that neither number says anything about the native
                        // player, which is Clearfin's default and draws its own
                        // controls — its chapters come from `navigationMarkerGroups`,
                        // set in `AVMediaPlayerProxy.startPlayback`. A healthy
                        // `rawChapters` count here alongside no chapters on screen
                        // means the native path is at fault, not the data.
                        "rawChapters": .stringConvertible(playbackItem.baseItem.chapters?.count ?? -1),
                        "fullChapterInfo": .stringConvertible(playbackItem.baseItem.fullChapterInfo?.count ?? -1),
                        "supplements": .stringConvertible(supplements.map(\.displayTitle).joined(separator: ",")),
                    ]
                )

                Task { _ = await playbackItem.previewImageProvider?.image(for: seconds) }
            }
        }
    }

    @Published
    private(set) var item: BaseItemDto
    @Published
    private(set) var playbackRequestStatus: PlaybackRequestStatus = .playing
    @Published
    var rate: Float = Defaults[.VideoPlayer.Playback.playbackRate] {
        didSet {
            Defaults[.VideoPlayer.Playback.playbackRate] = rate
        }
    }

    @Published
    var queue: AnyMediaPlayerQueue? = nil

    // MARK: - ClearFin

    /// Shown to non-Kids profiles when the item being played has Clearfin
    /// segments available, letting them choose filtered vs original before
    /// playback begins. The Kids profile never sees this — it's always
    /// forced to the filtered version automatically.
    struct ClearFinFilterPrompt {
        let title: String
        let onChoice: (Bool) -> Void
    }

    @Published
    var clearFinFilterPrompt: ClearFinFilterPrompt? = nil

    /// Set while the ClearFin server is building a filtered copy, so the
    /// player can show a progress bar instead of appearing frozen.
    ///
    /// DECISION (2026-08): preparing a filtered movie blocks playback for
    /// up to two minutes. Previously that happened with no UI at all, which
    /// is indistinguishable from a hang. This drives an explicit waiting
    /// state; nil means nothing is building.
    @Published
    var clearFinBuildProgress: ClearFinService.BuildProgress? = nil

    /// Set by the "start now anyway" button while waiting for a slow
    /// connection to download ahead (see `ClearFinPrefetch`).
    var clearFinStartNowRequested = false

    /// Presents the filtered-vs-original choice and suspends until the user
    /// picks. Returns `true` for filtered, `false` for original.
    func requestClearFinFilterChoice(title: String) async -> Bool {
        await withCheckedContinuation { continuation in
            clearFinFilterPrompt = ClearFinFilterPrompt(title: title) { wantsFiltered in
                continuation.resume(returning: wantsFiltered)
            }
        }
    }

    @Published
    var supplements: [any MediaPlayerSupplement] = []

    // TODO: replace with graph dependency package
    private func setSupplements() {
        self.supplements = Defaults[.VideoPlayer.supplements].compactMap { kind -> (any MediaPlayerSupplement)? in
            switch kind {
            case .info:
                return MediaInfoSupplement(item: item)
            case .chapters:
                guard let chapters = item.fullChapterInfo, chapters.isNotEmpty else { return nil }
                return MediaChaptersSupplement(chapters: chapters)
            case .queue:
                // Home movies have their own grid; no episode-style drawer.
                return queue?.id == HomeMovieQueue.queueID ? nil : queue
            case .people:
                guard let people = item.people?.filter({ $0.type?.isSupported == true }), people.isNotEmpty else { return nil }
                return MediaPeopleSupplement(people: people)
            case .playbackInformation:
                guard let itemID = item.id else { return nil }
                return PlaybackInformationSupplement(itemID: itemID)
            }
        }
    }

    /// The current seconds media playback is set to.
    let secondsBox: PublishedBox<Duration> = .init(initialValue: .zero)

    var seconds: Duration {
        get { secondsBox.value }
        set { secondsBox.value = newValue }
    }

    var playbackBitrate: PlaybackBitrate {
        playbackItem?.requestedBitrate ?? Defaults[.VideoPlayer.Playback.appMaximumBitrate]
    }

    /// Holds a weak reference to the current media player proxy.
    weak var proxy: (any MediaPlayerProxy)? {
        didSet {
            if var proxy {
                proxy.manager = self
            }
        }
    }

    private var initialMediaPlayerItemProvider: MediaPlayerItemProvider?

    // MARK: init

//    static let empty: MediaPlayerManager = .init()

//    override private init() {
//        self.item = .init()
//        self.state = .stopped
//        super.init()
//    }

    init(
        provider: MediaPlayerItemProvider,
        queue: (any MediaPlayerQueue)? = nil
    ) {
        self.item = provider.item
        self.queue = queue.map { AnyMediaPlayerQueue($0) }
        self.state = .loadingItem
        self.initialMediaPlayerItemProvider = provider
        super.init()

        self.queue?.manager = self
    }

    init(
        playbackItem: MediaPlayerItem,
        queue: (any MediaPlayerQueue)? = nil
    ) {
        self.item = playbackItem.baseItem
        self.queue = queue.map { AnyMediaPlayerQueue($0) }
        self.state = .playback
        super.init()

        self.queue?.manager = self
        self.playbackItem = playbackItem
    }

    @Function(\Action.Cases.ended)
    private func _ended() async throws {
        // TODO: change to observe given seconds against runtime
        //       instead of sent action?

        // Ended should represent natural ending of playback, which
        // is verifiable by given seconds being near item runtime.
        // VLC proxy will send ended early.
        guard let runtime = item.runtime else {
            await self.stop()
            return
        }
        let isNearEnd = (runtime - seconds) <= .seconds(1)

        guard isNearEnd else {
            // If not near end, ignore.
            return
        }

        if let nextItem = queue?.nextItem,
           try queue?.id == HomeMovieQueue.queueID || authenticatedUser.data.configuration?.enableNextEpisodeAutoPlay == true
        {
            await self.playNewItem(provider: nextItem)
        } else {
            await self.stop()
        }
    }

    @Function(\Action.Cases.error)
    private func onError(_ error: Error) async throws {
        if let playbackItem {
            logger.error(
                "Error while playing item",
                metadata: [
                    "error": .stringConvertible(error.localizedDescription),
                    "itemID": .stringConvertible(playbackItem.baseItem.id ?? "Unknown"),
                    "itemTitle": .stringConvertible(playbackItem.baseItem.displayTitle),
                    "url": .stringConvertible(playbackItem.url.absoluteString),
                ]
            )
        } else {
            logger.error(
                "Error with no playback item",
                metadata: [
                    "error": .stringConvertible(error.localizedDescription),
                    "itemID": .stringConvertible(item.id ?? "Unknown"),
                    "itemTitle": .stringConvertible(item.displayTitle),
                ]
            )
        }

        proxy?.stop()
        Container.shared.mediaPlayerManagerPublisher().send(nil)
        Container.shared.mediaPlayerManager.reset()
    }

    @Function(\Action.Cases.playNewItem)
    private func _playNewItem(_ provider: MediaPlayerItemProvider) async throws {
        item = provider.item
        setSupplements()
        proxy?.stop()
        playbackItem = try await provider()
    }

    @Function(\Action.Cases.setBitrate)
    private func _setBitrate(_ requestedBitrate: PlaybackBitrate) async throws {
        guard let currentItem = playbackItem else { return }

        try await updateMediaPlayerItem(
            currentItem: currentItem,
            requestedBitrate: requestedBitrate
        )
    }

    @Function(\Action.Cases.setPlaybackRequestStatus)
    private func set(_ status: PlaybackRequestStatus) {
        if self.playbackRequestStatus != status {
            self.playbackRequestStatus = status

            switch status {
            case .paused:
                proxy?.pause()
            case .playing:
                proxy?.play()
            }
        }
    }

    @Function(\Action.Cases.setRate)
    private func set(_ rate: Float) {
        if self.rate != rate {
            self.rate = rate
        }
    }

    @Function(\Action.Cases.setTrack)
    private func _setTrack(_ type: MediaStreamType, _ oldIndex: Int?, _ newIndex: Int?) async throws {
        guard let playbackItem else {
            logger.warning("MediaPlayerManager.SetTrack call with an invalid playbackItem")
            return
        }

        switch type {
        case .audio:
            guard playbackItem.audioStreams.contains(where: { $0.index == oldIndex }) else {
                logger.warning("MediaPlayerManager.SetTrack call with an invalid audio track index")
                return
            }

            if playbackItem.isRebuildRequired(type: .audio, from: oldIndex, to: newIndex) {
                try await updateMediaPlayerItem(
                    currentItem: playbackItem,
                    audioStreamIndex: newIndex
                )
            } else {
                playbackItem.switchTrack(type: .audio, index: newIndex)
            }
        case .subtitle:
            guard newIndex == -1 || playbackItem.subtitleStreams.contains(where: { $0.index == newIndex }) else {
                logger.warning("MediaPlayerManager.SetTrack call with an invalid subtitle track index")
                return
            }

            if playbackItem.isRebuildRequired(type: .subtitle, from: oldIndex, to: newIndex) {
                try await updateMediaPlayerItem(
                    currentItem: playbackItem,
                    subtitleStreamIndex: newIndex
                )
            } else {
                playbackItem.switchTrack(type: .subtitle, index: newIndex)
            }
        default:
            logger.warning("MediaPlayerManager.SetTrack called with unsupported type: \(String(describing: type))")
        }
    }

    @Function(\Action.Cases.start)
    private func _start() async throws {
        guard let initialMediaPlayerItemProvider else {
            // CORRECTION (2026-10): a downloaded movie is played by a manager
            // created already holding its item (`init(playbackItem:)`), so it
            // never has a provider. This used to treat that as "nothing to
            // play" and stop the player the instant the screen appeared,
            // leaving the file loaded but paused at 0:00 behind a spinner.
            // Only stop when there really is nothing playing.
            if playbackItem == nil {
                await self.stop()
            }
            return
        }
        self.initialMediaPlayerItemProvider = nil
        playbackItem = try await initialMediaPlayerItemProvider()
    }

    // TODO: remove playback item?
    //       - check that observers would respond correctly to stopping
    @Function(\Action.Cases.stop)
    private func _stop() async throws {
        await self.cancel()

        proxy?.stop()
        Container.shared.mediaPlayerManagerPublisher().send(nil)
        Container.shared.mediaPlayerManager.reset()
    }

    @Function(\Action.Cases.togglePlayPause)
    private func _togglePlayPause() {
        switch playbackRequestStatus {
        case .playing:
            setPlaybackRequestStatus(status: .paused)
        case .paused:
            setPlaybackRequestStatus(status: .playing)
        }
    }

    /// Rebuilds the playback item with new stream indexes / bitrate.
    /// Stops the current proxy, requests new playback info from the server, and starts playback with the new configuration.
    ///
    /// Rebuilds the current item
    private func updateMediaPlayerItem(
        currentItem: MediaPlayerItem,
        audioStreamIndex: Int? = nil,
        subtitleStreamIndex: Int? = nil,
        requestedBitrate: PlaybackBitrate? = nil
    ) async throws {

        // Capture the current playback position before stopping
        let currentSeconds = self.seconds

        logger.info(
            "Rebuilding Media Player Item",
            metadata: [
                "audioIndex": "\(audioStreamIndex ?? -1)",
                "subtitleIndex": "\(subtitleStreamIndex ?? -1)",
                "currentSeconds": "\(currentSeconds)",
            ]
        )

        proxy?.stop()

        let newItem = try await MediaPlayerItem.build(
            for: currentItem.baseItem,
            mediaSource: currentItem.mediaSource,
            audioStreamIndex: audioStreamIndex ?? currentItem.selectedAudioStreamIndex,
            subtitleStreamIndex: subtitleStreamIndex ?? currentItem.selectedSubtitleStreamIndex,
            requestedBitrate: requestedBitrate ?? currentItem.requestedBitrate,
            modifyItem: { item in
                if item.userData == nil {
                    item.userData = UserItemDataDto(key: "")
                }
                item.userData?.playbackPositionTicks = currentSeconds.ticks
            }
        )

        logger.info(
            "Built new playback item",
            metadata: [
                "playSessionID": "\(newItem.playSessionID)",
                "isTranscoding": "\(newItem.mediaSource.transcodingURL != nil)",
                "url": "\(newItem.url.absoluteString)",
            ]
        )

        self.playbackItem = newItem
        self.seconds = currentSeconds
    }

    nonisolated static func getMaxBitrate(
        for requestedBitrate: PlaybackBitrate,
        testSize: PlaybackBitrateTestSize = Defaults[.VideoPlayer.appMaximumBitrateTest]
    ) async throws -> Int {

        guard requestedBitrate == .auto else { return requestedBitrate.rawValue }

        guard let userSession = Container.shared.currentUserSession() else {
            throw UserSessionError.missingCurrentSession
        }

        let testStartTime = Date()
        let _ = try await userSession.client.send(Paths.getBitrateTestBytes(size: testSize.rawValue))
        let testDuration = Date().timeIntervalSince(testStartTime)
        let testSizeBits = Double(testSize.rawValue * 8)
        let testBitrate = testSizeBits / testDuration

        return clamp(
            Int(testBitrate),
            min: PlaybackBitrate.kbps420.rawValue,
            max: Int(Int32.max)
        )
    }
}
