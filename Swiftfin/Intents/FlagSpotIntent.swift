//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import AppIntents

/// "Flag spot": marks the place a TV is at right now, to come back to on the
/// web page. Runs without opening the app, so it can sit on the Lock Screen
/// (Controls → Shortcut), the Action button or Control Center.
///
/// DECISION (2026-12): the server works out what is playing and how far in,
/// so this needs nothing from the phone's sign-in (which the keychain keeps
/// locked while the phone is) and no unlock.
struct FlagSpotIntent: AppIntent {

    static let title: LocalizedStringResource = "Flag Spot"
    static let description = IntentDescription("Flags the spot the TV is at right now, to review on the Clearfin web page.")
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        await .result(dialog: IntentDialog(stringLiteral: ClearFinService.flagNow()))
    }
}

struct ClearfinShortcuts: AppShortcutsProvider {

    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: FlagSpotIntent(),
            phrases: ["Flag this spot in \(.applicationName)", "Flag the spot in \(.applicationName)"],
            shortTitle: "Flag Spot",
            systemImageName: "flag.fill"
        )
    }
}
