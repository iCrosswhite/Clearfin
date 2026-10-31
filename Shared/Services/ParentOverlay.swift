//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI
import UIKit

/// Full-screen notices from a parent: a message to read, or a lock screen.
///
/// DECISION (2026-10): these live in a window of their own, above everything
/// the app presents, so they show over a movie, the system player and any
/// sheet alike. A message sent while a video plays has to be seen; a lock
/// screen has to cover whatever is underneath it.
@MainActor
final class ParentOverlay: ObservableObject {

    static let shared = ParentOverlay()

    struct Message: Equatable {
        let header: String
        let text: String
    }

    @Published
    private(set) var message: Message?
    /// Non-nil while locked; the text shown on the lock screen.
    @Published
    private(set) var lockText: String?

    private var window: UIWindow?
    private var previousKeyWindow: UIWindow?
    private var dismissTask: Task<Void, Never>?

    /// Shows a message until it is dismissed, or for `timeout` seconds if given.
    func show(header: String, text: String, timeout: TimeInterval? = nil) {
        message = Message(header: header, text: text)
        refreshWindow()

        dismissTask?.cancel()
        if let timeout, timeout > 0 {
            dismissTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                guard !Task.isCancelled else { return }
                self?.dismissMessage()
            }
        }
    }

    func dismissMessage() {
        dismissTask?.cancel()
        message = nil
        refreshWindow()
    }

    /// nil unlocks.
    func setLock(_ text: String?) {
        guard lockText != text else { return }
        lockText = text
        refreshWindow()
    }

    private func refreshWindow() {
        if message == nil, lockText == nil {
            window?.isHidden = true
            window = nil
            previousKeyWindow?.makeKey()
            previousKeyWindow = nil
            return
        }

        guard window == nil else { return }

        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }

        previousKeyWindow = scene.windows.first(where: \.isKeyWindow)

        let newWindow = UIWindow(windowScene: scene)
        newWindow.windowLevel = UIWindow.Level.alert + 100
        let host = UIHostingController(rootView: ParentOverlayView(model: self))
        host.view.backgroundColor = .clear
        newWindow.rootViewController = host
        newWindow.backgroundColor = .clear
        newWindow.makeKeyAndVisible()
        window = newWindow
    }
}

private struct ParentOverlayView: View {

    @ObservedObject
    var model: ParentOverlay

    var body: some View {
        ZStack {
            if let lockText = model.lockText {
                lock(lockText)
            } else if let message = model.message {
                notice(message)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.message)
        .animation(.easeInOut(duration: 0.2), value: model.lockText)
    }

    private func lock(_ text: String) -> some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 28) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 64))

                Text("Clearfin is locked")
                    .font(.largeTitle)
                    .fontWeight(.bold)

                Text(text)
                    .font(.title3)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 800)
            }
            .padding(60)
        }
        .colorScheme(.dark)
    }

    private func notice(_ message: ParentOverlay.Message) -> some View {
        ZStack {
            Color.black.opacity(0.88).ignoresSafeArea()

            VStack(spacing: 28) {
                Image(systemName: "bubble.left.fill")
                    .font(.system(size: 48))

                if message.header.isNotEmpty {
                    Text(message.header)
                        .font(.title)
                        .fontWeight(.semibold)
                        .multilineTextAlignment(.center)
                }

                Text(message.text)
                    .font(.title2)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 800)

                Button("OK") {
                    model.dismissMessage()
                }
                .buttonStyle(.borderedProminent)
                .padding(.top, 8)
            }
            .padding(60)
        }
        .colorScheme(.dark)
    }
}
