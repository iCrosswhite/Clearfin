//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Foundation

/// Runs downloads through a system-managed background `URLSession`, so a
/// transfer keeps going when the app is backgrounded or the phone locks.
///
/// DECISION (2026-10): downloads used to run on an ordinary session, which
/// iOS freezes the moment the app leaves the foreground — the download
/// simply stopped until the app was reopened. A background session is
/// handled by the system's own networking process instead; when a transfer
/// finishes the system wakes the app just long enough to hand it the result
/// (see `AppDelegate`), and the awaiting code carries straight on.
///
/// Limits that no code can remove: iOS cancels all background transfers if
/// the user force-quits the app (swiping it away in the app switcher), and
/// if the system itself terminates the app a finished transfer has nobody
/// waiting for it and is discarded.
///
/// The ClearFin "prepare" request goes through here too (as a download of
/// its small JSON reply), because it is a request that can sit open for
/// many minutes while the server builds the filtered copy.
final class BackgroundTransfers: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {

    static let shared = BackgroundTransfers()

    /// Set by the app delegate when the system wakes the app for events;
    /// must be called once all of them have been delivered.
    var backgroundCompletionHandler: (() -> Void)?

    private struct Pending {
        let continuation: CheckedContinuation<(URL, URLResponse), Error>
        let onProgress: (@Sendable (Int64, Int64) -> Void)?
        var finishedFile: URL?
        var failure: Error?
    }

    private final class TaskBox: @unchecked Sendable {
        var task: URLSessionDownloadTask?
    }

    private let lock = NSLock()
    private var pending: [Int: Pending] = [:]
    private var session: URLSession!

    private static let identifier = "com.crosswhite.clearfin.downloads"

    private static var holdingFolder: URL {
        URL.cachesDirectory.appendingPathComponent("ClearFinTransfers", isDirectory: true)
    }

    override private init() {
        super.init()

        #if os(iOS)
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        #else
        let configuration = URLSessionConfiguration.default
        #endif

        // The ClearFin server sends nothing while it builds a filtered copy,
        // so the idle timeout has to cover the whole build.
        configuration.timeoutIntervalForRequest = 1800
        configuration.timeoutIntervalForResource = 60 * 60 * 24

        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)

        // Anything still here belongs to a transfer nobody is waiting for
        // any more (a failed save, or the app was relaunched), and can be
        // several gigabytes. New finished files only arrive after this runs.
        try? FileManager.default.removeItem(at: Self.holdingFolder)
        try? FileManager.default.createDirectory(at: Self.holdingFolder, withIntermediateDirectories: true)
    }

    /// Downloads `request` to a file the caller now owns (move it somewhere
    /// permanent). Throws `URLError(.cancelled)` if the calling task is cancelled.
    func download(
        _ request: URLRequest,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> (URL, URLResponse) {

        let box = TaskBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.downloadTask(with: request)
                box.task = task

                lock.lock()
                pending[task.taskIdentifier] = Pending(continuation: continuation, onProgress: onProgress)
                lock.unlock()

                task.resume()
            }
        } onCancel: {
            box.task?.cancel()
        }
    }

    /// For small replies: downloads and reads the body.
    func data(for request: URLRequest) async throws -> Data {
        let (location, _) = try await download(request)
        defer { try? FileManager.default.removeItem(at: location) }
        return try Data(contentsOf: location)
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        lock.lock()
        let onProgress = pending[downloadTask.taskIdentifier]?.onProgress
        lock.unlock()

        onProgress?(totalBytesWritten, totalBytesExpectedToWrite)
    }

    // The system deletes `location` as soon as this returns, so the file is
    // moved out immediately; the continuation is resumed later, in
    // `didCompleteWithError`.
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        lock.lock()
        let isWaitedOn = pending[downloadTask.taskIdentifier] != nil
        lock.unlock()

        guard isWaitedOn else {
            // Finished for a caller that no longer exists (app was relaunched).
            try? FileManager.default.removeItem(at: location)
            return
        }

        var failure: Error?
        var finishedFile: URL?

        if let http = downloadTask.response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            failure = URLError(.badServerResponse)
        } else {
            let destination = Self.holdingFolder.appendingPathComponent(UUID().uuidString)
            do {
                try FileManager.default.moveItem(at: location, to: destination)
                finishedFile = destination
            } catch {
                failure = error
            }
        }

        lock.lock()
        pending[downloadTask.taskIdentifier]?.finishedFile = finishedFile
        pending[downloadTask.taskIdentifier]?.failure = failure
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let entry = pending.removeValue(forKey: task.taskIdentifier)
        lock.unlock()

        guard let entry else { return }

        if let error = error ?? entry.failure {
            if let finishedFile = entry.finishedFile {
                try? FileManager.default.removeItem(at: finishedFile)
            }
            entry.continuation.resume(throwing: error)
        } else if let finishedFile = entry.finishedFile, let response = task.response {
            entry.continuation.resume(returning: (finishedFile, response))
        } else {
            entry.continuation.resume(throwing: URLError(.unknown))
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            self.backgroundCompletionHandler?()
            self.backgroundCompletionHandler = nil
        }
    }
}
