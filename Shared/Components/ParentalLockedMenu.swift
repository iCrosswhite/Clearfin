//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI

/// A `Menu` that asks for an adult PIN before it will open.
///
/// DECISION (2026-09): the profile picker's Advanced menu is gated as a
/// whole rather than item by item.
///
/// That menu is reachable before anyone signs in, and it contains both
/// "Edit users" — which can delete an account outright or drop a user's PIN
/// requirement — and the sign-out settings that keep the Kids profile
/// contained. Gating individual rows left the obligation to remember the gate
/// every time something new is added to the menu, and that obligation gets
/// forgotten. Locking the entrance means anything added inside is protected
/// by default.
///
/// The cost is that harmless preferences in the same menu (layout, sort) are
/// behind the PIN too. That was accepted knowingly: a child unable to change
/// the poster layout is a far cheaper failure than a child able to delete the
/// parent account.
///
/// While locked this renders a plain `Button` rather than a `Menu`, because
/// a `Menu` opens on tap with no opportunity to intervene first. The unlock
/// lives in `@State`, so it lasts only as long as this screen.
struct ParentalLockedMenu<Label: View, Content: View>: View {

    @State
    private var isUnlocked = false
    @State
    private var isPresentingPin = false
    @State
    private var isPresentingIncorrectPin = false
    @State
    private var pin = ""

    private let content: () -> Content
    private let label: () -> Label

    init(
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder label: @escaping () -> Label
    ) {
        self.content = content
        self.label = label
    }

    /// Locked only once an adult PIN exists to check against — otherwise a
    /// fresh install would lock its owner out of the menu that creates the
    /// first user.
    private var isLocked: Bool {
        !isUnlocked && ParentalGate.isConfigured
    }

    var body: some View {
        Group {
            if isLocked {
                Button {
                    pin = ""
                    isPresentingPin = true
                } label: {
                    label()
                }
            } else {
                Menu {
                    content()
                } label: {
                    label()
                }
            }
        }
        .animation(.linear, value: isUnlocked)
        // Re-lock whenever the app leaves the foreground.
        //
        // `@State` alone was not enough. tvOS suspends rather than terminates,
        // so the profile picker — and this view with it — stays in memory
        // across a press of the TV button. `isUnlocked` survived, and coming
        // back to the app found the menu still open. That is the same
        // suspend-don't-terminate behaviour that made `signOutOnClose`
        // ineffective, showing up a second time in a different disguise.
        //
        // Resigning active would be stricter, but it also fires for
        // system alerts and control-centre overlays, which would drop the
        // unlock mid-task while an adult is still standing there.
        .onAppDidEnterBackground {
            isUnlocked = false
            isPresentingPin = false
            isPresentingIncorrectPin = false
            pin = ""
        }
        .alert(L10n.parentalLockEnterPin, isPresented: $isPresentingPin) {

            // Masked for the same reason as the sign-in PIN prompt: this is
            // entered on a TV, in front of the people it keeps out.
            SecureField(L10n.pin, text: $pin)
                .keyboardType(.numberPad)

            // Deliberately not disabled on PIN length: on tvOS a disabled
            // button can't take focus, so focus falls to Cancel and the
            // obvious next press dismisses the prompt. A wrong PIN simply
            // fails.
            Button(L10n.done) {
                if ParentalGate.verify(pin: pin) {
                    isUnlocked = true
                } else {
                    isPresentingIncorrectPin = true
                }

                pin = ""
            }

            Button(L10n.cancel, role: .cancel) {
                pin = ""
            }
        } message: {
            Text(L10n.parentalLockFooter)
        }
        .alert(
            L10n.parentalLockIncorrectPin,
            isPresented: $isPresentingIncorrectPin
        ) {
            Button(L10n.ok, role: .cancel) {}
        }
    }
}
