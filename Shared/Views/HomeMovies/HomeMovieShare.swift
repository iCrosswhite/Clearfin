//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

#if os(iOS)
import FactoryKit
import JellyfinAPI
import SwiftUI
import UIKit

/// Fetches a home movie's original file so it can be handed to the share sheet
/// (Messages, AirDrop and so on). Messages can only send a file, not a link to
/// this server, which other people couldn't open anyway.
@MainActor
final class HomeMovieShare: ObservableObject {

    struct File: Identifiable {
        let id = UUID()
        let url: URL
    }

    @Published
    var file: File?
    @Published
    var progress: Double?
    @Published
    var failed = false

    private var task: URLSessionDownloadTask?
    private var observation: NSKeyValueObservation?

    /// Whether this user is allowed to take copies off the server.
    static var isAllowed: Bool {
        Container.shared.currentUserSession()?.user.data.policy?.enableContentDownloading == true
    }

    private static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("HomeMovieShare")

    func start(_ video: BaseItemDto) {
        guard task == nil,
              let userSession = Container.shared.currentUserSession(),
              let id = video.id,
              let url = userSession.client.url(with: Paths.getDownload(itemID: id), queryAPIKey: true)
        else { return }

        // The name is what the person receiving it sees.
        let original = video.path.map { URL(fileURLWithPath: $0) }
        let name = original?.lastPathComponent ?? "\(video.displayTitle).mov"
        let destination = Self.folder.appendingPathComponent(name)

        progress = 0
        failed = false

        let download = URLSession.shared.downloadTask(with: url) { [weak self] temporary, response, error in
            // The temporary file is gone once this closure returns.
            var saved = false
            if let temporary, (response as? HTTPURLResponse)?.statusCode == 200 {
                try? FileManager.default.removeItem(at: Self.folder)
                try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
                saved = (try? FileManager.default.moveItem(at: temporary, to: destination)) != nil
            }
            let cancelled = (error as? URLError)?.code == .cancelled

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.task = nil
                self.observation = nil
                self.progress = nil
                if saved {
                    self.file = File(url: destination)
                } else if !cancelled {
                    self.failed = true
                }
            }
        }

        observation = download.progress.observe(\.fractionCompleted) { [weak self] value, _ in
            let fraction = value.fractionCompleted
            Task { @MainActor [weak self] in
                if self?.task != nil {
                    self?.progress = fraction
                }
            }
        }

        task = download
        download.resume()
    }

    func cancel() {
        task?.cancel()
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: Self.folder)
    }
}

struct HomeMovieShareSheet: UIViewControllerRepresentable {

    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

extension View {

    /// The progress card, share sheet and error for `HomeMovieShare`.
    func homeMovieShare(_ share: HomeMovieShare) -> some View {
        overlay {
            if let progress = share.progress {
                VStack(spacing: 12) {
                    Text("Getting the video ready…")
                        .font(.headline)
                    ProgressView(value: progress)
                    Button("Cancel", role: .cancel) {
                        share.cancel()
                    }
                }
                .padding(20)
                .frame(maxWidth: 280)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .sheet(item: Binding(get: { share.file }, set: { share.file = $0 }), onDismiss: share.cleanUp) { file in
            HomeMovieShareSheet(url: file.url)
        }
        .alert("Couldn't get that video", isPresented: Binding(get: { share.failed }, set: { share.failed = $0 })) {
            Button("OK", role: .cancel) {}
        }
    }
}
#endif
