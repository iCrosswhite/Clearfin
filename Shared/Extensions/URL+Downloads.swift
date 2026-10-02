//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Foundation

extension URL {

    /// Where downloaded media lives.
    ///
    /// CORRECTION (2026-10): this used `URL.downloadsDirectory`, which on a
    /// real iPhone is a "Downloads" folder at the very top of the app's
    /// container — somewhere an app is not allowed to write. The Simulator
    /// allows it, so downloads saved fine there and then failed on-device
    /// with "you don't have permission to save the file" after the whole
    /// movie had already been fetched.
    ///
    /// Application Support is writable, isn't visible in the Files app, and
    /// is excluded from iCloud/device backups below: multi-gigabyte movies
    /// that can simply be downloaded again have no business in a backup.
    static var clearfinDownloads: URL {
        let folder = URL.applicationSupportDirectory.appendingPathComponent("Downloads", isDirectory: true)

        if !FileManager.default.fileExists(atPath: folder.path) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableFolder = folder
            try? mutableFolder.setResourceValues(values)
        }

        return folder
    }
}
