//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI

/// The parent's tab: see what is being watched and how far along it is, stop
/// a video with a reason shown on the TV, send a message, or lock a TV (or
/// every TV) out of the app until it is unlocked here.
struct ControlsView: View {

    @StateObject
    private var viewModel = ControlsViewModel()

    @State
    private var stopTarget: ControlsViewModel.Watching?
    @State
    private var messageTarget: ControlsViewModel.Watching?
    @State
    private var lockTarget: LockTarget?

    private struct LockTarget: Identifiable {
        let id: String
        let name: String
    }

    private func clock(_ seconds: Double) -> String {
        let total = Int(max(0, seconds))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    private func watchingRow(_ item: ControlsViewModel.Watching) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(item.room)
                    .font(.headline)

                Text("· \(item.profile)")
                    .foregroundStyle(.secondary)

                Spacer()

                if item.isPaused {
                    Label("Paused", systemImage: "pause.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.title3)
                    .fontWeight(.semibold)

                if let subtitle = item.subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            // Moves along by the clock between the app's progress reports.
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let position = item.position(at: context.date)

                VStack(spacing: 4) {
                    ProgressView(value: min(position, item.shownRuntime), total: item.shownRuntime)

                    HStack {
                        Text(clock(position))
                        Spacer()
                        if let version = item.versionLabel {
                            Text(version)
                            Spacer()
                        }
                        Text("−\(clock(max(0, item.shownRuntime - position)))")
                    }
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                }
            }

            HStack {
                Button(role: .destructive) {
                    stopTarget = item
                } label: {
                    Label("Stop video", systemImage: "stop.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)

                Button {
                    messageTarget = item
                } label: {
                    Label("Message", systemImage: "message.fill")
                }
                .buttonStyle(.bordered)

                Spacer()

                Button {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    Task { await viewModel.flagSpot(item) }
                } label: {
                    Label("Flag spot", systemImage: "flag.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            }
        }
        .padding(.vertical, 6)
    }

    private func tvRow(_ tv: ControlsViewModel.TV) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(tv.name)
                    .font(.headline)

                Text(tv
                    .isLocked ? "Locked" :
                    "Open · last used \(tv.lastSeen.formatted(.relative(presentation: .named))) by \(tv.lastProfile)")
                    .font(.caption)
                    .foregroundStyle(tv.isLocked ? .orange : .secondary)
            }

            Spacer()

            if tv.isLocked {
                Button("Unlock") {
                    Task { await viewModel.setLock(deviceID: tv.id, locked: false, message: "") }
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button {
                    lockTarget = LockTarget(id: tv.id, name: tv.name)
                } label: {
                    Label("Lock", systemImage: "lock.fill")
                }
                .buttonStyle(.bordered)
            }
        }
    }

    var body: some View {
        List {
            if let status = viewModel.statusText {
                Section {
                    Label(status, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }

            if let notice = viewModel.flagNotice {
                Section {
                    Label(notice, systemImage: "flag.fill")
                        .foregroundStyle(.orange)
                }
            }

            Section("Watching now") {
                if viewModel.watching.isEmpty {
                    Text("Nobody is watching anything right now.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(viewModel.watching) { item in
                        watchingRow(item)
                    }
                }
            }

            Section {
                ForEach(viewModel.tvs) { tv in
                    tvRow(tv)
                }

                if viewModel.everyoneLockMessage != nil {
                    Button {
                        Task { await viewModel.setLock(deviceID: "*", locked: false, message: "") }
                    } label: {
                        Label("Unlock every device", systemImage: "lock.open.fill")
                    }
                } else {
                    Button {
                        lockTarget = LockTarget(id: "*", name: "every device")
                    } label: {
                        Label("Lock every device", systemImage: "lock.fill")
                    }
                }
            } header: {
                Text("Apple TVs")
            } footer: {
                Text("A locked TV shows a lock screen over the whole app, and any video stops, until you unlock it here.")
            }
        }
        .navigationTitle("Controls")
        .onAppear { viewModel.start() }
        .onDisappear { viewModel.stop() }
        .sheet(item: $stopTarget) { target in
            ReasonSheet(
                title: "Stop \(target.room)",
                detail: "\(target.title) will stop on the TV. Anything you type below is shown on the screen so they know why.",
                placeholder: "Why? (optional)",
                actionTitle: "Stop video",
                isDestructive: true,
                allowsEmpty: true
            ) { reason in
                Task { await viewModel.stopVideo(target, reason: reason) }
            }
        }
        .sheet(item: $messageTarget) { target in
            ReasonSheet(
                title: "Message to \(target.room)",
                detail: "Shown full screen on the TV, over the video, until they press OK.",
                placeholder: "Your message",
                actionTitle: "Send",
                isDestructive: false,
                allowsEmpty: false
            ) { text in
                Task { await viewModel.sendMessage(to: target.id, header: "Message from your parent", text: text) }
            }
        }
        .sheet(item: $lockTarget) { target in
            ReasonSheet(
                title: "Lock \(target.name)",
                detail: "The app shows a lock screen with this message and stops any video. It stays locked until you unlock it here.",
                placeholder: "Message on the lock screen",
                actionTitle: "Lock",
                isDestructive: true,
                allowsEmpty: true,
                initialText: "Clearfin is locked for now."
            ) { message in
                Task { await viewModel.setLock(deviceID: target.id, locked: true, message: message) }
            }
        }
    }
}

/// A small form: some words and a button.
private struct ReasonSheet: View {

    @Environment(\.dismiss)
    private var dismiss

    let title: String
    let detail: String
    let placeholder: String
    let actionTitle: String
    let isDestructive: Bool
    let allowsEmpty: Bool
    var initialText = ""
    let onSend: (String) -> Void

    @State
    private var text = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(placeholder, text: $text, axis: .vertical)
                        .lineLimit(3 ... 6)
                } footer: {
                    Text(detail)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(actionTitle, role: isDestructive ? .destructive : nil) {
                        onSend(text)
                        dismiss()
                    }
                    .disabled(!allowsEmpty && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear { text = initialText }
        }
        .presentationDetents([.medium])
    }
}
