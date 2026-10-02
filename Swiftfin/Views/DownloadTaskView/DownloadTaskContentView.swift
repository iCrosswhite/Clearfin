//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Defaults
import FactoryKit
import JellyfinAPI
import SwiftUI

extension DownloadTaskView {

    struct ContentView: View {

        @Default(.accentColor)
        private var accentColor

        @Injected(\.downloadManager)
        private var downloadManager

        @Router
        private var router

        @ObservedObject
        var downloadTask: DownloadTask

        @State
        private var isPresentingFilterChoice: Bool = false

        @State
        private var isConfirmingDelete: Bool = false

        @State
        private var isCheckingForSegments: Bool = false

        @State
        private var playbackError: String?

        /// Decides whether to ask filtered-vs-original before downloading.
        ///
        /// DECISION (2026-08): the choice is made here, at download time,
        /// not at playback time like streaming. A downloaded movie is
        /// watched away from home where the ClearFin server is
        /// unreachable, so whatever lands on disk is final.
        private func beginDownload() {
            guard let itemID = downloadTask.item.id else { return }

            isCheckingForSegments = true

            Task {
                defer { isCheckingForSegments = false }

                do {
                    let hasSegments = try await ClearFinService.hasSegments(itemID: itemID)

                    if hasSegments {
                        isPresentingFilterChoice = true
                    } else {
                        // Nothing flagged — the original file is already the
                        // clean version, so there's nothing to choose between.
                        downloadManager.download(task: downloadTask, filterChoice: .original)
                    }
                } catch {
                    // Couldn't ask the server. Still offer the choice rather
                    // than silently downloading the original: if they pick
                    // filtered they'll get a clear reason why it failed, and
                    // if they pick original that's now an informed decision.
                    isPresentingFilterChoice = true
                }
            }
        }

        private func play() {
            do {
                let playbackItem = try MediaPlayerItem.buildOffline(for: downloadTask)
                let manager = MediaPlayerManager(playbackItem: playbackItem)

                router.route(to: .videoPlayer(manager: manager))
            } catch {
                playbackError = L10n.downloadUnplayable
            }
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 10) {

                VStack(alignment: .center) {
                    ImageView(downloadTask.item.imageSources(for: .landscape, size: .custom(width: 600)))
                        .frame(maxHeight: 300)
                        .aspectRatio(1.77, contentMode: .fill)
                        .cornerRadius(10)
                        .padding(.horizontal)
                        .subtleShadow()

                    ShelfView(downloadTask: downloadTask)

                    // TODO: Break into subview
                    switch downloadTask.state {
                    case .ready, .cancelled:
                        Button(L10n.download) {
                            beginDownload()
                        }
                        .frame(maxWidth: 300)
                        .frame(height: 50)
                        .disabled(isCheckingForSegments)
                    case let .downloading(progress):
                        if downloadTask.isPreparing {
                            let build = downloadTask.prepareProgress

                            VStack(alignment: .leading, spacing: 6) {
                                ProgressView(value: Double(build?.percent ?? 0), total: 100)

                                HStack {
                                    Text(build?.label.isEmpty == false ? build!.label : L10n.clearFinPreparing)

                                    Spacer()

                                    Text("\(build?.percent ?? 0)%")
                                }
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal)
                        }

                        HStack {
//                            CircularProgressView(progress: progress)
//                                .buttonStyle(.plain)
//                                .frame(width: 30, height: 30)

                            if !downloadTask.isPreparing {
                                // swiftlint:disable:next hard_coded_display_string
                                Text("\(Int(progress * 100))%")
                                    .foregroundColor(.secondary)
                            }

                            Spacer()

                            Button {
                                downloadManager.cancel(task: downloadTask)
                            } label: {
                                Image(systemName: "stop.circle")
                                    .foregroundColor(.red)
                            }
                        }
                        .padding(.horizontal)
                    case let .error(error):
                        VStack {
                            Button(L10n.retry) {
                                beginDownload()
                            }
                            .frame(maxWidth: 300)
                            .frame(height: 50)
                            .disabled(isCheckingForSegments)

                            Text(error.localizedDescription)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal)
                        }
                    case .complete:
                        VStack(spacing: 8) {
                            Button(L10n.play) {
                                play()
                            }
                            .frame(maxWidth: 300)
                            .frame(height: 50)

                            // Downloads bake in the filter choice, so say
                            // plainly which version is on this device —
                            // there's no way to tell from the file itself.
                            Label(
                                downloadTask.storedFilterChoice == .filtered
                                    ? L10n.downloadedFilteredVersion
                                    : L10n.downloadedOriginalVersion,
                                systemImage: downloadTask.storedFilterChoice == .filtered
                                    ? "checkmark.shield"
                                    : "exclamationmark.shield"
                            )
                            .font(.footnote)
                            .foregroundStyle(.secondary)

                            Button(L10n.delete, role: .destructive) {
                                isConfirmingDelete = true
                            }
                            .padding(.top, 8)
                        }
                    }
                }
            }
            .confirmationDialog(
                downloadTask.item.displayTitle,
                isPresented: $isConfirmingDelete,
                titleVisibility: .visible
            ) {
                Button(L10n.delete, role: .destructive) {
                    downloadManager.delete(task: downloadTask)
                    router.dismiss()
                }
            } message: {
                Text("This removes the movie from your iPhone. You can download it again later.")
            }
            .confirmationDialog(
                downloadTask.item.displayTitle,
                isPresented: $isPresentingFilterChoice,
                titleVisibility: .visible
            ) {
                Button(L10n.downloadFiltered) {
                    downloadManager.download(task: downloadTask, filterChoice: .filtered)
                }

                Button(L10n.downloadOriginal, role: .destructive) {
                    downloadManager.download(task: downloadTask, filterChoice: .original)
                }
            } message: {
                Text(L10n.downloadFilterChoiceMessage)
            }
            .alert(
                L10n.error,
                isPresented: Binding(
                    get: { playbackError != nil },
                    set: { isPresented in
                        if !isPresented {
                            playbackError = nil
                        }
                    }
                )
            ) {
                Button(L10n.dismiss) {
                    playbackError = nil
                }
            } message: {
                Text(playbackError ?? "")
            }
        }
    }
}

extension DownloadTaskView.ContentView {

    struct ShelfView: View {

        @ObservedObject
        var downloadTask: DownloadTask

        var body: some View {
            VStack(alignment: .center, spacing: 10) {

                if let seriesName = downloadTask.item.seriesName {
                    Text(seriesName)
                        .font(.headline)
                        .fontWeight(.semibold)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .padding(.horizontal)
                        .foregroundColor(.secondary)
                }

                Text(downloadTask.item.displayTitle)
                    .font(.title2)
                    .fontWeight(.bold)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .padding(.horizontal)

                DotHStack {
                    if downloadTask.item.type == .episode {
                        if let episodeLocation = downloadTask.item.episodeLocator {
                            Text(episodeLocation)
                        }
                    } else {
                        if let firstGenre = downloadTask.item.genres?.first {
                            Text(firstGenre)
                        }
                    }

                    if let productionYear = downloadTask.item.premiereDateYear {
                        Text(productionYear)
                    }

                    if let runtime = downloadTask.item.runTimeLabel {
                        Text(runtime)
                    }
                }
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.horizontal)
            }
        }
    }
}
