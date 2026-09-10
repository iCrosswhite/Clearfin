//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

struct PosterIndicator: OptionSet, Storable {

    let rawValue: Int

    static let favorited = Self(rawValue: 1 << 0)
    static let played = Self(rawValue: 1 << 1)
    static let progress = Self(rawValue: 1 << 2)
    static let unplayed = Self(rawValue: 1 << 3)

    static var all: Self {
        [.favorited, .played, .progress, .unplayed]
    }

    /// Clearfin's default set.
    ///
    /// DECISION (2026-08): watched/unwatched badges are off. A large
    /// checkmark stamped on every seen poster is visual noise on a family
    /// library where most things have been watched — it tells you something
    /// you rarely need while covering part of the artwork.
    ///
    /// `progress` stays because a part-watched bar answers a question you
    /// actually have ("where was I?"), and `favorited` stays because it
    /// reflects a deliberate choice rather than automatic bookkeeping.
    ///
    /// Still user-configurable — this only changes what a fresh install
    /// starts with.
    static var clearfinDefault: Self {
        [.favorited, .progress]
    }
}
