//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Combine
import Foundation
import JellyfinAPI

/// Where a downloaded movie's playback position is kept: a small file inside
/// the movie's own download folder, so it needs no network and is deleted
/// together with the download.
enum OfflineProgressStore {

    private struct Stored: Codable {
        let positionTicks: Int
        let updatedAt: Date
    }

    private static func file(for item: BaseItemDto) -> URL? {
        item.downloadFolder?
            .appendingPathComponent("Metadata", isDirectory: true)
            .appendingPathComponent("Progress.json")
    }

    static func positionTicks(for item: BaseItemDto) -> Int? {
        guard let file = file(for: item),
              let data = try? Data(contentsOf: file),
              let stored = try? JSONDecoder().decode(Stored.self, from: data)
        else { return nil }

        return stored.positionTicks
    }

    static func save(positionTicks: Int, for item: BaseItemDto) {
        guard let file = file(for: item) else { return }

        try? FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        guard let data = try? JSONEncoder().encode(Stored(positionTicks: positionTicks, updatedAt: Date())) else { return }
        try? data.write(to: file, options: .atomic)
    }

    static func clear(for item: BaseItemDto) {
        guard let file = file(for: item) else { return }
        try? FileManager.default.removeItem(at: file)
    }
}

/// Saves where you are in a downloaded movie, entirely on the device.
///
/// DECISION (2026-10): downloaded playback deliberately has no
/// `MediaProgressObserver` (it reports to the Jellyfin server, which may be
/// unreachable), which meant leaving a downloaded movie forgot your place.
/// This is the offline replacement: it writes the position every few
/// seconds while playing and again on pause, stop, backgrounding and
/// termination, so closing the app or force-quitting mid-movie loses at most
/// a few seconds.
///
/// Not reported back to the server afterwards: the server's own "continue
/// watching" position is unaffected by watching a downloaded copy.
class OfflineProgressObserver: MediaPlayerObserver {

    /// Within this long of the end, the movie counts as finished and
    /// starts from the beginning next time instead of resuming the credits.
    private static let finishedWindow: Duration = .seconds(90)

    weak var manager: MediaPlayerManager? {
        didSet {
            if let manager {
                setup(with: manager)
            }
        }
    }

    private let item: BaseItemDto
    private let timer = PokeIntervalTimer(defaultInterval: 5)
    private var cancellables = Set<AnyCancellable>()

    init(item: BaseItemDto) {
        self.item = item
    }

    private func setup(with manager: MediaPlayerManager) {
        cancellables = []

        timer.sink { [weak self] in
            self?.save()
            self?.timer.poke()
        }
        .store(in: &cancellables)

        timer.poke()

        manager.actions
            .sink { [weak self] action in
                switch action {
                case .stop:
                    self?.save()
                    self?.timer.stop()
                    self?.cancellables = []
                case .ended:
                    if let item = self?.item {
                        OfflineProgressStore.clear(for: item)
                    }
                default: ()
                }
            }
            .store(in: &cancellables)

        manager.$playbackRequestStatus
            .dropFirst()
            .sink { [weak self] _ in self?.save() }
            .store(in: &cancellables)

        Notifications[.applicationDidEnterBackground]
            .publisher
            .sink { [weak self] _ in self?.save() }
            .store(in: &cancellables)

        Notifications[.applicationWillTerminate]
            .publisher
            .sink { [weak self] _ in self?.save() }
            .store(in: &cancellables)
    }

    private func save() {
        guard let manager else { return }

        let position = manager.seconds
        let runtime = item.runtime ?? .zero

        if runtime > .zero, position >= runtime - Self.finishedWindow {
            OfflineProgressStore.clear(for: item)
        } else if position > .seconds(5) {
            OfflineProgressStore.save(positionTicks: position.ticks, for: item)
        } else {
            OfflineProgressStore.clear(for: item)
        }
    }
}
