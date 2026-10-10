//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import AVKit
import FactoryKit
import JellyfinAPI
import Logging
import SwiftUI
import Transmission

// TODO: remove

struct NativeVideoPlayer: View {

    @Environment(\.presentationCoordinator)
    private var presentationCoordinator

    @InjectedObject(\.mediaPlayerManager)
    private var manager: MediaPlayerManager

    @LazyState
    private var proxy: AVMediaPlayerProxy

    @Router
    private var router

    init() {
        self._proxy = .init(wrappedValue: AVMediaPlayerProxy())
    }

    var body: some View {
        ZStack {

            Color.black

            switch manager.state {
            case .playback:
                NativeVideoPlayerView(proxy: proxy)
            default:
                ProgressView()
            }

            // Covers the player while the filtered copy is being built. This
            // sits outside the state switch because the build happens after
            // the manager has already reached `.playback` — the player view
            // exists, it just has nothing to show yet.
            if let progress = manager.clearFinBuildProgress {
                ClearFinBuildProgressView(progress: progress) {
                    manager.clearFinStartNowRequested = true
                }
            }
        }
        .animation(.easeInOut(duration: 0.25), value: manager.clearFinBuildProgress)
        .onAppear {
            manager.proxy = proxy
            manager.start()
        }
        .prefersStatusBarHidden()
        .backport
        .onChange(of: presentationCoordinator.isPresented) { _, isPresented in
            Container.shared.mediaPlayerManager.reset()
            guard !isPresented else { return }
            manager.stop()
        }
        .alert(
            L10n.error,
            isPresented: .constant(manager.error != nil)
        ) {
            Button(L10n.close, role: .cancel) {
                Container.shared.mediaPlayerManager.reset()
                router.dismiss()
            }
        } message: {
            Text(L10n.unableToLoadThisItem)
        }
        .confirmationDialog(
            manager.clearFinFilterPrompt?.title ?? "",
            isPresented: Binding(
                get: { manager.clearFinFilterPrompt != nil },
                set: { isPresented in
                    if !isPresented {
                        manager.clearFinFilterPrompt = nil
                    }
                }
            ),
            titleVisibility: .visible
        ) {
            Button("Watch Filtered") {
                manager.clearFinFilterPrompt?.onChoice(true)
                manager.clearFinFilterPrompt = nil
            }
            Button("Watch Original", role: .destructive) {
                manager.clearFinFilterPrompt?.onChoice(false)
                manager.clearFinFilterPrompt = nil
            }
        } message: {
            Text("Clearfin has an edited version of this title. Which would you like to watch?")
        }
        .onFinalDisappear {
            manager.stop()
        }
    }
}

extension NativeVideoPlayer {

    private struct NativeVideoPlayerView: PlatformViewControllerRepresentable {

        let proxy: AVMediaPlayerProxy

        func makeUIViewController(context: Context) -> UINativeVideoPlayerViewController {
            UINativeVideoPlayerViewController(proxy: proxy)
        }

        func updateUIViewController(_ uiViewController: UINativeVideoPlayerViewController, context: Context) {}
    }

    private class UINativeVideoPlayerViewController: AVPlayerViewController {

        private let proxy: AVMediaPlayerProxy

        init(proxy: AVMediaPlayerProxy) {
            self.proxy = proxy

            super.init(nibName: nil, bundle: nil)

            player = proxy.player

            player?.allowsExternalPlayback = true
            player?.appliesMediaSelectionCriteriaAutomatically = false
            player?.usesExternalPlaybackWhileExternalScreenIsActive = true
            allowsPictureInPicturePlayback = true

            #if !os(tvOS)
            updatesNowPlayingInfoCenter = false
            #endif
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }
    }
}
