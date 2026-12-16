//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import FactoryKit
import Foundation
import JellyfinAPI

/// What the parent's Controls tab shows and does: who is watching what and
/// how far along, the Apple TVs and whether each is locked, and the stop,
/// message and lock actions.
///
/// DECISION (2026-10): stop and message go through Jellyfin's own session
/// commands (the apps already listen for them), so they work on any
/// connection the phone has to Jellyfin. The playhead comes from the progress
/// each app already reports to Jellyfin every few seconds; between reports
/// the screen moves it along by the clock, as long as the video isn't paused.
@MainActor
final class ControlsViewModel: ObservableObject {

    struct Watching: Identifiable {

        let id: String // Jellyfin session id
        let itemID: String
        let deviceID: String
        let room: String
        let profile: String
        let title: String
        let subtitle: String?
        let runtime: Double
        let reportedPosition: Double
        let isPaused: Bool
        let reportedAt: Date
        /// "filtered", "original" or "unknown", as the app reported when it started.
        let mode: String
        /// Stretches of the original that the filtered copy leaves out (seconds).
        let removed: [[Double]]

        /// Where the playhead is in the *original* at `date`, between reports.
        func originalPosition(at date: Date) -> Double {
            guard !isPaused else { return reportedPosition }
            let elapsed = min(max(date.timeIntervalSince(reportedAt), 0), 30)
            return min(reportedPosition + elapsed, runtime > 0 ? runtime : .infinity)
        }

        /// How much of the original the playing file leaves out, up to `time`.
        private func removedBefore(_ time: Double) -> Double {
            var total = 0.0
            for range in removed where range.count == 2 {
                if time >= range[1] {
                    total += range[1] - range[0]
                } else if time > range[0] {
                    total += time - range[0]
                } else {
                    break
                }
            }
            return total
        }

        /// The playhead in the time of the file actually playing: the filtered
        /// copy is shorter than the original, so skipped scenes are taken out.
        func position(at date: Date) -> Double {
            let original = originalPosition(at: date)
            return max(0, original - removedBefore(original))
        }

        /// Length of the file actually playing.
        var shownRuntime: Double {
            max(1, runtime - removedBefore(.infinity))
        }

        var versionLabel: String? {
            switch mode {
            case "filtered": "Filtered copy"
            case "original": "Original (unfiltered)"
            default: nil
            }
        }
    }

    struct TV: Identifiable {

        let id: String
        let name: String
        let lastProfile: String
        let lastSeen: Date
        let lockMessage: String? // non-nil when locked

        var isLocked: Bool {
            lockMessage != nil
        }
    }

    @Published
    private(set) var watching: [Watching] = []
    @Published
    private(set) var tvs: [TV] = []
    @Published
    private(set) var everyoneLockMessage: String?
    @Published
    private(set) var statusText: String?
    /// A short confirmation after flagging a spot ("Flagged at 1:12:24").
    @Published
    private(set) var flagNotice: String?

    private var loop: Task<Void, Never>?

    private var userSession: UserSession? {
        Container.shared.userSessionManager().currentSession
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    func refresh() async {
        guard let userSession else { return }

        async let devices = ClearFinService.knownDevices()
        async let locks = ClearFinService.lockedDevices(accessToken: userSession.user.accessToken)
        let sessionsResult = try? await userSession.client.send(
            Paths.getSessions(parameters: .init(activeWithinSeconds: 120))
        ).value

        let knownDevices = await devices
        let lockedDevices = await locks
        let names = Dictionary(
            knownDevices.compactMap { $0.name.isEmpty ? nil : ($0.id, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )

        if let sessions = sessionsResult {
            // Which version each device is playing, so the playhead can follow that file.
            var timelines: [String: ClearFinService.PlayTimeline] = [:]
            for session in sessions {
                guard let deviceID = session.deviceID, let itemID = session.nowPlayingItem?.id,
                      deviceID != ClearFinService.deviceID else { continue }
                if let timeline = await ClearFinService.playTimeline(
                    deviceID: deviceID,
                    itemID: itemID,
                    accessToken: userSession.user.accessToken
                ) {
                    timelines["\(deviceID)|\(itemID)"] = timeline
                }
            }

            watching = sessions.compactMap { session -> Watching? in
                guard let id = session.id,
                      let item = session.nowPlayingItem,
                      let deviceID = session.deviceID,
                      deviceID != ClearFinService.deviceID
                else { return nil }

                let ticksPerSecond = 10_000_000.0
                let runtime = Double(item.runTimeTicks ?? 0) / ticksPerSecond
                let position = Double(session.playState?.positionTicks ?? 0) / ticksPerSecond
                let reportedAt = session.lastPlaybackCheckIn ?? session.lastActivityDate ?? .now

                let subtitle: String? = item.seriesName.map { series in
                    if let season = item.parentIndexNumber, let episode = item.indexNumber {
                        return "\(series) · S\(season) E\(episode)"
                    }
                    return series
                }

                return Watching(
                    id: id,
                    itemID: item.id ?? "",
                    deviceID: deviceID,
                    room: names[deviceID] ?? session.deviceName ?? "A device",
                    profile: session.userName ?? "?",
                    title: item.name ?? "Unknown",
                    subtitle: subtitle,
                    runtime: runtime,
                    reportedPosition: position,
                    isPaused: session.playState?.isPaused == true,
                    reportedAt: reportedAt,
                    mode: timelines["\(deviceID)|\(item.id ?? "")"]?.mode ?? "unknown",
                    removed: timelines["\(deviceID)|\(item.id ?? "")"]?.removed ?? []
                )
            }
            .sorted { $0.room < $1.room }
            statusText = nil
        } else {
            statusText = "Can't reach the server right now."
        }

        tvs = knownDevices.map { device in
            TV(
                id: device.id,
                name: device.name.isEmpty ? "Apple TV (not named yet)" : device.name,
                lastProfile: device.lastUser ?? "?",
                lastSeen: Date(timeIntervalSince1970: device.lastActivity),
                lockMessage: lockedDevices[device.id]
            )
        }
        everyoneLockMessage = lockedDevices["*"]
    }

    // MARK: - Actions

    /// Stops the video. With a reason, the TV then shows it on screen.
    func stopVideo(_ target: Watching, reason: String) async {
        guard let userSession else { return }

        let stop = Paths.sendPlaystateCommand(
            sessionID: target.id,
            command: PlaystateCommand.stop.rawValue,
            seekPositionTicks: nil
        )
        _ = try? await userSession.client.send(stop)

        let text = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isNotEmpty {
            // Give the player a moment to close so the message lands on the home screen.
            try? await Task.sleep(for: .seconds(1))
            await sendMessage(to: target.id, header: "Your video was stopped", text: text)
        }
        await refresh()
    }

    /// Flags the spot the TV is at right now, so it can be found and edited
    /// later from the web page. Positions are in the original movie's time.
    func flagSpot(_ target: Watching) async {
        guard let userSession, target.itemID.isNotEmpty else { return }
        let position = target.originalPosition(at: .now)
        let clock = { () -> String in
            let total = Int(position)
            let h = total / 3600, m = (total % 3600) / 60, s = total % 60
            return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
        }()

        let ok = await ClearFinService.flagSpot(
            itemID: target.itemID,
            position: position,
            deviceID: target.deviceID,
            accessToken: userSession.user.accessToken
        )
        flagNotice = ok ? "Flagged \(target.title) at \(clock)" : "The flag didn't go through. Is the server reachable?"
        try? await Task.sleep(for: .seconds(4))
        flagNotice = nil
    }

    func sendMessage(to sessionID: String, header: String, text: String) async {
        guard let userSession else { return }
        let request = Paths.sendMessageCommand(sessionID: sessionID, MessageCommand(header: header, text: text))
        _ = try? await userSession.client.send(request)
    }

    func setLock(deviceID: String, locked: Bool, message: String) async {
        guard let userSession else { return }
        let ok = await ClearFinService.setLock(
            deviceID: deviceID,
            locked: locked,
            message: message,
            accessToken: userSession.user.accessToken
        )
        statusText = ok ? nil : "The lock didn't go through. Is the server reachable?"
        await refresh()
    }
}
