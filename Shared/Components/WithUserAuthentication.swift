//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

#if canImport(LocalAuthentication)
import LocalAuthentication
#endif

import SwiftUI

struct LocalUserAuthenticationAction {

    let action: (LocalUserAccessPolicy, String?) async throws -> EvaluatedLocalUserAccessPolicy

    func callAsFunction(
        policy: LocalUserAccessPolicy,
        reason: String?
    ) async throws -> EvaluatedLocalUserAccessPolicy {
        try await action(policy, reason)
    }
}

extension EnvironmentValues {

    @Entry
    var localUserAuthenticationAction: LocalUserAuthenticationAction? = nil
}

struct WithUserAuthentication<Content: View>: View {

    @State
    private var isPresentingLocalPin: Bool = false
    @State
    private var pin: String = ""
    @State
    private var pinContinuation: CheckedContinuation<String, Error>? = nil
    @State
    private var reason: String? = nil

    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    private func handlePinAuthentication() async throws -> String {
        isPresentingLocalPin = true

        return try await withCheckedThrowingContinuation { continuation in
            pinContinuation = continuation
        }
    }

    private func handleDeviceAuthentication(reason: String?) async throws {
        #if os(iOS)
        let context = LAContext()
        try context.canEvaluatePolicy(.deviceOwnerAuthentication)
        try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason ?? "")
        #else
        throw ErrorMessage(L10n.deviceAuthFailed)
        #endif
    }

    private func handleAuthentication(
        policy: LocalUserAccessPolicy,
        reason: String?
    ) async throws -> EvaluatedLocalUserAccessPolicy {
        self.reason = reason

        switch policy {
        case .none:
            return EmptyEvaluatedUserAccessPolicy()
        case .requireDeviceAuthentication:
            try await handleDeviceAuthentication(reason: reason)
            return EmptyEvaluatedUserAccessPolicy()
        case .requirePin:
            let pin = try await handlePinAuthentication()
            return PinEvaluatedUserAccessPolicy(pin: pin, pinHint: nil)
        }
    }

    var body: some View {
        content
            .environment(
                \.localUserAuthenticationAction,
                .init(action: handleAuthentication)
            )
            .alert(
                L10n.pin,
                isPresented: $isPresentingLocalPin,
                presenting: pinContinuation
            ) { continuation in

                // DECISION (2026-09): masked, not plain text.
                //
                // This was a `TextField`, so the PIN sat in clear text on a
                // television screen while being entered — in a living room,
                // in front of exactly the people it exists to keep out. A
                // password field nobody can read over your shoulder is the
                // entire point.
                SecureField(L10n.pin, text: $pin)
                    .keyboardType(.numberPad)

                // DECISION (2026-08): Done is never disabled.
                //
                // It used to carry `.disabled(4...30 ~= pin.count == false)`,
                // which caused two problems.
                //
                // The visible one: the alert is built while `pin` is still
                // empty, so Done was disabled at the moment focus was
                // assigned and tvOS handed focus to Cancel instead. Typing a
                // PIN re-enabled the button but did not move focus, so the
                // natural "type, press down, select" gesture cancelled the
                // sign-in. There is no tvOS API to nominate a default alert
                // button — `.keyboardShortcut(.defaultAction)` is iOS/macOS
                // only — so the fix is to stop disabling the button.
                //
                // The one the original author noted: SwiftUI dismisses the
                // alert on a disabled button anyway without running the
                // closure, which leaks the continuation.
                //
                // Length was never a security control — the PIN is validated
                // where it's actually checked, and a wrong or empty one comes
                // back through the same failure path as any other bad PIN,
                // re-prompting with `reason` set. Nothing is lost by letting
                // it through here.
                Button(L10n.done) {
                    continuation.resume(returning: pin)
                }

                Button(L10n.cancel, role: .cancel) {
                    continuation.resume(throwing: CancellationError())
                }
                .tint(.red)
            } message: { _ in
                if let reason {
                    Text(reason)
                }
            }
            .backport
            .onChange(of: isPresentingLocalPin) { _, newValue in
                guard !newValue else { return }
                pinContinuation = nil
                pin = ""
            }
    }
}
