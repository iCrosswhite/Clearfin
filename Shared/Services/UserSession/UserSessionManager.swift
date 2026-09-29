//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Combine
import Defaults
import FactoryKit
import Foundation
import JellyfinAPI
import KeychainSwift
import Logging

extension Container {

    var userSessionManager: Factory<UserSessionManager> {
        self { UserSessionManager() }
            .singleton
    }

    var currentUserSession: Factory<UserSession?> {
        self { self.userSessionManager().currentSession }
            .cached
    }
}

final class UserSessionManager: ObservableObject {

    enum State: Equatable {
        case initial
        case signedOut
        case signedIn
    }

    enum SignOutReason {
        case backgroundTimeout
        case explicit
    }

    enum AuthenticationError: Error {
        case missingAuthenticationAction
    }

    @Injected(\.keychainService)
    private var keychain: KeychainSwift

    @Published
    private(set) var state: State = .initial

    @Published
    private(set) var currentSession: UserSession?

    @Published
    private(set) var pendingDeepLink: DeepLink?

    let routePublisher = PassthroughSubject<NavigationRoute, Never>()

    var cancellables = Set<AnyCancellable>()

    let logger = Logger.swiftfin()

    private(set) var mediaPlayerManager: MediaPlayerManager?

    @MainActor
    var hasActivePlayback: Bool {
        guard let mediaPlayerManager else { return false }
        return mediaPlayerManager.state != .stopped
    }

    init() {
        setupObservations()
    }

    @MainActor
    func start() async {
        guard state == .initial else { return }

        do {
            if Defaults[.signOutOnClose] {
                Defaults[.lastSignedInUserID] = .signedOut
            }

            try await updateCurrentSession(with: resolveStoredSession())
        } catch {
            logger.error(
                "Unable to restore launch session",
                metadata: ["error": .string(error.localizedDescription)]
            )

            await updateCurrentSession(with: nil)
        }
    }

    @MainActor
    private func refreshCurrentSession() async {
        do {
            try await updateCurrentSession(with: resolveStoredSession())
        } catch {
            logger.error(
                "Unable to refresh current user session",
                metadata: ["error": .string(error.localizedDescription)]
            )
            await updateCurrentSession(with: nil)
        }
    }

    @MainActor
    func signIn(userID: String) async throws {
        Defaults[.lastSignedInUserID] = .signedIn(userID: userID)
        // verifyAccessToken: false -- see resolveStoredSession's own comment.
        // The caller just wrote this user's keychain token synchronously
        // moments before calling us; re-verifying it here is what caused
        // fresh, legitimate sign-ins to intermittently fail on-device.
        try await updateCurrentSession(with: resolveStoredSession(verifyAccessToken: false))

        Task {
            await refreshServerInformationIfNeeded(reason: .explicitSignIn)
        }
    }

    @MainActor
    func signOut(reason: SignOutReason) async {
        guard currentSession != nil else { return }

        Defaults[.lastSignedInUserID] = .signedOut
        await refreshCurrentSession()

        logger.info(
            "Signed out current user",
            metadata: ["reason": .string(String(describing: reason))]
        )
    }

    @MainActor
    private func stopActivePlayback() async {
        await mediaPlayerManager?.stop()
        self.mediaPlayerManager = nil
    }

    @MainActor
    func scheduleServerConnectionResolution() {
        currentSession?.serverConnectionManager.scheduleConnectionResolution()
    }

    @MainActor
    func handleOpenURL(
        _ url: URL,
        authenticationAction: LocalUserAuthenticationAction
    ) async {
        guard let deepLink = DeepLink(url) else { return }

        do {
            let deepLinkSession = try session(for: deepLink)
            let currentSession = currentSession
            let isSameUserSession = currentSession?.server.id == deepLinkSession.server.id && currentSession?.user.id == deepLinkSession
                .user.id

            if !isSameUserSession {
                try await authenticate(
                    user: deepLinkSession.user,
                    authenticationAction: authenticationAction
                )

                if hasActivePlayback {
                    await stopActivePlayback()
                }

                try await signIn(userID: deepLinkSession.user.id)
            }

            pendingDeepLink = deepLink
        } catch {
            logger.error(
                "Failed to process deep link",
                metadata: ["error": .string(error.localizedDescription)]
            )
        }
    }

    @MainActor
    func consumePendingDeepLink() -> DeepLink? {
        defer {
            pendingDeepLink = nil
        }

        return pendingDeepLink
    }

    @MainActor
    func appDidEnterBackground() {
        Defaults[.backgroundTimeStamp] = Date.now
    }

    @MainActor
    func appWillEnterForeground() async {
        await refreshCurrentSession()

        Task {
            await refreshServerInformationIfNeeded(reason: .stale)
        }

        guard currentSession != nil else { return }
        guard Defaults[.signOutOnBackground] else { return }

        // CORRECTION (2026-09): this used to also `guard !hasActivePlayback
        // else { return }` here, skipping the background-timeout sign-out
        // whenever a MediaPlayerManager was resident and not `.stopped`.
        // That was meant to avoid tearing playback out from under someone
        // who backgrounded mid-video, but tvOS *suspends* rather than
        // terminates (see BackgroundSignOutInterval's own DECISION comment),
        // so the player object survives backgrounding untouched — meaning
        // once any video had been opened, this guard suppressed the sign-out
        // permanently, independent of the configured interval, even
        // `.immediately`. A profile left on the video player screen was
        // therefore never re-locked: reopening Clearfin any time later
        // dropped you straight back into that account with full navigation,
        // no PIN. That silently defeated the Kids-profile boundary this
        // whole mechanism exists to enforce, so the exception is gone —
        // losing a few seconds of an in-progress video to a forced re-lock
        // is an acceptable cost next to leaving an adult account open
        // indefinitely.
        let backgroundedInterval = Date.now.timeIntervalSince(Defaults[.backgroundTimeStamp])
        if backgroundedInterval > Defaults[.backgroundSignOutInterval] {
            await signOut(reason: .backgroundTimeout)
        }
    }

    private enum ServerInformationRefreshReason {
        case explicitSignIn
        case stale
    }

    private func session(for deepLink: DeepLink) throws -> (server: ServerState, user: UserState) {
        guard let server = StoredValues[.Server.servers].first(where: { $0.id == deepLink.serverID }) else {
            throw DeepLinkError.missingServer(deepLink.serverID)
        }

        guard let user = StoredValues[.User.users].first(where: { $0.id == deepLink.userID && $0.serverID == server.id }) else {
            throw DeepLinkError.missingUser(deepLink.userID)
        }

        return (server, user)
    }

    private func authenticate(
        user: UserState,
        authenticationAction: LocalUserAuthenticationAction
    ) async throws {
        guard user.accessPolicy != .none else { return }

        let evaluatedPolicy = try await authenticationAction(
            policy: user.accessPolicy,
            reason: user.accessPolicy.authenticateReason(user: user)
        )

        guard let pinPolicy = evaluatedPolicy as? PinEvaluatedUserAccessPolicy else { return }

        if let storedPin = keychain.get("\(user.id)-pin") {
            guard pinPolicy.pin == storedPin else {
                throw ErrorMessage(L10n.incorrectPinForUser(user.username))
            }
        }
    }

    @MainActor
    private func refreshServerInformationIfNeeded(reason: ServerInformationRefreshReason) async {
        guard let currentSession else { return }

        switch reason {
        case .explicitSignIn:
            break
        case .stale:
            guard Defaults[.lastServerInformationRefreshDate].isStale(with: .hours(24)) else { return }
        }

        do {
            try await currentSession.server.updateServerInfo()
            try await currentSession.user.updateUserData(server: currentSession.server)

            Defaults[.lastServerInformationRefreshDate] = Date.now
        } catch {
            logger.error(
                "Unable to refresh server and user information",
                metadata: ["error": .string(error.localizedDescription)]
            )
        }
    }

    private func setupObservations() {
        Notifications[.applicationDidEnterBackground]
            .publisher
            .sink { [weak self] in
                Task { @MainActor in
                    self?.appDidEnterBackground()
                }
            }
            .store(in: &cancellables)

        Notifications[.applicationWillEnterForeground]
            .publisher
            .sink { [weak self] in
                Task { @MainActor in
                    await self?.appWillEnterForeground()
                }
            }
            .store(in: &cancellables)

        Container.shared.mediaPlayerManagerPublisher()
            .sink { [weak self] manager in
                Task { @MainActor in
                    self?.mediaPlayerManager = manager
                }
            }
            .store(in: &cancellables)

        observeSocketCommands()
    }

    @MainActor
    private func updateCurrentSession(with newSession: UserSession?) async {
        let previousSession = currentSession

        previousSession?.willStop()
        await newSession?.willStart()

        currentSession = newSession
        Container.shared.currentUserSession.reset()

        if previousSession?.server.id != newSession?.server.id || previousSession?.user.id != newSession?.user.id {
            Container.shared.mediaPlayerManager.reset()
        }

        if newSession == nil {
            state = .signedOut
        } else {
            state = .signedIn
        }

        newSession?.didStart()
    }

    /// - Parameter verifyAccessToken: whether to require a matching keychain
    ///   entry for the resolved user. `true` for every call except the one
    ///   from `signIn(userID:)` — see that guard's own comment for why.
    private func resolveStoredSession(verifyAccessToken: Bool = true) throws -> UserSession? {
        guard case let .signedIn(userId) = Defaults[.lastSignedInUserID] else { return nil }

        guard let user = StoredValues[.User.users].first(where: { $0.id == userId }) else {
            Defaults[.lastSignedInUserID] = .signedOut
            throw UserSessionError.invalidStoredSession(userID: userId)
        }

        guard let server = StoredValues[.Server.servers].first(where: { $0.id == user.serverID }) else {
            Defaults[.lastSignedInUserID] = .signedOut
            throw UserSessionError.invalidStoredSession(userID: userId)
        }

        // DECISION (2026-09): a stored user record with no matching keychain
        // access token used to reach `UserState.accessToken`'s getter, which
        // hit `assertionFailure` — a hard crash in every Debug build (which
        // is what both platforms run day to day) the moment someone tapped
        // that profile. The two can drift apart independently — the keychain
        // is scoped to the app's code-signing identity while the CoreStore
        // user record isn't, so a reinstall, a provisioning change, or a
        // partial iCloud Keychain sync can leave a user record pointing at a
        // token that no longer exists. Treating that combination the same
        // as a missing user or missing server — an invalid stored session —
        // means it's caught here, before anything tries to use the token,
        // and resolves to "please sign in again" instead of a crash.
        //
        // CORRECTION (2026-09): that check is skipped (`verifyAccessToken:
        // false`) right after a fresh sign-in, because it turned itself into
        // a *new* way to fail signing in at all. `signIn(userID:)` runs this
        // immediately after `UserSignInViewModel` has just written the token
        // to this exact keychain entry moments earlier in the same call
        // chain — on a real device (never reproduced in the simulator,
        // which backs Keychain with a plain plist and no real access-control
        // round trip) that write and this read raced often enough to throw
        // "invalid session" on an entirely legitimate, freshly-authenticated
        // sign-in. The corruption this check exists to catch is drift
        // between *separate* app runs (a reinstall, a provisioning change) —
        // that's what `start()` and `refreshCurrentSession()` still verify
        // in full, on launch and on every return to foreground. Trusting a
        // write this same call chain just performed is not the same risk.
        guard !verifyAccessToken || keychain.get("\(user.id)-accessToken") != nil else {
            Defaults[.lastSignedInUserID] = .signedOut
            throw UserSessionError.invalidStoredSession(userID: userId)
        }

        return .init(
            server: server,
            user: user
        )
    }
}
