//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Combine
import Defaults
import JellyfinAPI
import SwiftUI

/// Plays a list of home movies back to back. It advances on its own whatever
/// the "autoplay next episode" setting says, since that is what Play All means.
@MainActor
final class HomeMovieQueue: ViewModel, MediaPlayerQueue {

    static let queueID = "HomeMovieQueue"

    weak var manager: MediaPlayerManager? {
        didSet {
            cancellables = []
            guard let manager else { return }
            manager.$playbackItem
                .sink { [weak self] newItem in
                    self?.didReceive(newItem: newItem)
                }
                .store(in: &cancellables)
        }
    }

    let displayTitle: String = "Home Movies"
    let id: String = HomeMovieQueue.queueID

    @Published
    var nextItem: MediaPlayerItemProvider? = nil
    @Published
    var previousItem: MediaPlayerItemProvider? = nil

    @Published
    var hasNextItem: Bool = false
    @Published
    var hasPreviousItem: Bool = false

    lazy var hasNextItemPublisher: Published<Bool>.Publisher = $hasNextItem
    lazy var hasPreviousItemPublisher: Published<Bool>.Publisher = $hasPreviousItem
    lazy var nextItemPublisher: Published<MediaPlayerItemProvider?>.Publisher = $nextItem
    lazy var previousItemPublisher: Published<MediaPlayerItemProvider?>.Publisher = $previousItem

    private let items: [BaseItemDto]

    init(items: [BaseItemDto]) {
        self.items = items
        super.init()
    }

    static func provider(for item: BaseItemDto) -> MediaPlayerItemProvider {
        MediaPlayerItemProvider(item: item) { item, modifyItem in
            try await MediaPlayerItem.build(
                for: item,
                requestedBitrate: Defaults[.VideoPlayer.Playback.appMaximumBitrate],
                modifyItem: modifyItem
            )
        }
    }

    var videoPlayerBody: some PlatformView {
        NoOverlay()
    }

    private func didReceive(newItem: MediaPlayerItem?) {
        guard let index = items.firstIndex(where: { $0.id == newItem?.baseItem.id }) else {
            nextItem = nil
            previousItem = nil
            hasNextItem = false
            hasPreviousItem = false
            return
        }

        nextItem = provider(at: index + 1)
        previousItem = provider(at: index - 1)
        hasNextItem = nextItem != nil
        hasPreviousItem = previousItem != nil
    }

    private func provider(at index: Int) -> MediaPlayerItemProvider? {
        guard items.indices.contains(index) else { return nil }
        return Self.provider(for: items[index]).modifyingItem {
            $0.userData?.playbackPositionTicks = 0
        }
    }

    private struct NoOverlay: PlatformView {
        var iOSView: some View {
            EmptyView()
        }

        var tvOSView: some View {
            EmptyView()
        }
    }
}
