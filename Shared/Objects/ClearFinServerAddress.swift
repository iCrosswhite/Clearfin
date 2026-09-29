//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Foundation

/// A named address for the ClearFin companion server (the Flask app on the
/// Raspberry Pi), e.g. "Home" for the LAN address and "Away" for a Tailscale
/// address reachable while off the home network.
///
/// DECISION (2026-09): `ClearFinService.baseURLString` used to be a single
/// hardcoded LAN IP with a `TODO` next to it. That broke the moment the
/// household needed to reach the Pi from outside the LAN (see the Tailscale
/// conversation this replaces) — there was nowhere to put a second address,
/// let alone remember which one was which. A named list, rather than a
/// single configurable string, is deliberate: "Home" vs "Away" is something
/// a person picks by eye in Settings, not something the app can infer, and
/// a bare text field with no label is exactly how the household ends up
/// with a stale, unlabeled IP nobody recognizes six months from now.
struct ClearFinServerAddress: Identifiable, Hashable, Storable {

    let id: UUID
    var name: String
    var urlString: String

    init(id: UUID = UUID(), name: String, urlString: String) {
        self.id = id
        self.name = name
        self.urlString = urlString
    }
}
