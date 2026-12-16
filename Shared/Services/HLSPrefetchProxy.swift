//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Foundation
import Network

/// The rolling cushion for movies the server hands over in pieces (HLS).
///
/// `PrefetchProxy` keeps a cushion for a movie that is one file. An unfiltered
/// MKV isn't: Jellyfin repackages it into a few-second segments as it is
/// watched, and AVPlayer only asks for the next few. This sits between them: it
/// serves the same playlist from inside the app, downloads segments in order up
/// to `ahead` seconds past the viewer, keeps them on disk, and drops the ones
/// already watched.
///
/// One segment is fetched at a time, in order. The server makes segments as it
/// goes, and asking far ahead of where it has got to makes it start over there.
final class HLSPrefetchProxy: @unchecked Sendable {

    enum ProxyError: Error {
        case unsupported
    }

    private struct Segment {
        let url: URL
        let start: Double
        let end: Double
    }

    /// Index used for the initialization segment (`#EXT-X-MAP`).
    private static let initIndex = -1
    /// Kept behind the viewer, so a short skip back needs no download.
    private static let keepBehind = 60.0

    private let remoteURL: URL
    private let ahead: Double
    private let maxBytes: Int
    private let directory: URL
    private let session: URLSession
    private let queue = DispatchQueue(label: "clearfin.hlsprefetch", qos: .userInitiated)
    private let lock = NSLock()

    private(set) var localURL: URL = .init(fileURLWithPath: "/")

    private var listener: NWListener?
    private var worker: Task<Void, Never>?
    private var masterPlaylist = ""
    private var mediaPlaylist = ""
    private var initURL: URL?
    private var segments: [Segment] = []
    private var fileExtension = "mp4"

    // Guarded by `lock`.
    private var cached: [Int: Int] = [:]
    private var waiting: [Int: Int] = [:]
    private var failures: [Int: Int] = [:]
    private var fetching: (index: Int, task: Task<(Data, URLResponse), Error>)?
    private var playhead: Double
    /// Nothing is fetched ahead until the player has asked for a segment.
    private var anchored = false
    private var stopped = false

    init(remoteURL: URL, startAt: Double, ahead: Double = 600, maxBytes: Int = 3 << 30) {
        self.remoteURL = remoteURL
        self.playhead = max(0, startAt)
        self.ahead = ahead
        self.maxBytes = maxBytes
        self.directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ClearFinPrefetch", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.urlCache = nil
        self.session = URLSession(configuration: configuration)
    }

    deinit {
        stop()
    }

    // MARK: - Lifecycle

    /// Reads the playlists and opens the local server. Throws if this is not a
    /// finished (on-demand) playlist, in which case the caller plays directly.
    func start() async throws {
        let master = try await text(at: remoteURL)
        let (rewrittenMaster, variantURL) = try Self.parseMaster(master, base: remoteURL)
        masterPlaylist = rewrittenMaster
        try await parseMedia(text(at: variantURL), base: variantURL)

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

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
              let url = URL(string: "http://127.0.0.1:\(port)/master.m3u8")
        else { throw ProxyError.unsupported }
        localURL = url

        worker = Task.detached { [weak self] in
            while !Task.isCancelled {
                guard let proxy = self, !proxy.isStopped else { return }
                if await !(proxy.fetchNext()) {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            }
        }
    }

    func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        let current = fetching
        fetching = nil
        lock.unlock()

        current?.task.cancel()
        worker?.cancel()
        session.invalidateAndCancel()
        listener?.cancel()
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Progress

    /// Tells the downloader where the viewer is, in seconds of the movie.
    func setPlayhead(_ seconds: Double) {
        lock.lock()
        defer { lock.unlock() }
        playhead = max(0, seconds)
        releaseBehind()
    }

    /// Seconds of the movie on the device, without a gap, from `seconds` on.
    func secondsAhead(of seconds: Double) -> Double {
        lock.lock()
        defer { lock.unlock() }
        guard var index = segmentIndex(at: seconds) else { return 0 }
        var end = seconds
        while index < segments.count, cached[index] != nil {
            end = segments[index].end
            index += 1
        }
        return max(0, end - seconds)
    }

    /// Bytes on disk right now (for tests).
    var bytesCached: Int {
        lock.lock()
        defer { lock.unlock() }
        return cached.values.reduce(0, +)
    }

    var segmentCount: Int {
        segments.count
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func segmentIndex(at seconds: Double) -> Int? {
        var low = 0
        var high = segments.count - 1
        while low <= high {
            let middle = (low + high) / 2
            if segments[middle].end <= seconds {
                low = middle + 1
            } else if segments[middle].start > seconds {
                high = middle - 1
            } else {
                return middle
            }
        }
        return nil
    }

    private func releaseBehind() {
        for index in cached.keys where index != Self.initIndex && waiting[index] == nil {
            // Behind the viewer, or left far ahead by a skip back.
            if segments[index].end < playhead - Self.keepBehind || segments[index].start > playhead + ahead + Self.keepBehind {
                cached[index] = nil
                try? FileManager.default.removeItem(at: file(for: index))
            }
        }
    }

    // MARK: - Download

    private func file(for index: Int) -> URL {
        directory.appendingPathComponent("\(index).seg")
    }

    /// The segment to download now: one the player is waiting for, otherwise
    /// the first one missing inside the cushion.
    private func nextTarget() -> Int? {
        if let wanted = waiting.keys.filter({ cached[$0] == nil }).min() {
            return wanted
        }
        guard anchored, var index = segmentIndex(at: playhead) else { return nil }
        guard cached.values.reduce(0, +) < maxBytes else { return nil }
        while index < segments.count, segments[index].start <= playhead + ahead {
            if cached[index] == nil {
                return (failures[index] ?? 0) < 4 ? index : nil
            }
            index += 1
        }
        return nil
    }

    /// Downloads one segment. Returns false when there is nothing to do.
    private func fetchNext() async -> Bool {
        lock.lock()
        guard !stopped, let index = nextTarget(),
              let url = index == Self.initIndex ? initURL : segments[index].url
        else {
            lock.unlock()
            return false
        }
        let session = session
        let task = Task { try await session.data(from: url) }
        fetching = (index, task)
        lock.unlock()

        var data: Data?
        var cancelled = false
        do {
            let (body, response) = try await task.value
            if (response as? HTTPURLResponse)?.statusCode == 200, !body.isEmpty {
                data = body
            }
        } catch {
            cancelled = task.isCancelled
        }

        let saved = data.map { (try? $0.write(to: file(for: index), options: .atomic)) != nil } ?? false

        lock.lock()
        fetching = nil
        if saved, let data {
            cached[index] = data.count
            failures[index] = nil
        } else if !cancelled {
            failures[index, default: 0] += 1
        }
        let failed = !saved && !cancelled
        lock.unlock()

        if failed {
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        return true
    }

    /// Waits until segment `index` is on disk, moving it to the front of the line.
    private func segmentData(_ index: Int) async -> Data? {
        lock.lock()
        if index != Self.initIndex {
            let start = segments[index].start
            // A jump (resume, skip, rewind): the cushion starts again from here.
            if !anchored || start < playhead - Self.keepBehind || start > playhead + ahead {
                if anchored || start > playhead {
                    playhead = start
                }
                anchored = true
            }
        }
        waiting[index, default: 0] += 1
        failures[index] = nil
        if let current = fetching, cached[index] == nil, current.index != index {
            current.task.cancel()
        }
        lock.unlock()

        defer {
            lock.lock()
            waiting[index, default: 1] -= 1
            if waiting[index] == 0 {
                waiting[index] = nil
            }
            lock.unlock()
        }

        while true {
            lock.lock()
            let ready = cached[index] != nil
            let givenUp = stopped || (failures[index] ?? 0) >= 4
            lock.unlock()

            if ready {
                return try? Data(contentsOf: file(for: index))
            }
            if givenUp {
                return nil
            }
            try? await Task.sleep(nanoseconds: 80_000_000)
        }
    }

    // MARK: - Playlists

    private func text(at url: URL) async throws -> String {
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8),
              text.hasPrefix("#EXTM3U")
        else { throw ProxyError.unsupported }
        return text
    }

    private static func absolute(_ uri: String, _ base: URL) -> URL? {
        URL(string: uri, relativeTo: base)?.absoluteURL
    }

    /// Replaces the `URI="…"` in a tag line.
    private static func replacingURI(in line: String, with transform: (String) -> String?) -> String {
        guard let open = line.range(of: "URI=\""),
              let close = line[open.upperBound...].firstIndex(of: "\""),
              let new = transform(String(line[open.upperBound ..< close]))
        else { return line }
        return line.replacingCharacters(in: open.upperBound ..< close, with: new)
    }

    /// Keeps the first video variant, pointed at this server; anything else the
    /// playlist refers to (subtitles, preview images) is left on Jellyfin.
    private static func parseMaster(_ text: String, base: URL) throws -> (String, URL) {
        var output: [String] = []
        var variant: URL?
        var expectingVariant = false

        for line in text.components(separatedBy: .newlines) where !line.isEmpty {
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                if variant == nil {
                    output.append(line)
                }
                expectingVariant = true
            } else if line.hasPrefix("#") {
                output.append(replacingURI(in: line) { absolute($0, base)?.absoluteString })
            } else if expectingVariant {
                expectingVariant = false
                if variant == nil {
                    variant = absolute(line, base)
                    output.append("media.m3u8")
                }
            }
        }

        guard let variant else { throw ProxyError.unsupported }
        return (output.joined(separator: "\n") + "\n", variant)
    }

    private func parseMedia(_ text: String, base: URL) throws {
        var output: [String] = []
        var duration: Double?
        var clock = 0.0
        var segments: [Segment] = []

        guard text.contains("#EXT-X-ENDLIST"), !text.contains("#EXT-X-KEY"), !text.contains("#EXT-X-BYTERANGE") else {
            throw ProxyError.unsupported
        }

        for line in text.components(separatedBy: .newlines) where !line.isEmpty {
            if line.hasPrefix("#EXTINF:") {
                duration = Double(line.dropFirst(8).prefix { $0 != "," })
                output.append(line)
            } else if line.hasPrefix("#EXT-X-MAP") {
                output.append(Self.replacingURI(in: line) { uri in
                    initURL = Self.absolute(uri, base)
                    return "init.seg"
                })
            } else if line.hasPrefix("#") {
                output.append(line)
            } else if let length = duration, let url = Self.absolute(line, base) {
                if url.path.hasSuffix(".ts") {
                    fileExtension = "ts"
                }
                output.append("\(segments.count).seg")
                segments.append(Segment(url: url, start: clock, end: clock + length))
                clock += length
                duration = nil
            }
        }

        guard !segments.isEmpty else { throw ProxyError.unsupported }
        self.segments = segments
        // AVPlayer goes by the extension as well as the content type.
        mediaPlaylist = output.joined(separator: "\n")
            .replacingOccurrences(of: ".seg", with: "." + (fileExtension == "ts" ? "ts" : "mp4")) + "\n"
    }

    // MARK: - Serving AVPlayer

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        Task.detached { [weak self] in
            var buffer = Data()
            while let proxy = self, !proxy.isStopped {
                guard await proxy.handleRequest(on: connection, buffer: &buffer) else { break }
            }
            connection.cancel()
        }
    }

    /// Answers one request. Returns false when the connection should close.
    private func handleRequest(on connection: NWConnection, buffer: inout Data) async -> Bool {
        let terminator = Data("\r\n\r\n".utf8)
        while buffer.range(of: terminator) == nil {
            guard let more = await receive(connection), buffer.count < 64 << 10 else { return false }
            buffer.append(more)
        }
        guard let end = buffer.range(of: terminator) else { return false }
        let head = String(decoding: buffer[buffer.startIndex ..< end.lowerBound], as: UTF8.self)
        buffer.removeSubrange(buffer.startIndex ..< end.upperBound)

        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2 else { return false }
        let method = String(parts[0])
        let name = String(parts[1].split(separator: "?").first ?? "").dropFirst()

        var body: Data?
        var type = "application/vnd.apple.mpegurl"
        if name == "master.m3u8" {
            body = Data(masterPlaylist.utf8)
        } else if name == "media.m3u8" {
            body = Data(mediaPlaylist.utf8)
        } else {
            type = fileExtension == "ts" ? "video/mp2t" : "video/mp4"
            let stem = String(name.split(separator: ".").first ?? "")
            if stem == "init", initURL != nil {
                body = await segmentData(Self.initIndex)
            } else if let index = Int(stem), segments.indices.contains(index) {
                body = await segmentData(index)
            }
        }

        guard let body else {
            _ = await send(connection, Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            return false
        }

        var first = 0
        var last = body.count - 1
        var partial = false
        if let range = lines.first(where: { $0.lowercased().hasPrefix("range:") }),
           let spec = range.split(separator: "=").last
        {
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            if bounds.count == 2, let a = Int(bounds[0].trimmingCharacters(in: .whitespaces)), a >= 0, a < body.count {
                first = a
                if let b = Int(bounds[1]) {
                    last = max(a, min(b, body.count - 1))
                }
                partial = true
            }
        }

        var response = partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        response += "Content-Type: \(type)\r\nAccept-Ranges: bytes\r\nContent-Length: \(last - first + 1)\r\n"
        if partial {
            response += "Content-Range: bytes \(first)-\(last)/\(body.count)\r\n"
        }
        response += "Connection: keep-alive\r\n\r\n"

        guard await send(connection, Data(response.utf8)) else { return false }
        if method == "HEAD" {
            return true
        }
        return await send(connection, body.subdata(in: first ..< last + 1))
    }

    private func receive(_ connection: NWConnection) async -> Data? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16 << 10) { data, _, _, _ in
                continuation.resume(returning: data?.isEmpty == false ? data : nil)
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
