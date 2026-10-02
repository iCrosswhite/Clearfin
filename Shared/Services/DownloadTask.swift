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
import Get
import JellyfinAPI
import Logging

// TODO: Only move items if entire download successful
// TODO: Better state for which stage of downloading

class DownloadTask: NSObject, ObservableObject {

    /// Which version of the media a download should store.
    ///
    /// DECISION (2026-08): downloads bake the filter choice in at download
    /// time rather than deciding at playback time like streaming does.
    /// The ClearFin server is only reachable on the home network, so a
    /// device on a road trip cannot ask it anything — whatever is on disk
    /// is what gets played.
    enum FilterChoice: String, Codable {

        /// Store the ClearFin server's pre-filtered copy.
        case filtered

        /// Store Jellyfin's original, unmodified file.
        case original
    }

    enum DownloadError: LocalizedError {

        case notEnoughStorage

        /// The ClearFin server couldn't produce a filtered copy. Carries a
        /// plain-English reason for display; see `ClearFinService.PrepareError`.
        case filteredCopyUnavailable(ClearFinService.PrepareError)

        var errorDescription: String? {
            switch self {
            case .notEnoughStorage:
                "Not enough storage"
            case let .filteredCopyUnavailable(error):
                error.errorDescription
            }
        }
    }

    enum State {

        case cancelled
        case complete
        case downloading(Double)
        case error(Error)
        case ready
    }

    private let logger = Logger.swiftfin()
    @Injected(\.currentUserSession)
    private var userSession: UserSession?

    @Published
    var state: State = .ready

    /// Live transfer numbers for the media file itself, for the Downloads
    /// tab. `state` only carries a fraction; these give the byte counts and
    /// speed. Only updated while the media is transferring, not for the
    /// small poster/backdrop images fetched afterwards.
    @Published
    private(set) var bytesDownloaded: Int64 = 0
    @Published
    private(set) var totalBytes: Int64 = 0
    @Published
    private(set) var bytesPerSecond: Double = 0

    /// True while the ClearFin server is still building the filtered copy,
    /// before any bytes start moving.
    @Published
    private(set) var isPreparing = false

    /// Server-reported progress of the filtered build, while preparing.
    @Published
    private(set) var prepareProgress: ClearFinService.BuildProgress?

    private var downloadTask: Task<Void, Never>?

    private var isTransferringMedia = false
    private var lastPublishDate = Date.distantPast
    private var speedSampleDate = Date()
    private var speedSampleBytes: Int64 = 0

    /// What actually ended up on disk. May differ from the requested
    /// choice: asking for `.filtered` on an item with nothing flagged
    /// legitimately stores the original, since there is nothing to filter.
    private var resolvedFilterChoice: FilterChoice = .original

    let item: BaseItemDto

    var imagesFolder: URL? {
        item.downloadFolder?.appendingPathComponent("Images")
    }

    var metadataFolder: URL? {
        item.downloadFolder?.appendingPathComponent("Metadata")
    }

    init(item: BaseItemDto) {
        self.item = item
    }

    func createFolder() throws {
        guard let downloadFolder = item.downloadFolder else { return }
        try FileManager.default.createDirectory(at: downloadFolder, withIntermediateDirectories: true)
    }

    func download(filterChoice: FilterChoice = .original) {

        // Show as started right away; otherwise the UI sits on `.ready`
        // (and offers the Download button again) for the whole time the
        // server spends preparing a filtered copy.
        state = .downloading(0)
        bytesDownloaded = 0
        totalBytes = 0
        bytesPerSecond = 0
        isPreparing = filterChoice == .filtered

        let task = Task {

            deleteRootFolder()

            // TODO: Look at TaskGroup for parallel calls
            do {
                try await downloadMedia(filterChoice: filterChoice)
            } catch {
                await MainActor.run {
                    self.fail(with: error)
                }
                return
            }
            await downloadBackdropImage()
            await downloadPrimaryImage()

            saveMetadata()
            saveFilterChoice(resolvedFilterChoice)

            await MainActor.run {
                self.state = .complete
            }
        }

        self.downloadTask = task
    }

    // DECISION (2026-10): a failed download used to reset the *entire*
    // shared DownloadManager so Retry would be allowed again. With several
    // downloads running at once that wiped every other one from the list.
    // Now only this task is affected (`DownloadManager.download` lets a
    // failed task be restarted), and a user-initiated cancel isn't shown as
    // an error at all.
    private func fail(with error: Error) {
        if case .cancelled = state {
            return
        }
        state = .error(error)
        isPreparing = false
    }

    func cancel() {
        self.downloadTask?.cancel()
        self.state = .cancelled

        logger.trace("Cancelled download for: \(item.displayTitle)")
    }

    func deleteRootFolder() {
        guard let downloadFolder = item.downloadFolder else { return }
        try? FileManager.default.removeItem(at: downloadFolder)
    }

    func encodeMetadata() -> Data {
        try! JSONEncoder().encode(item)
    }

    private func downloadMedia(filterChoice: FilterChoice) async throws {

        isTransferringMedia = true
        speedSampleDate = Date()
        speedSampleBytes = 0
        defer {
            isTransferringMedia = false
            DispatchQueue.main.async { self.isPreparing = false }
        }

        guard let userSession else { throw UserSessionError.missingCurrentSession }
        guard let downloadFolder = item.downloadFolder, let itemID = item.id else { return }

        if filterChoice == .filtered {
            // Ask the ClearFin server to build the clean copy first. This
            // deliberately throws rather than falling back to the original:
            // a download the user believes is filtered but silently isn't
            // is the single worst outcome for this feature.
            let prepareResult: ClearFinService.PrepareResult

            // The prepare call blocks until the build is done, so poll the
            // server's progress alongside it for the Downloads screen.
            // Seeded at 0% so there is a bar straight away: the server only
            // reports once ffmpeg is underway and never for a cached copy.
            await MainActor.run {
                self.prepareProgress = .init(percent: 0, label: L10n.clearFinPreparing)
            }

            let progressPoller = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard !Task.isCancelled else { return }

                    guard let progress = await ClearFinService.buildProgress(itemID: itemID) else { continue }
                    await MainActor.run { self?.prepareProgress = progress }
                }
            }
            defer {
                progressPoller.cancel()
                DispatchQueue.main.async { self.prepareProgress = nil }
            }

            do {
                prepareResult = try await ClearFinService.prepareFilteredCopy(
                    itemID: itemID,
                    fetch: { try await BackgroundTransfers.shared.data(for: $0) }
                )
            } catch let error as ClearFinService.PrepareError {
                logger.error("ClearFin: filtered download failed for \(self.item.displayTitle): \(error.reason)")
                throw DownloadError.filteredCopyUnavailable(error)
            }

            if case let .filtered(filteredURL) = prepareResult {
                try await downloadFilteredMedia(from: filteredURL, to: downloadFolder)
                resolvedFilterChoice = .filtered
                return
            }

            // `.noSegmentsToFilter` — nothing is flagged on this item, so
            // the original file is already the clean version. Fall through
            // and download it normally.
            logger.debug("ClearFin: no segments for \(self.item.displayTitle), downloading original")
        }

        resolvedFilterChoice = .original

        // The token travels as `api_key` in the URL because a background
        // session's request is built here rather than by the Jellyfin client.
        guard let downloadURL = userSession.client.url(
            with: Paths.getDownload(itemID: itemID),
            queryAPIKey: true
        ) else { throw URLError(.badURL) }

        let (temporaryURL, response) = try await BackgroundTransfers.shared.download(
            URLRequest(url: downloadURL),
            onProgress: { [weak self] written, total in
                self?.handleMediaProgress(written: written, total: total)
            }
        )

        let subtype = response.mimeSubtype
        let mediaExtension = subtype == nil ? "" : ".\(subtype!)"

        do {
            try FileManager.default.createDirectory(at: downloadFolder, withIntermediateDirectories: true)

            try FileManager.default.moveItem(
                at: temporaryURL,
                to: downloadFolder.appendingPathComponent("Media\(mediaExtension)")
            )
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            logger.error("Error downloading media for: \(item.displayTitle) with error: \(error.localizedDescription)")
            throw error
        }
    }

    /// Downloads the ClearFin server's pre-filtered copy.
    ///
    /// Uses its own `URLSession` rather than the Jellyfin client: the
    /// filtered file lives on the ClearFin server, a different service on
    /// a different port, and shouldn't be sent Jellyfin auth headers. The
    /// session is created with `self` as delegate so the existing progress
    /// reporting still works, then invalidated to break the retain cycle
    /// `URLSession` holds on its delegate.
    private func downloadFilteredMedia(from url: URL, to downloadFolder: URL) async throws {

        let (temporaryURL, _) = try await BackgroundTransfers.shared.download(
            URLRequest(url: url),
            onProgress: { [weak self] written, total in
                self?.handleMediaProgress(written: written, total: total)
            }
        )

        do {
            try FileManager.default.createDirectory(at: downloadFolder, withIntermediateDirectories: true)

            // The server always produces MP4 (see build_filtered_file in
            // the ClearFin web app), so the extension is known here rather
            // than sniffed from the response.
            try FileManager.default.moveItem(
                at: temporaryURL,
                to: downloadFolder.appendingPathComponent("Media.mp4")
            )
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            logger.error("Error saving filtered media for: \(item.displayTitle) with error: \(error.localizedDescription)")
            throw error
        }
    }

    private func handleMediaProgress(written: Int64, total: Int64) {
        guard isTransferringMedia, total > 0 else { return }

        let now = Date()

        // Delegate callbacks can arrive hundreds of times a second; the UI
        // doesn't need more than a few updates a second.
        let isFinished = written >= total
        guard isFinished || now.timeIntervalSince(lastPublishDate) >= 0.15 else { return }
        lastPublishDate = now

        // Speed over a half-second window, smoothed so the number doesn't jitter.
        var speed = bytesPerSecond
        let window = now.timeIntervalSince(speedSampleDate)
        if window >= 0.5 {
            let instant = Double(written - speedSampleBytes) / window
            speed = speed == 0 ? instant : speed * 0.6 + instant * 0.4
            speedSampleDate = now
            speedSampleBytes = written
        }

        let progress = Double(written) / Double(total)

        DispatchQueue.main.async {
            self.isPreparing = false
            self.bytesDownloaded = written
            self.totalBytes = total
            self.bytesPerSecond = speed
            self.state = .downloading(progress)
        }
    }

    private func downloadBackdropImage() async {

        guard let userSession else { return }
        guard let type = item.type else { return }

        let imageURL: URL

        // TODO: move to BaseItemDto
        switch type {
        case .movie, .series:
            guard let url = item.imageSource(.backdrop, environment: ImageSourceOptions(maxWidth: 600)).url else { return }
            imageURL = url
        case .episode:
            guard let url = item.imageSource(.primary, environment: ImageSourceOptions(maxWidth: 600)).url else { return }
            imageURL = url
        default:
            return
        }

        guard let response = try? await userSession.client.download(
            for: .init(url: imageURL).withResponse(URL.self),
            delegate: self
        ) else { return }

        let filename = getImageFilename(from: response, secondary: "Backdrop")
        saveImage(from: response, filename: filename)
    }

    private func downloadPrimaryImage() async {

        guard let userSession else { return }
        guard let type = item.type else { return }

        let imageURL: URL

        switch type {
        case .movie, .series:
            guard let url = item.imageSource(.primary, environment: ImageSourceOptions(maxWidth: 300)).url else { return }
            imageURL = url
        default:
            return
        }

        guard let response = try? await userSession.client.download(
            for: .init(url: imageURL).withResponse(URL.self),
            delegate: self
        ) else { return }

        let filename = getImageFilename(from: response, secondary: "Primary")
        saveImage(from: response, filename: filename)
    }

    private func saveImage(from response: Response<URL>?, filename: String) {

        guard let response, let imagesFolder else { return }

        do {
            try FileManager.default.createDirectory(at: imagesFolder, withIntermediateDirectories: true)

            try FileManager.default.moveItem(
                at: response.value,
                to: imagesFolder.appendingPathComponent(filename)
            )
        } catch {
            logger.error("Error saving image: \(error.localizedDescription)")
        }
    }

    private func getImageFilename(from response: Response<URL>, secondary: String) -> String {

        if let suggestedFilename = response.response.suggestedFilename {
            return suggestedFilename
        } else {
            let imageExtension = response.response.mimeSubtype ?? "png"
            return "\(secondary).\(imageExtension)"
        }
    }

    private func saveMetadata() {
        guard let metadataFolder else { return }

        let jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = .prettyPrinted

        let itemJsonData = try! jsonEncoder.encode(item)
        let itemJson = String(data: itemJsonData, encoding: .utf8)
        let itemFileURL = metadataFolder.appendingPathComponent("Item.json")

        do {
            try FileManager.default.createDirectory(at: metadataFolder, withIntermediateDirectories: true)

            try itemJson?.write(to: itemFileURL, atomically: true, encoding: .utf8)
        } catch {
            logger.error("Error saving item metadata: \(error.localizedDescription)")
        }
    }

    // MARK: - ClearFin filter marker

    private var filterChoiceFile: URL? {
        metadataFolder?.appendingPathComponent("ClearFin.json")
    }

    private struct StoredFilterChoice: Codable {
        let filterChoice: FilterChoice
    }

    /// Records whether the stored media is the filtered copy or the
    /// original, so playback doesn't have to guess (and can't ask the
    /// server, which is unreachable when offline — the whole point).
    private func saveFilterChoice(_ choice: FilterChoice) {
        guard let metadataFolder, let filterChoiceFile else { return }

        do {
            try FileManager.default.createDirectory(at: metadataFolder, withIntermediateDirectories: true)

            let data = try JSONEncoder().encode(StoredFilterChoice(filterChoice: choice))
            try data.write(to: filterChoiceFile, options: .atomic)
        } catch {
            logger.error("Error saving ClearFin filter choice: \(error.localizedDescription)")
        }
    }

    /// What's actually stored on disk for a completed download.
    ///
    /// Defaults to `.original` when the marker is missing — downloads made
    /// before this feature existed are unfiltered, and treating an unknown
    /// file as "already clean" would be the unsafe direction to guess.
    var storedFilterChoice: FilterChoice {
        guard let filterChoiceFile,
              let data = FileManager.default.contents(atPath: filterChoiceFile.path),
              let stored = try? JSONDecoder().decode(StoredFilterChoice.self, from: data)
        else { return .original }

        return stored.filterChoice
    }

    func getImageURL(name: String) -> URL? {
        do {
            guard let imagesFolder else { return nil }
            let images = try FileManager.default.contentsOfDirectory(atPath: imagesFolder.path)

            guard let imageFilename = images.first(where: { $0.starts(with: name) }) else { return nil }

            return imagesFolder.appendingPathComponent(imageFilename)
        } catch {
            return nil
        }
    }

    func getMediaURL() -> URL? {
        do {
            guard let downloadFolder = item.downloadFolder else { return nil }
            let contents = try FileManager.default.contentsOfDirectory(atPath: downloadFolder.path)

            guard let mediaFilename = contents.first(where: { $0.starts(with: "Media") }) else { return nil }

            return downloadFolder.appendingPathComponent(mediaFilename)
        } catch {
            return nil
        }
    }
}

// MARK: URLSessionDownloadDelegate

extension DownloadTask: URLSessionDownloadDelegate {

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        handleMediaProgress(written: totalBytesWritten, total: totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        guard let error else { return }

        DispatchQueue.main.async {
            self.fail(with: error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }

        DispatchQueue.main.async {
            self.fail(with: error)
        }
    }
}

extension DownloadTask: Identifiable {

    var id: String {
        item.id!
    }
}
