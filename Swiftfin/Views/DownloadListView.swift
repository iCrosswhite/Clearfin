//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI

struct DownloadListView: View {

    @ObservedObject
    var viewModel: DownloadListViewModel

    var body: some View {
        Group {
            if viewModel.items.isEmpty {
                ContentUnavailableView("No downloads yet", systemImage: "arrow.down.circle")
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 0) {
                        ForEach(viewModel.items) { item in
                            DownloadTaskRow(downloadTask: item)
                        }
                    }
                }
            }
        }
        .navigationTitle(L10n.downloads)
        .backport
        .toolbarTitleDisplayMode(.inline)
        .onAppear { viewModel.refresh() }
    }
}

extension DownloadListView {

    struct DownloadTaskRow: View {

        @Router
        private var router

        @ObservedObject
        var downloadTask: DownloadTask

        private var posterURLs: [URL?] {
            [
                downloadTask.getImageURL(name: "Primary"),
                downloadTask.item.imageSource(.primary, environment: ImageSourceOptions(maxWidth: 300)).url,
            ]
        }

        private func bytes(_ count: Int64) -> String {
            ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
        }

        @ViewBuilder
        private var status: some View {
            switch downloadTask.state {
            case let .downloading(progress):
                if downloadTask.isPreparing {
                    if let build = downloadTask.prepareProgress {
                        ProgressView(value: Double(build.percent), total: 100)

                        Text("Preparing filtered copy… \(build.percent)%")
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)

                        Text("Preparing filtered copy…")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView(value: progress)

                    HStack {
                        Text("\(bytes(downloadTask.bytesDownloaded)) of \(bytes(downloadTask.totalBytes))")

                        Spacer()

                        Text("\(Int(progress * 100))%")
                    }
                    .foregroundStyle(.secondary)

                    if downloadTask.bytesPerSecond > 0 {
                        Text("\(bytes(Int64(downloadTask.bytesPerSecond)))/s")
                            .foregroundStyle(.secondary)
                    }
                }
            case let .error(error):
                Text(error.localizedDescription)
                    .foregroundStyle(.red)
            case .complete:
                Label(
                    downloadTask.storedFilterChoice == .filtered
                        ? L10n.downloadedFilteredVersion
                        : L10n.downloadedOriginalVersion,
                    systemImage: downloadTask.storedFilterChoice == .filtered
                        ? "checkmark.shield"
                        : "exclamationmark.shield"
                )
                .foregroundStyle(.secondary)
            case .ready, .cancelled:
                EmptyView()
            }
        }

        var body: some View {
            Button {
                router.route(to: .downloadTask(downloadTask: downloadTask))
            } label: {
                HStack(spacing: 14) {
                    ImageView(posterURLs)
                        .failure {
                            Color.secondary
                                .opacity(0.8)
                        }
                        .frame(width: 70, height: 105)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .subtleShadow()

                    VStack(alignment: .leading, spacing: 6) {
                        Text(downloadTask.item.displayTitle)
                            .foregroundStyle(.primary)
                            .fontWeight(.semibold)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        status
                            .font(.footnote)
                    }

                    Spacer(minLength: 0)
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
        }
    }
}
