//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Foundation
import Network

/// A small web server that lives inside the app and stands in front of one
/// remote MP4, keeping a copy of it on disk as it downloads.
///
/// DECISION (2026-10): AVPlayer will not buffer more than about 40 seconds
/// ahead of the playhead however large `preferredForwardBufferDuration` is
/// set (measured against the real server). On a connection slower than the
/// movie's bitrate that means a stall every minute or so, and no way to
/// build a cushion by waiting. So on slow connections the player is pointed
/// at this server instead: it downloads the whole file as fast as the
/// network allows, from wherever the viewer is, and hands AVPlayer whatever
/// bytes it asks for from disk. The app can then say honestly how long until
/// the movie can be watched start to finish without stopping, and start it
/// at that moment.
///
/// Only used when a speed test shows the connection is too slow for direct
/// playback. On a fast connection the player talks to the server directly,
/// as it always did.
final class PrefetchProxy: @unchecked Sendable {

    struct Probe {
        let size: Int64
    }

    enum ProxyError: Error {
        case unsupported
    }

    let remoteURL: URL
    let size: Int64

    /// The on-disk copy (for tests).
    var cachePath: URL {
        filePath
    }

    /// Where AVPlayer should load the movie from.
    private(set) var localURL: URL = .init(fileURLWithPath: "/")

    private let queue = DispatchQueue(label: "clearfin.prefetch", qos: .userInitiated)
    private let lock = NSLock()

    /// Downloaded byte ranges: sorted, non-overlapping, merged.
    private var have: [Range<Int64>] = []
    private var fd: Int32 = -1
    private let filePath: URL

    private var listener: NWListener?
    private var session: URLSession?
    private var delegate: Delegate?
    private var task: URLSessionDataTask?
    private var taskNext: Int64 = 0
    private var taskEnd: Int64 = 0
    /// Where the viewer is, so spare bandwidth goes to the bytes just ahead.
    private var playhead: Int64 = 0
    /// What AVPlayer is waiting for right now, by connection. It can hold
    /// two at once (the index at one end of the file, the picture at the other).
    private var demands: [Int: Int64] = [:]
    private var nextConnectionID = 0
    private var stopped = false
    private var failures = 0

    /// When set, only this many bytes ahead of the viewer are downloaded and
    /// kept (a rolling cushion), and what has been watched is let go of, so a
    /// long movie doesn't end up filling the device. nil downloads the whole
    /// file, which is what a slow connection needs.
    private var window: Int64?
    private var releasedUpTo: Int64 = 0
    /// Space is handed back in steps this big (smaller only in tests).
    static var releaseStep: Int64 = 64 << 20
    private var samples: [(time: TimeInterval, bytes: Int)] = []

    /// Each download request covers at most this much, so a seek can redirect
    /// the download without waiting for a long one to finish.
    private let chunk: Int64 = 48 << 20

    // MARK: - Probing

    /// Asks the server for the file's size, and whether it honors Range
    /// requests (without which none of this can work).
    static func probe(_ url: URL) async -> Probe? {
        var request = URLRequest(url: url)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 15

        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 206,
              let range = http.value(forHTTPHeaderField: "Content-Range"),
              let total = range.split(separator: "/").last.flatMap({ Int64($0) }),
              total > 0
        else { return nil }

        return Probe(size: total)
    }

    /// Bytes per second the connection delivers right now, from a short test
    /// download taken from the middle of the file (so it isn't a cached
    /// start-of-file read). Cut off after a few seconds; slow links report
    /// what they managed.
    static func measureThroughput(_ url: URL, size: Int64) async -> Double? {
        let want: Int64 = 6 << 20
        let start = max(0, min(size / 2, size - want))
        var request = URLRequest(url: url)
        request.setValue("bytes=\(start)-\(start + want - 1)", forHTTPHeaderField: "Range")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 15

        return await withCheckedContinuation { continuation in
            let meter = Meter(want: Int(want), continuation: continuation)
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            let session = URLSession(configuration: configuration, delegate: meter, delegateQueue: nil)
            meter.session = session
            session.dataTask(with: request).resume()
        }
    }

    /// Times a test download and stops it after a few seconds.
    private final class Meter: NSObject, URLSessionDataDelegate {

        let want: Int
        var session: URLSession?
        private var continuation: CheckedContinuation<Double?, Never>?
        private var first: Date?
        private var received = 0
        private let lock = NSLock()

        init(want: Int, continuation: CheckedContinuation<Double?, Never>) {
            self.want = want
            self.continuation = continuation
        }

        private func finish(_ result: Double?) {
            lock.lock()
            let c = continuation
            continuation = nil
            lock.unlock()
            guard let c else { return }
            session?.invalidateAndCancel()
            c.resume(returning: result)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            if (response as? HTTPURLResponse)?.statusCode == 206 {
                completionHandler(.allow)
            } else {
                completionHandler(.cancel)
                finish(nil)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            if first == nil {
                first = Date()
            }
            received += data.count
            let elapsed = Date().timeIntervalSince(first ?? Date())
            if received >= want || elapsed > 3.5 {
                finish(Double(received) / max(0.2, elapsed))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard let first else { return finish(nil) }
            finish(Double(received) / max(0.2, Date().timeIntervalSince(first)))
        }
    }

    // MARK: - Lifecycle

    init(remoteURL: URL, size: Int64) {
        self.remoteURL = remoteURL
        self.size = size

        let directory = PrefetchProxy.cacheDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.filePath = directory.appendingPathComponent(UUID().uuidString + ".mp4")
    }

    deinit {
        stop()
    }

    static var cacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ClearFinPrefetch", isDirectory: true)
    }

    /// Removes leftovers from a previous run that was killed mid-movie.
    static func clearStaleFiles() {
        try? FileManager.default.removeItem(at: cacheDirectory)
    }

    /// Opens the local server and begins downloading from `startOffset`.
    func start(startOffset: Int64, window ahead: Int64? = nil) async throws {
        if let ahead {
            window = ahead
        }
        fd = open(filePath.path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0, ftruncate(fd, off_t(size)) == 0 else { throw ProxyError.unsupported }

        let delegate = Delegate(owner: self)
        self.delegate = delegate
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.waitsForConnectivity = false
        configuration.urlCache = nil
        let operations = OperationQueue()
        operations.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: operations)

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            self?.serve(connection)
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var finished = false
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if !finished {
                        finished = true
                        continuation.resume()
                    }
                case let .failed(error):
                    if !finished {
                        finished = true
                        continuation.resume(throwing: error)
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }

        self.listener = listener
        guard let port = listener.port?.rawValue,
              let url = URL(string: "http://127.0.0.1:\(port)/movie.mp4")
        else { throw ProxyError.unsupported }
        localURL = url

        setPlayhead(startOffset)
    }

    func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        let task = self.task
        self.task = nil
        lock.unlock()

        task?.cancel()
        session?.invalidateAndCancel()
        listener?.cancel()
        if fd >= 0 {
            close(fd)
            fd = -1
        }
        try? FileManager.default.removeItem(at: filePath)
    }

    // MARK: - Progress

    /// Bytes per second the download is achieving, or nil before it has
    /// shown anything. Averaged over the last few seconds so one slow
    /// moment doesn't swing the estimate.
    var throughput: Double? {
        lock.lock()
        defer { lock.unlock() }

        let now = Date.timeIntervalSinceReferenceDate
        samples.removeAll { now - $0.time > 6 }
        guard let first = samples.first else { return nil }

        let total = samples.reduce(0) { $0 + $1.bytes }
        let span = max(1, now - first.time)
        return Double(total) / span
    }

    /// Bytes from `offset` to the end of the file that are not downloaded yet.
    func bytesMissing(from offset: Int64) -> Int64 {
        lock.lock()
        defer { lock.unlock() }

        var missing = max(0, size - offset)
        for range in have where range.upperBound > offset {
            missing -= range.upperBound - max(range.lowerBound, offset)
        }
        return max(0, missing)
    }

    /// How far, as a fraction of the file, the download reaches without a gap
    /// starting from `offset`.
    func contiguousFraction(from offset: Int64) -> Double {
        lock.lock()
        defer { lock.unlock() }

        var end = offset
        for range in have where range.lowerBound <= end && range.upperBound > end {
            end = range.upperBound
        }
        return size > 0 ? Double(end) / Double(size) : 0
    }

    var isComplete: Bool {
        lock.lock()
        defer { lock.unlock() }
        return have.count == 1 && have[0] == 0 ..< size
    }

    var failed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return failures >= 5
    }

    // MARK: - Rolling cushion

    /// Keeps only `ahead` bytes ahead of the viewer (and a little behind them).
    func enableWindow(ahead: Int64) {
        lock.lock()
        window = ahead
        lock.unlock()
    }

    var isWindowed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return window != nil
    }

    /// How many seconds of the movie are already downloaded ahead of `offset`,
    /// given the movie's average rate in bytes per second.
    func secondsAhead(of offset: Int64, bytesPerSecond: Double) -> Double {
        lock.lock()
        defer { lock.unlock() }

        var end = offset
        for range in have where range.lowerBound <= end && range.upperBound > end {
            end = range.upperBound
        }
        return bytesPerSecond > 0 ? Double(end - offset) / bytesPerSecond : 0
    }

    /// Hands back the disk behind the viewer. Gives the space back to the
    /// file system (a hole is punched in the file) and forgets those bytes, so
    /// rewinding fetches them again.
    private func releaseBehind() {
        guard let window, fd >= 0 else { return }

        let keepBehind = max(Self.releaseStep, window / 6)
        let target = ((playhead - keepBehind) / Self.releaseStep) * Self.releaseStep
        guard target - releasedUpTo >= Self.releaseStep else { return }

        var punch = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: off_t(releasedUpTo), fp_length: off_t(target - releasedUpTo))
        _ = fcntl(fd, F_PUNCHHOLE, &punch)
        remove(releasedUpTo ..< target)
        releasedUpTo = target
    }

    private func remove(_ gone: Range<Int64>) {
        var result: [Range<Int64>] = []
        for range in have {
            if range.upperBound <= gone.lowerBound || range.lowerBound >= gone.upperBound {
                result.append(range)
                continue
            }
            if range.lowerBound < gone.lowerBound {
                result.append(range.lowerBound ..< gone.lowerBound)
            }
            if range.upperBound > gone.upperBound {
                result.append(gone.upperBound ..< range.upperBound)
            }
        }
        have = result
    }

    // MARK: - Download

    /// Tells the downloader where the viewer is so spare bandwidth goes to
    /// the bytes just ahead of them.
    func setPlayhead(_ offset: Int64) {
        lock.lock()
        playhead = max(0, min(offset, size - 1))
        releaseBehind()
        let idle = task == nil
        lock.unlock()

        if idle {
            pump()
        }
    }

    /// AVPlayer is waiting at `offset` on connection `id`: make sure that is
    /// what the download is working on.
    private func setDemand(_ id: Int, _ offset: Int64) {
        lock.lock()
        demands[id] = offset

        let running = task
        let willReach = pendingDemands().contains { $0 >= taskNext && $0 < taskEnd }
        lock.unlock()

        if let running {
            if !willReach {
                running.cancel()
            } // its completion starts the right request
        } else {
            pump()
        }
    }

    private func clearDemand(_ id: Int) {
        lock.lock()
        demands[id] = nil
        lock.unlock()
    }

    /// Waiting offsets that are not downloaded yet, oldest connection first.
    private func pendingDemands() -> [Int64] {
        demands.sorted { $0.key < $1.key }.map(\.value).filter { !isCovered($0) }
    }

    private func isCovered(_ offset: Int64) -> Bool {
        have.contains { $0.contains(offset) }
    }

    /// The first stretch not downloaded at or after `offset`, wrapping to the
    /// start of the file. nil when everything is here.
    private func nextGap(from offset: Int64, wrapping: Bool = true) -> Range<Int64>? {
        func gap(startingAt begin: Int64) -> Range<Int64>? {
            var cursor = begin
            for range in have {
                if range.upperBound <= cursor {
                    continue
                }
                if range.lowerBound > cursor {
                    return cursor ..< range.lowerBound
                }
                cursor = range.upperBound
            }
            return cursor < size ? cursor ..< size : nil
        }
        return gap(startingAt: offset) ?? (wrapping ? gap(startingAt: 0) : nil)
    }

    private func pump() {
        lock.lock()
        defer { lock.unlock() }

        guard !stopped, task == nil, let session, failures < 5 else { return }
        let demanded = pendingDemands().first
        let target = demanded ?? playhead
        guard var gap = nextGap(from: target, wrapping: window == nil) else { return }

        // A rolling cushion fetches nothing beyond its window unless the
        // player is waiting for it.
        if let window {
            var limit = min(size, playhead + window)
            if let demanded {
                // Something is waiting: fetch what it needs, but not a whole
                // chunk's worth past the cushion.
                limit = min(size, max(limit, demanded + (4 << 20)))
            }
            guard gap.lowerBound < limit else { return }
            gap = gap.lowerBound ..< min(gap.upperBound, limit)
        }

        let end = min(gap.upperBound, gap.lowerBound + chunk)
        var request = URLRequest(url: remoteURL)
        request.setValue("bytes=\(gap.lowerBound)-\(end - 1)", forHTTPHeaderField: "Range")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let newTask = session.dataTask(with: request)
        taskNext = gap.lowerBound
        taskEnd = end
        task = newTask
        newTask.resume()
    }

    fileprivate func received(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }

        guard !stopped, fd >= 0, !data.isEmpty else { return }

        let written = data.withUnsafeBytes { pointer -> Int in
            pwrite(fd, pointer.baseAddress, data.count, off_t(taskNext))
        }
        guard written == data.count else { return }

        add(taskNext ..< taskNext + Int64(data.count))
        taskNext += Int64(data.count)
        samples.append((Date.timeIntervalSinceReferenceDate, data.count))
        failures = 0
    }

    fileprivate func finished(error: Error?) {
        lock.lock()
        task = nil
        let isCancel = (error as? URLError)?.code == .cancelled
        if error != nil, !isCancel {
            failures += 1
        }
        let retryDelay: Double = (error != nil && !isCancel) ? 1.5 : 0
        lock.unlock()

        if retryDelay > 0 {
            queue.asyncAfter(deadline: .now() + retryDelay) { [weak self] in self?.pump() }
        } else {
            pump()
        }
    }

    private func add(_ new: Range<Int64>) {
        var merged = new
        var result: [Range<Int64>] = []
        var placed = false

        for range in have {
            if range.upperBound < merged.lowerBound {
                result.append(range)
            } else if range.lowerBound > merged.upperBound {
                if !placed {
                    result.append(merged)
                    placed = true
                }
                result.append(range)
            } else {
                merged = min(range.lowerBound, merged.lowerBound) ..< max(range.upperBound, merged.upperBound)
            }
        }
        if !placed {
            result.append(merged)
        }
        have = result
    }

    private final class Delegate: NSObject, URLSessionDataDelegate {

        weak var owner: PrefetchProxy?

        init(owner: PrefetchProxy) {
            self.owner = owner
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            // Anything but a partial-content answer means the server ignored
            // the range; writing it at the wrong place would corrupt the copy.
            if (response as? HTTPURLResponse)?.statusCode == 206 {
                completionHandler(.allow)
            } else {
                completionHandler(.cancel)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            owner?.received(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            owner?.finished(error: error)
        }
    }

    // MARK: - Serving AVPlayer

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        Task.detached { [weak self] in
            await self?.serveLoop(connection)
        }
    }

    private func serveLoop(_ connection: NWConnection) async {
        lock.lock()
        let id = nextConnectionID
        nextConnectionID += 1
        lock.unlock()

        defer {
            clearDemand(id)
            connection.cancel()
        }

        var buffer = Data()
        while !isStopped {
            guard let request = await readRequest(connection, buffer: &buffer) else { return }
            guard await respond(to: request, on: connection, id: id) else { return }
            clearDemand(id)
        }
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private struct Request {
        let method: String
        let range: String?
    }

    private func readRequest(_ connection: NWConnection, buffer: inout Data) async -> Request? {
        let terminator = Data("\r\n\r\n".utf8)
        while buffer.range(of: terminator) == nil {
            guard let more = await receive(connection) else { return nil }
            buffer.append(more)
            if buffer.count > 64 << 10 {
                return nil
            }
        }

        guard let end = buffer.range(of: terminator) else { return nil }
        let head = String(decoding: buffer[buffer.startIndex ..< end.lowerBound], as: UTF8.self)
        buffer.removeSubrange(buffer.startIndex ..< end.upperBound)

        var lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        lines.removeFirst()

        let method = requestLine.split(separator: " ").first.map(String.init) ?? "GET"
        var range: String?
        for line in lines {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, parts[0].lowercased() == "range" {
                range = parts[1]
            }
        }
        return Request(method: method, range: range)
    }

    /// Answers one request. Returns false when the connection should close.
    private func respond(to request: Request, on connection: NWConnection, id: Int) async -> Bool {
        var first: Int64 = 0
        var last: Int64 = size - 1
        var partial = false

        if let spec = request.range, spec.lowercased().hasPrefix("bytes=") {
            let value = spec.dropFirst(6).split(separator: ",").first ?? ""
            let parts = value.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            if parts.count == 2 {
                if parts[0].isEmpty, let suffix = Int64(parts[1]) {
                    first = max(0, size - suffix)
                } else if let a = Int64(parts[0]) {
                    first = a
                    if let b = Int64(parts[1]) {
                        last = min(b, size - 1)
                    }
                }
                partial = true
            }
        }

        guard first >= 0, first < size, last >= first else {
            let head = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            _ = await send(connection, Data(head.utf8))
            return false
        }

        let length = last - first + 1
        var head = partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        head += "Content-Type: video/mp4\r\nAccept-Ranges: bytes\r\nContent-Length: \(length)\r\n"
        if partial {
            head += "Content-Range: bytes \(first)-\(last)/\(size)\r\n"
        }
        head += "Connection: keep-alive\r\n\r\n"
        guard await send(connection, Data(head.utf8)) else { return false }
        if request.method.uppercased() == "HEAD" {
            return true
        }

        // A request this long is the player streaming; a short one is it
        // fetching something specific (such as the index at the end of the
        // file), which is always served at once.
        let isLongStream = length > Self.shortRequestLimit
        var idleSince: Date?

        var position = first
        while position <= last {
            if isStopped {
                return false
            }

            if let data = readAvailable(at: position, upTo: min(last - position + 1, 1 << 20)) {
                guard await send(connection, data) else { return false }
                position += Int64(data.count)
                idleSince = nil
            } else if isLongStream, isBeyondWindow(position) {
                // The player has one long request open for the whole file and
                // has read as far as the cushion goes. Wait for the viewer to
                // catch up instead of fetching the rest of the movie (what the
                // cushion exists to avoid). If nothing moves for a couple of
                // minutes, let go; the player asks again when it needs more.
                clearDemand(id)
                let since = idleSince ?? Date()
                idleSince = since
                if Date().timeIntervalSince(since) > 120 {
                    return false
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            } else {
                // Not downloaded yet: make sure it's what the download is
                // working on, and wait for it to arrive.
                setDemand(id, position)
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
        }
        return true
    }

    static var shortRequestLimit: Int64 = 64 << 20

    /// Whether `offset` is further ahead of the viewer than the cushion keeps.
    private func isBeyondWindow(_ offset: Int64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let window else { return false }
        return offset >= playhead + window
    }

    private func readAvailable(at offset: Int64, upTo maximum: Int64) -> Data? {
        lock.lock()
        defer { lock.unlock() }

        guard fd >= 0, let range = have.first(where: { $0.contains(offset) }) else { return nil }

        let count = Int(min(maximum, range.upperBound - offset))
        var data = Data(count: count)
        let read = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(offset)) }
        guard read == count else { return nil }
        return data
    }

    private func receive(_ connection: NWConnection) async -> Data? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16 << 10) { data, _, isComplete, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else {
                    _ = (isComplete, error)
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func send(_ connection: NWConnection, _ data: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }
}
