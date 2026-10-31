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
        let deviceID: String
        let room: String
        let profile: String
        let title: String
        let subtitle: String?
        let runtime: Double
        let reportedPosition: Double
        let isPaused: Bool
        let reportedAt: Date

        /// Where the playhead is at `date`, between reports.
        func position(at date: Date) -> Double {
            guard !isPaused else { return reportedPosition }
            let elapsed = min(max(date.timeIntervalSince(reportedAt), 0), 30)
            return min(reportedPosition + elapsed, runtime > 0 ? runtime : .infinity)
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
                    deviceID: deviceID,
                    room: names[deviceID] ?? session.deviceName ?? "A device",
                    profile: session.userName ?? "?",
                    title: item.name ?? "Unknown",
                    subtitle: subtitle,
                    runtime: runtime,
                    reportedPosition: position,
                    isPaused: session.playState?.isPaused == true,
                    reportedAt: reportedAt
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
