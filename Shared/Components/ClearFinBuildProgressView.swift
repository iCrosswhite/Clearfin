//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI

/// Shown while the ClearFin server builds a filtered copy of the movie.
///
/// DECISION (2026-08): this exists because preparing a filtered movie blocks
/// playback for up to two minutes with nothing on screen, which reads as a
/// crash rather than as work in progress. The bar is stage-based (trim →
/// join → mute) rather than a byte percentage, because the underlying
/// pipeline is a handful of discrete ffmpeg passes; interpolating a smooth
/// percentage across them would be inventing precision that doesn't exist.
struct ClearFinBuildProgressView: View {

    let progress: ClearFinService.BuildProgress
    var onStartNow: (() -> Void)?

    private var fraction: Double {
        Double(progress.percent) / 100
    }

    var body: some View {
        ZStack {
            Color.black
                .opacity(0.85)
                .ignoresSafeArea()

            VStack(spacing: 28) {

                Text(progress.title ?? L10n.clearFinLoadingFilteredMovie)
                    .font(.title2)
                    .fontWeight(.semibold)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.primary)

                VStack(spacing: 12) {
                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(.white.opacity(0.15))

                            Capsule()
                                .fill(.white)
                                .frame(width: max(0, geometry.size.width * fraction))
                                .animation(.easeOut(duration: 0.4), value: fraction)
                        }
                    }
                    .frame(height: 10)

                    HStack {
                        // The server's own stage description ("Trimming part
                        // 2 of 5"), so the wait is legible rather than an
                        // anonymous bar creeping along.
                        Text(progress.label)
                            .foregroundStyle(.secondary)

                        Spacer()

                        Text("\(progress.percent)%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                }
                .frame(maxWidth: 620)

                #if os(iOS)
                if progress.canStartNow, let onStartNow {
                    Button("Start now anyway", action: onStartNow)
                        .buttonStyle(.bordered)
                }
                #endif
            }
            .edgePadding()
        }
        .colorScheme(.dark)
        .transition(.opacity)
    }
}
