//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI

extension EnvironmentValues {

    /// How far ahead the player has already downloaded, as a fraction (0...1)
    /// of the movie's length. Set around the playback slider so it can draw
    /// the buffered stretch behind the played part; nil draws nothing.
    @Entry var playbackBufferedProgress: Double?
}
