//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import CollectionVGrid
import Defaults
import FactoryKit
import JellyfinAPI
import SwiftUI

struct UserSignInView: View {

    private enum Field: Hashable {
        case username
        case password
    }

    @Environment(\.localUserAuthenticationAction)
    private var authenticationAction

    @Injected(\.userSessionManager)
    private var userSessionManager: UserSessionManager

    @FocusState
    private var focusedTextField: Field?

    @Router
    private var router

    @State
    private var accessPolicy: LocalUserAccessPolicy = .none
    @State
    private var existingUser: UserSignInViewModel.UserStateDataPair? = nil
    @State
    private var isPresentingExistingUser: Bool = false
    @State
    private var password: String = ""
    @State
    private var pinHint: String = ""
    @State
    private var username: String = ""

    @StateObject
    private var viewModel: UserSignInViewModel

    init(server: ServerState) {
        self._viewModel = StateObject(wrappedValue: UserSignInViewModel(server: server))
    }

    private func handleEvent(_ event: UserSignInViewModel._Event) {
        switch event {
        case let .connected(user):
            guard let authenticationAction else { return }

            viewModel.save(
                user: user,
                authenticationAction: (
                    authenticationAction,
                    accessPolicy,
                    accessPolicy.createReason(
                        user: user.state.state
                    )
                ),
                evaluatedPolicyMap: .init(action: processEvaluatedPolicy)
            )
        case let .existingUser(existingUser):
            self.existingUser = existingUser
            self.isPresentingExistingUser = true
        case let .saved(user):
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

    private func processEvaluatedPolicy(
        _ evaluatedPolicy: any EvaluatedLocalUserAccessPolicy
    ) -> any EvaluatedLocalUserAccessPolicy {
        if let pinPolicy = evaluatedPolicy as? PinEvaluatedUserAccessPolicy {
            return PinEvaluatedUserAccessPolicy(
                pin: pinPolicy.pin,
                pinHint: pinHint
            )
        }

        return evaluatedPolicy
    }

    @ViewBuilder
    private func disclaimerText(_ disclaimer: String) -> some View {
        if let attributedString = try? AttributedString(
            markdown: disclaimer,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            Text(attributedString)
        } else {
            Text(disclaimer)
        }
    }

    // MARK: - Sign In Section

    @ViewBuilder
    private var signInSection: some View {
        Section {
            TextField(L10n.username, text: $username)
                .autocorrectionDisabled()
                .textContentType(.username)
                .textInputAutocapitalization(.never)
                .focused($focusedTextField, equals: .username)
                .onSubmit {
                    focusedTextField = .password
                }

            SecureField(
                L10n.password,
                text: $password,
                maskToggle: .enabled
            ) {
                focusedTextField = nil

                viewModel.signIn(
                    username: username,
                    password: password
                )
            }
            .autocorrectionDisabled()
            .textContentType(.password)
            .textInputAutocapitalization(.never)
            .focused($focusedTextField, equals: .password)
        } header: {
            Text(L10n.signInToServer(viewModel.server.name))
        } footer: {
            switch accessPolicy {
            case .requireDeviceAuthentication:
                Label(L10n.userDeviceAuthRequiredDescription, systemImage: "exclamationmark.circle.fill")
                    .labelStyle(.sectionFooterWithImage(imageStyle: .orange))
            case .requirePin:
                Label(L10n.userPinRequiredDescription, systemImage: "exclamationmark.circle.fill")
                    .labelStyle(.sectionFooterWithImage(imageStyle: .orange))
            case .none:
                EmptyView()
            }
        }

        if case .signingIn = viewModel.state {
            Button(role: .cancel) {
                viewModel.cancel()
            } label: {
                Text(L10n.cancel)
                    .frame(maxWidth: .infinity)
            }
            .listRowInsets(.zero)
            .listRowBackground(Color.clear)
            .fontWeight(.semibold)
            .backport
            .buttonStyle(.glassProminent.shadow(false))
            #if os(iOS)
                .controlSize(.large)
            #endif
            #if os(iOS)
            .listRowSeparator(.hidden)
            #endif
            .frame(maxHeight: 75)
        } else {
            Button {
                guard !username.isEmpty else { return }
                viewModel.signIn(
                    username: username,
                    password: password
                )
            } label: {
                Text(L10n.signIn)
                    .frame(maxWidth: .infinity)
            }
            .listRowInsets(.zero)
            .listRowBackground(Color.clear)
            .fontWeight(.semibold)
            .backport
            .buttonStyle(.glassProminent.shadow(false))
            // CORRECTION (2026-09): see ConnectToServerView -- `.clearfinAccent`
            // is a near-white highlight token, not a self-contained button
            // fill, so this needs an explicit contrasting foreground or the
            // label vanishes into the glass fill in Dark Mode. That alone
            // fixed the enabled look, but plain `.disabled(username.isEmpty)`
            // brought the same white-on-white bug straight back for the
            // empty-username state -- native `.glassProminent` discards any
            // custom tint/foreground once dimmed by `.disabled()`, full stop.
            // Swapping the tint itself when not ready, instead of disabling,
            // keeps the label legible in both states.
            .tint(username.isEmpty ? Color(white: 0.35) : .clearfinAccent)
            .foregroundStyle(username.isEmpty ? .white : Color.clearfinAccent.overlayColor)
            #if os(iOS)
                .controlSize(.large)
                .listRowSeparator(.hidden)
            #endif
                .frame(maxHeight: 75)
                .animation(.easeOut(duration: 0.15), value: username.isEmpty)
        }

        if viewModel.isQuickConnectEnabled {
            Section {
                Button {
                    guard viewModel.state != .signingIn else { return }
                    router.route(
                        to: .quickConnect(
                            client: viewModel.server.client
                        ) { secret in
                            await viewModel.signInQuickConnect(secret: secret)
                        }
                    )
                } label: {
                    Text(L10n.quickConnect)
                        .frame(maxWidth: .infinity)
                }
                .listRowInsets(.zero)
                .listRowBackground(Color.clear)
                .fontWeight(.semibold)
                .backport
                .buttonStyle(.glassProminent.shadow(false))
                // CORRECTION (2026-09): see the Sign In button above --
                // `.disabled()` on native `.glassProminent` discards any
                // custom tint/foreground, so swap the tint itself instead.
                .tint(viewModel.state == .signingIn ? Color(white: 0.35) : .clearfinAccent)
                .foregroundStyle(viewModel.state == .signingIn ? .white : Color.clearfinAccent.overlayColor)
                #if os(iOS)
                    .controlSize(.large)
                #endif
                #if os(iOS)
                .listRowSeparator(.hidden)
                #endif
                .animation(.easeOut(duration: 0.15), value: viewModel.state == .signingIn)
            }
        }

        // DECISION (2026-09): tvOS gets its own access-policy picker here.
        //
        // On iOS the policy is set from a Security button in the navigation
        // bar, which routes to `LocalUserAccessPolicyView` — a view compiled
        // `#if os(iOS)` only. tvOS therefore had no way to set a policy while
        // adding an account, so every account created on the Apple TV was
        // saved with the `.none` default and no PIN, silently. For an app
        // whose whole job is keeping a child out of the adult profile, that
        // failed open and said nothing.
        //
        // Only the policy needs choosing here; the PIN itself is captured at
        // save time, when `UserSignInViewModel._save` calls the
        // authentication action with `createReason`. Setting `.requirePin` is
        // enough to trigger that prompt.
        //
        // `.requireDeviceAuthentication` is excluded because tvOS has no
        // device authentication — `handleDeviceAuthentication` throws
        // outright there, so offering it would only produce a dead end.
        #if os(tvOS)
        // Laid out for the tvOS sign-in's plain VStack rather than a Form:
        // `ListRowMenu` fills whatever height it is given, so it needs the
        // same 75pt cap the sign-in buttons above use.
        VStack(alignment: .leading, spacing: 10) {
            ListRowMenu(
                L10n.security,
                subtitle: Text(accessPolicy.displayTitle)
            ) {
                Picker(L10n.security, selection: $accessPolicy) {
                    ForEach(
                        [LocalUserAccessPolicy.none, .requirePin],
                        id: \.hashValue
                    ) { policy in
                        Text(policy.displayTitle)
                            .tag(policy)
                    }
                }
            }
            .frame(maxHeight: 75)

            if accessPolicy == .none {
                Label(L10n.signInNoPinWarning, systemImage: "lock.open.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        }
        .animation(.linear, value: accessPolicy)
        #endif

        if let disclaimer = viewModel.serverDisclaimer {
            Section(L10n.disclaimer) {
                disclaimerText(disclaimer)
                    .font(.callout)
            }
        }
    }

    // MARK: - Public Users Section

    @ViewBuilder
    private var publicUsersSection: some View {
        Section(L10n.publicUsers) {
            if viewModel.publicUsers.isEmpty {
                Text(L10n.noPublicUsers)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                #if os(iOS)
                ForEach(viewModel.publicUsers) { user in
                    ChevronButton {
                        username = user.name ?? ""
                        password = ""
                        focusedTextField = .password
                    } label: {
                        HStack {
                            UserProfileImage(
                                userID: user.id,
                                source: user.profileImageSource(
                                    client: viewModel.server.client,
                                    maxWidth: 50
                                )
                            )
                            .frame(width: 50, height: 50)

                            Text(user.name ?? .emptyDash)
                                .fontWeight(.semibold)
                                .lineLimit(1)
                        }
                    }
                }
                #else
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible()), count: 4),
                    spacing: 30
                ) {
                    ForEach(viewModel.publicUsers) { user in
                        UserButton(
                            user: user,
                            client: viewModel.server.client
                        ) {
                            username = user.name ?? ""
                            password = ""
                            focusedTextField = .password
                        }
                        .environment(\.isOverComplexContent, true)
                    }
                }
                #endif
            }
        }
        .disabled(viewModel.state == .signingIn)
    }

    @ViewBuilder
    private var contentView: some View {
        #if os(iOS)
        List {
            signInSection
            publicUsersSection
        }
        .backport
        .toolbarTitleDisplayMode(.inline)
        .navigationBarCloseButton(disabled: viewModel.state == .signingIn) {
            router.dismiss()
        }
        .topBarTrailing {
            if viewModel.state == .signingIn || viewModel.background.is(.gettingPublicData) {
                ProgressView()
            }

            Button(L10n.security, systemImage: "gearshape.fill") {
                router.route(
                    to: .userSecurity(
                        pinHint: $pinHint,
                        accessPolicy: $accessPolicy
                    )
                )
            }
        }
        #else
        SplitLoginWindowView(
            isLoading: viewModel.state == .signingIn,
            backgroundImageSource: viewModel.server.splashScreenImageSource
        ) {
            signInSection
        } trailingContentView: {
            publicUsersSection
        }
        #endif
    }

    // MARK: - Body

    var body: some View {
        contentView
            .navigationTitle(L10n.signIn.localizedCapitalized)
            .interactiveDismissDisabled(viewModel.state == .signingIn)
            .onReceive(viewModel.events, perform: handleEvent)
            .onFirstAppear {
                focusedTextField = .username
                viewModel.getPublicData()
            }
            .alert(
                L10n.duplicateUser,
                isPresented: $isPresentingExistingUser,
                presenting: existingUser
            ) { existingUser in

                let userState = existingUser.state.state
                let existingUserAccessPolicy = userState.accessPolicy

                Button(L10n.signIn) {
                    viewModel.saveExisting(
                        user: existingUser,
                        replaceForAccessToken: false,
                        authenticationAction: (
                            authenticationAction!,
                            existingUserAccessPolicy,
                            existingUserAccessPolicy.authenticateReason(
                                user: userState
                            )
                        ),
                        evaluatedPolicyMap: .init(action: processEvaluatedPolicy)
                    )
                }

                Button(L10n.replace) {
                    viewModel.saveExisting(
                        user: existingUser,
                        replaceForAccessToken: true,
                        authenticationAction: (
                            authenticationAction!,
                            existingUserAccessPolicy,
                            existingUserAccessPolicy.authenticateReason(
                                user: userState
                            )
                        ),
                        evaluatedPolicyMap: .init(action: processEvaluatedPolicy)
                    )
                }

                Button(L10n.dismiss, role: .cancel) {}
            } message: { existingUser in
                Text(L10n.duplicateUserSaved(existingUser.state.state.username))
            }
            .errorMessage($viewModel.error)
    }
}
