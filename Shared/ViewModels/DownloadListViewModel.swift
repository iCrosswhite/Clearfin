//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Combine
import FactoryKit
import SwiftUI

class DownloadListViewModel: ViewModel {

    @Injected(\.downloadManager)
    private var downloadManager

    @Published
    var items: [DownloadTask] = []

    private var managerObserver: AnyCancellable?

    override init() {
        super.init()

        refresh()

        // Picks up downloads starting and being cancelled. Progress of each
        // individual download is observed by its row, not here.
        managerObserver = downloadManager.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
    }

    func delete(_ task: DownloadTask) {
        downloadManager.delete(task: task)
        refresh()
    }

    // The Downloads tab stays mounted, so the list is re-read each time it
    // appears rather than only at init.
    func refresh() {
        // In-progress and just-finished tasks first (they carry live
        // state), then anything stored on disk from earlier.
        let active = downloadManager.downloads
        let activeIDs = Set(active.map(\.id))
        let stored = downloadManager.downloadedItems().filter { !activeIDs.contains($0.id) }

        items = active + stored
    }
}
