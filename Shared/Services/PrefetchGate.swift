//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Foundation

/// The decision at the heart of `ClearFinPrefetch`, with no app types in it
/// so it can be exercised on its own against a slow test server.
enum PrefetchGate {

    /// A connection must deliver at least this multiple of the movie's
    /// average bitrate to be trusted with direct playback. Movies are
    /// variable bitrate and the speed test is short, so average speed alone
    /// isn't enough margin.
    static let directPlaybackMargin = 1.6

    /// Playback may start once the rest of the movie would finish
    /// downloading in this share of the time it takes to watch it.
    static let startWhenDownloadTakes = 0.9

    /// …and this many seconds of the movie must already be on hand.
    static let minimumHeadStartSeconds = 25.0

    /// If the estimate says this few seconds remain, just start.
    static let closeEnoughSeconds = 5.0

    struct Status {
        let percent: Int
        let title: String
        let detail: String
    }

    enum Outcome {
        /// Play the original URL as before.
        case direct
        /// Play from the local server, which has the download running.
        case prefetch(PrefetchProxy)
        /// The viewer left while waiting.
        case cancelled
    }

    /// How far ahead the rolling cushion keeps, in seconds of the movie.
    static let cushionSeconds = 600.0

    @MainActor
    static func run(
        url: URL,
        duration: Double,
        start: Double,
        cushion: Bool = false,
        isCancelled: @escaping () -> Bool,
        startNowRequested: @escaping () -> Bool,
        report: @escaping (Status?) -> Void,
        log: @escaping (String) -> Void = { _ in }
    ) async -> Outcome {
        guard duration > 60,
              let probe = await PrefetchProxy.probe(url),
              let measured = await PrefetchProxy.measureThroughput(url, size: probe.size)
        else { return .direct }

        let size = probe.size
        let bitrate = Double(size) / duration // bytes per second of movie
        log("connection \(Int(measured / 1024)) KB/s, movie needs \(Int(bitrate / 1024)) KB/s")

        let startFraction = min(max(start / duration, 0), 0.98)
        let startOffset = Int64(Double(size) * startFraction)

        if measured >= bitrate * directPlaybackMargin {
            // Fast enough to start straight away. Where a cushion is wanted
            // (the Apple TVs), play through the local copy anyway, which keeps
            // about ten minutes downloaded ahead, so a slow patch on the
            // network is ridden out instead of showing a spinner.
            guard cushion else { return .direct }

            PrefetchProxy.clearStaleFiles()
            let cushionProxy = PrefetchProxy(remoteURL: url, size: size)
            do {
                try await cushionProxy.start(startOffset: startOffset, window: Int64(bitrate * cushionSeconds))
            } catch {
                cushionProxy.stop()
                return .direct
            }
            log("cushion on: keeping about \(Int(cushionSeconds / 60)) minutes ahead")
            return .prefetch(cushionProxy)
        }
        let playTime = duration * (1 - startFraction)
        let headStartBytes = Int64(bitrate * minimumHeadStartSeconds)

        PrefetchProxy.clearStaleFiles()
        let proxy = PrefetchProxy(remoteURL: url, size: size)
        do {
            try await proxy.start(startOffset: startOffset)
        } catch {
            proxy.stop()
            return .direct
        }

        defer { report(nil) }

        var firstEstimate: Double?
        // The speed estimate wobbles from second to second; the number shown
        // may only go down, unless the estimate jumps up by a lot.
        var shownMinutes = Int.max
        var shownProgress = 0
        while true {
            if isCancelled() {
                proxy.stop()
                return .cancelled
            }
            if proxy.failed {
                // The download itself is failing; fall back to the old behavior.
                proxy.stop()
                return .direct
            }

            let throughput = max(proxy.throughput ?? measured, 30000)
            let missing = Double(proxy.bytesMissing(from: startOffset))
            let wait = max(0, missing / throughput - playTime * startWhenDownloadTakes)

            let contiguousBytes = Int64(proxy.contiguousFraction(from: startOffset) * Double(size)) - startOffset
            let haveHeadStart = contiguousBytes >= headStartBytes || proxy.isComplete

            if startNowRequested() {
                return .prefetch(proxy)
            }
            if (wait <= closeEnoughSeconds && haveHeadStart) || proxy.isComplete {
                return .prefetch(proxy)
            }

            if firstEstimate == nil {
                firstEstimate = max(wait, 1)
            }
            let progress = 1 - min(1, wait / max(firstEstimate ?? 1, wait))
            shownProgress = max(shownProgress, Int((progress * 100).rounded()))

            let minutes = Int((wait / 60).rounded(.up))
            if minutes < shownMinutes || minutes > shownMinutes + 1 {
                shownMinutes = minutes
            }

            report(Status(
                percent: shownProgress,
                title: readyMessage(minutes: shownMinutes),
                detail: speedLabel(throughput: throughput, bitrate: bitrate)
            ))
            log("wait \(Int(wait)) s, throughput \(Int(throughput / 1024)) KB/s")

            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    static func readyMessage(minutes: Int) -> String {
        if minutes <= 1 {
            return "This movie will be ready to watch in about a minute"
        }
        return "This movie will be ready to watch in about \(minutes) minutes"
    }

    private static func speedLabel(throughput: Double, bitrate: Double) -> String {
        func mbps(_ bytes: Double) -> String {
            String(format: "%.1f", bytes * 8 / 1_000_000)
        }
        return "Your connection: \(mbps(throughput)) Mbps · this movie needs \(mbps(bitrate)) Mbps"
    }
}
