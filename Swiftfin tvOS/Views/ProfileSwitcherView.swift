//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import FactoryKit
import JellyfinAPI
import SwiftUI

/// A "who's watching"-style profile switcher for tvOS, presented as its
/// own full-screen modal (not a sidebar tab) so its avatar row owns focus
/// outright — nothing to escape left into. Reuses `SelectUserViewModel`
/// for the same PIN-validated switch `SelectUserView` performs, then
/// swaps the active session locally via `UserSessionManager.signIn(userID:)`.
struct ProfileSwitcherView: View {

    let server: ServerState

    @Environment(\.localUserAuthenticationAction)
    private var authenticationAction

    @EnvironmentObject
    private var tabCoordinator: TabCoordinator

    @Injected(\.currentUserSession)
    private var currentUserSession: UserSession?

    @Injected(\.userSessionManager)
    private var userSessionManager: UserSessionManager

    @Router
    private var router

    @State
    private var error: Error?

    @StateObject
    private var viewModel = SelectUserViewModel()

    private var users: [UserState] {
        guard let matchedServer = viewModel.servers.keys.first(where: { $0.id == server.id }) else {
            return []
        }

        return (viewModel.servers[matchedServer] ?? []).sorted(using: \.username)
    }

    /// Any user on this server with a PIN configured — used to gate
    /// adding a brand-new profile, since that's otherwise an easy way
    /// to route around a kid profile's restrictions entirely.
    private var pinProtectingUser: UserState? {
        users.first { $0.accessPolicy == .requirePin }
    }

    private func select(user: UserState) {
        guard user.id != currentUserSession?.user.id else { return }

        Task { @MainActor in
            do {
                guard let authenticationAction else { return }

                let evaluatedPolicy = try await authenticationAction(
                    policy: user.accessPolicy,
                    reason: user.accessPolicy.authenticateReason(user: user)
                )
                let pin = (evaluatedPolicy as? PinEvaluatedUserAccessPolicy)?.pin ?? ""

                await viewModel.signIn(user, pin: pin)
            } catch {
                await viewModel.error(error)
            }
        }
    }

    private func addProfile() {
        guard let guardian = pinProtectingUser else {
            router.route(to: .userSignIn(server: server))
            return
        }

        Task { @MainActor in
            do {
                guard let authenticationAction else { return }

                let evaluatedPolicy = try await authenticationAction(
                    policy: .requirePin,
                    reason: L10n.enterPinForUser(guardian.username)
                )
                let pin = (evaluatedPolicy as? PinEvaluatedUserAccessPolicy)?.pin ?? ""

                guard pin == guardian.pin else {
                    throw ErrorMessage(L10n.incorrectPinForUser(guardian.username))
                }

                router.route(to: .userSignIn(server: server))
            } catch is CancellationError {
                return
            } catch {
                UIDevice.feedback(.error)
                self.error = error
            }
        }
    }

    @ViewBuilder
    private func avatarButton(for user: UserState) -> some View {
        let isCurrent = user.id == currentUserSession?.user.id

        UserButton(
            user: user,
            server: server,
            showServer: false
        ) {
            select(user: user)
        } onDelete: {}
            .frame(width: 220)
            .opacity(isCurrent ? 1 : 0.85)
            .disabled(isCurrent)
    }

    @ViewBuilder
    private var addProfileButton: some View {
        Button(action: addProfile) {
            Circle()
                .fill(.thinMaterial)
                .frame(width: 220, height: 220)
                .overlay {
                    Image(systemName: "plus")
                        .font(.system(size: 50, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .hoverEffect(.highlight)

            Text("Add")
                .font(.headline)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .backport
        .buttonBorderShape(.circle)
    }

    var body: some View {
        VStack {
            Spacer()

            HStack(spacing: 60) {
                ForEach(users, id: \.id) { user in
                    avatarButton(for: user)
                }

                addProfileButton
            }
            .focusSection()
            .frame(maxWidth: .infinity)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onFirstAppear {
            viewModel.getServers()
        }
        .onReceive(viewModel.events) { event in
            switch event {
            case let .signedIn(user):
                Task { @MainActor in
                    do {
                        try await userSessionManager.signIn(userID: user.id)
                        UIDevice.feedback(.success)
                        router.dismiss()
                    } catch {
                        await viewModel.error(error)
                    }
                }
            }
        }
        .onReceive(viewModel.$error) { error in
            guard error != nil else { return }
            UIDevice.feedback(.error)
        }
        .errorMessage($viewModel.error)
        .errorMessage($error)
        .onDisappear {
            // This screen only exists as a launch-pad from the
            // "Switch Profile" tab, which otherwise shows nothing. If
            // this view goes away for ANY reason — successful switch,
            // or the user just backing out with the remote's Menu
            // button — leaving that tab selected strands them on a
            // blank screen with no way back in. Snap back to Home so
            // backing out always lands somewhere real.
            guard tabCoordinator.selectedTabID == "profile-switcher" else { return }
            tabCoordinator.selectedTabID = tabCoordinator.tabs.first?.item.id
        }
    }
}
