//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import FactoryKit
import Files
import Foundation
import JellyfinAPI
import Logging

extension Container {
    var downloadManager: Factory<DownloadManager> {
        self { DownloadManager() }.shared
    }
}

class DownloadManager: ObservableObject {

    private let logger = Logger.swiftfin()

    @Published
    private(set) var downloads: [DownloadTask] = []

    func clearTmp() {
        do {
            try Folder(path: URL.temporaryDirectory.path).files.delete()

            logger.trace("Cleared tmp directory")
        } catch {
            logger.error("Unable to clear tmp directory: \(error.localizedDescription)")
        }
    }

    func download(task: DownloadTask, filterChoice: DownloadTask.FilterChoice = .original) {
        // A failed or cancelled attempt doesn't block a retry.
        downloads.removeAll { existing in
            guard existing.item == task.item else { return false }
            switch existing.state {
            case .error, .cancelled, .ready: return true
            default: return false
            }
        }

        guard !downloads.contains(where: { $0.item == task.item }) else { return }

        downloads.append(task)

        task.download(filterChoice: filterChoice)
    }

    func task(for item: BaseItemDto) -> DownloadTask? {
        if let currentlyDownloading = downloads.first(where: { $0.item == item }) {
            return currentlyDownloading
        } else {
            var isDir: ObjCBool = true
            guard let downloadFolder = item.downloadFolder else { return nil }
            guard FileManager.default.fileExists(atPath: downloadFolder.path, isDirectory: &isDir) else { return nil }

            return parseDownloadItem(with: item.id!)
        }
    }

    func cancel(task: DownloadTask) {
        guard downloads.contains(where: { $0.item == task.item }) else { return }

        task.cancel()

        remove(task: task)
    }

    /// Removes a download from this device entirely: stops it if it's still
    /// running, then deletes the movie, its images and its saved progress.
    func delete(task: DownloadTask) {
        if case .downloading = task.state {
            task.cancel()
        }

        task.deleteRootFolder()
        remove(task: task)
    }

    func remove(task: DownloadTask) {
        downloads.removeAll(where: { $0.item == task.item })
    }

    func downloadedItems() -> [DownloadTask] {
        do {
            let downloadContents = try FileManager.default.contentsOfDirectory(atPath: URL.clearfinDownloads.path)
            return downloadContents.compactMap(parseDownloadItem(with:))
        } catch {
            logger.error("Error retrieving all downloads: \(error.localizedDescription)")

            return []
        }
    }

    private func parseDownloadItem(with id: String) -> DownloadTask? {

        let itemMetadataFile = URL.clearfinDownloads
            .appendingPathComponent(id)
            .appendingPathComponent("Metadata")
            .appendingPathComponent("Item.json")

        guard let itemMetadataData = FileManager.default.contents(atPath: itemMetadataFile.path) else { return nil }

        let jsonDecoder = JSONDecoder()

        guard let offlineItem = try? jsonDecoder.decode(BaseItemDto.self, from: itemMetadataData) else { return nil }

        let task = DownloadTask(item: offlineItem)
        task.state = .complete
        return task
    }
}
