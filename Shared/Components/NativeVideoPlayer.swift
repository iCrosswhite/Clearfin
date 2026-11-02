//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import AVKit
import Combine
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

    /// Set once the viewer closed the player themselves, so the dismissal
    /// below (for a stop that came from elsewhere) doesn't fire a second time.
    @State
    private var isBeingDismissedByTransition = false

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
            #if os(iOS)
            // A thin line along the very bottom edge: how far you've watched
            // (bright) and how much is downloaded ahead (dim), so a stall that's
            // about to happen shows up beforehand. Sits outside the system
            // controls. Not on Apple TV: it stayed on screen the whole movie, and
            // the system scrubber there can't be given a loaded-ahead layer.
            PlaybackEdgeLine(
                seconds: manager.secondsBox,
                buffered: proxy.bufferedSeconds,
                runtime: manager.item.runtime
            )
            #endif

            #if os(iOS)
            // iPhone/iPad have no system skip button, so draw one over the video.
            SkipOfferOverlay(offer: proxy.activeSkip) { offer in
                proxy.skip(offer)
            }
            #endif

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
            isBeingDismissedByTransition = true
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
        // A stop that arrives from elsewhere (a parent stopping the video from
        // their phone, or a lock) must close the player, not leave a spinner.
        .onReceive(manager.$state) { newState in
            if newState == .stopped, !isBeingDismissedByTransition {
                router.dismiss()
            }
        }
    }
}

/// Played and buffered progress as a hairline at the bottom of the screen.
private struct PlaybackEdgeLine: View {

    @ObservedObject
    var seconds: PublishedBox<Duration>
    @ObservedObject
    var buffered: PublishedBox<Duration>
    let runtime: Duration?

    private func fraction(_ value: Duration) -> CGFloat {
        guard let runtime, runtime > .zero else { return 0 }
        let f = value.seconds / runtime.seconds
        return f.isFinite ? CGFloat(min(max(f, 0), 1)) : 0
    }

    var body: some View {
        VStack {
            Spacer()
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Rectangle().fill(.white.opacity(0.18))
                    Rectangle()
                        .fill(.white.opacity(0.45))
                        .frame(width: geometry.size.width * fraction(buffered.value))
                    Rectangle()
                        .fill(.white.opacity(0.95))
                        .frame(width: geometry.size.width * fraction(seconds.value))
                }
            }
            .frame(height: 3)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

#if os(iOS)
/// The "Skip Intro" / "Skip Credits" button, bottom-right, above the system
/// controls. Visible only while the playhead is inside an offered stretch.
private struct SkipOfferOverlay: View {

    @ObservedObject
    var offer: PublishedBox<ClearFinService.SkipOffer?>
    let onSkip: (ClearFinService.SkipOffer) -> Void

    var body: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                if let current = offer.value {
                    Button {
                        onSkip(current)
                    } label: {
                        Label(current.title, systemImage: "forward.end.fill")
                            .font(.headline)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 12)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().strokeBorder(.white.opacity(0.35), lineWidth: 1))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .transition(.opacity.combined(with: .move(edge: .trailing)))
                }
            }
            .padding(.trailing, 28)
            .padding(.bottom, 96)
        }
        .animation(.easeInOut(duration: 0.25), value: offer.value?.id)
    }
}
#endif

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
        private var skipObserver: AnyCancellable?

        init(proxy: AVMediaPlayerProxy) {
            self.proxy = proxy

            super.init(nibName: nil, bundle: nil)

            player = proxy.player

            player?.allowsExternalPlayback = true
            player?.appliesMediaSelectionCriteriaAutomatically = false
            player?.usesExternalPlaybackWhileExternalScreenIsActive = true
            allowsPictureInPicturePlayback = true

            #if os(tvOS)
            // Apple TV has a system "Skip Intro" style button for exactly
            // this; shown while the playhead is inside a skippable stretch.
            skipObserver = proxy.activeSkip.$value
                .receive(on: DispatchQueue.main)
                .sink { [weak self] offer in
                    guard let self else { return }
                    guard let offer else {
                        self.contextualActions = []
                        return
                    }
                    let action = UIAction(title: offer.title, image: UIImage(systemName: "forward.end.fill")) { [weak self] _ in
                        self?.proxy.skip(offer)
                    }
                    self.contextualActions = [action]
                }
            #endif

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
