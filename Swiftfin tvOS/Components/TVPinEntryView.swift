//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI

/// Full-screen PIN entry for Apple TV.
///
/// The dots are drawn here from the digits typed, so they always match what
/// has been entered whether the PIN comes from the iPhone Remote keyboard or
/// the number pad below.
///
/// DECISION (2026-10): follows Apple's tvOS keyboard guidance — a hidden
/// `UITextField` is made first responder as soon as the screen appears, which
/// brings the keyboard up by itself (so the iPhone Remote keyboard connects
/// right away, with no hunting for a field first). It is a secure field, so
/// the system's own keyboard screen masks what's typed rather than showing the
/// PIN in clear on the television.
struct TVPinEntryView: View {

    let reason: String?
    @Binding
    var pin: String
    let onDone: () -> Void
    let onCancel: () -> Void

    private enum Focus: Hashable {
        case key(String)
        case done
        case cancel
    }

    @FocusState
    private var focus: Focus?

    private let rows = [["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"], ["⌫", "0", ""]]

    private var dotCount: Int {
        max(4, pin.count)
    }

    var body: some View {
        VStack(spacing: 36) {
            Text(L10n.pin)
                .font(.title2)
                .fontWeight(.semibold)

            if let reason {
                Text(reason)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            ZStack {
                HStack(spacing: 26) {
                    ForEach(0 ..< dotCount, id: \.self) { index in
                        Circle()
                            .strokeBorder(.secondary, lineWidth: 3)
                            .background(Circle().fill(index < pin.count ? Color.primary : .clear))
                            .frame(width: 34, height: 34)
                    }
                }
                .animation(.easeOut(duration: 0.12), value: pin.count)

                // Receives typing (and brings the keyboard up). Invisible: the
                // dots above are the only thing this screen draws.
                PinTextField(text: $pin, onReturn: submitFromKeyboard)
                    .frame(width: 60, height: 60)
                    .opacity(0.02)
                    .allowsHitTesting(false)
            }
            .frame(height: 70)

            VStack(spacing: 14) {
                ForEach(rows, id: \.self) { row in
                    HStack(spacing: 14) {
                        ForEach(row, id: \.self) { key in
                            if key.isEmpty {
                                Color.clear.frame(width: 120, height: 70)
                            } else {
                                Button {
                                    press(key)
                                } label: {
                                    Text(key)
                                        .font(.title3)
                                        .frame(width: 120, height: 70)
                                }
                                .focused($focus, equals: .key(key))
                            }
                        }
                    }
                }
            }

            HStack(spacing: 30) {
                Button(L10n.cancel, role: .cancel, action: onCancel)
                    .focused($focus, equals: .cancel)
                Button(L10n.done, action: onDone)
                    .focused($focus, equals: .done)
            }
        }
        .padding(60)
        // A full-screen cover is see-through on tvOS unless told otherwise;
        // without this the profile picker showed through behind the PIN.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .onAppear { focus = .key("5") }
    }

    /// Confirming on the keyboard (its Done/return) is the same as pressing
    /// Done here — the PIN is already complete, so don't make the user find
    /// the button on a second screen. Dismissing the keyboard with Menu does
    /// not come through here, and leaves the number pad for a second try.
    private func submitFromKeyboard() {
        if !pin.isEmpty {
            onDone()
        }
    }

    private func press(_ key: String) {
        if key == "⌫" {
            if !pin.isEmpty {
                pin.removeLast()
            }
        } else if pin.count < 30 {
            pin.append(key)
        }
    }
}

/// A hidden, secure, numeric `UITextField` that becomes first responder on
/// appearing. Kept to digits only.
private struct PinTextField: UIViewRepresentable {

    @Binding
    var text: String
    let onReturn: () -> Void

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.isSecureTextEntry = true
        field.keyboardType = .numberPad
        field.clearsOnBeginEditing = false
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.editingChanged(_:)), for: .editingChanged)

        // The view has to be in a window before it can take first responder.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            field.becomeFirstResponder()
        }
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        // The number pad edits `text` too; keep the field in step with it.
        if field.text != text {
            field.text = text
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, onReturn: onReturn)
    }

    final class Coordinator: NSObject, UITextFieldDelegate {

        @Binding
        var text: String
        let onReturn: () -> Void

        init(text: Binding<String>, onReturn: @escaping () -> Void) {
            _text = text
            self.onReturn = onReturn
        }

        func textFieldShouldReturn(_ field: UITextField) -> Bool {
            field.resignFirstResponder()
            DispatchQueue.main.async { self.onReturn() }
            return true
        }

        @objc
        func editingChanged(_ field: UITextField) {
            let digits = (field.text ?? "").filter(\.isNumber)
            if digits != field.text {
                field.text = digits
            }
            if digits != text {
                text = digits
            }
        }
    }
}
