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
/// The dots are drawn here from the digits typed, never by a system password
/// field, so they always match what's been entered whether the PIN comes from
/// the Siri Remote's number pad (below) or the iPhone Remote keyboard (the
/// text field, which is kept transparent so only our dots show).
struct TVPinEntryView: View {

    let reason: String?
    @Binding
    var pin: String
    let onDone: () -> Void
    let onCancel: () -> Void

    private enum Focus: Hashable {
        case field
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

                // Receives typing from the iPhone Remote keyboard. Transparent:
                // the dots above are the only thing drawn.
                TextField("", text: $pin)
                    .keyboardType(.numberPad)
                    .foregroundStyle(.clear)
                    .tint(.clear)
                    .focused($focus, equals: .field)
                    .opacity(0.02)
                    .frame(maxWidth: 520)
                    .onChange(of: pin) { _, newValue in
                        let digits = newValue.filter(\.isNumber)
                        if digits != newValue {
                            pin = digits
                        }
                    }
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
        .onAppear { focus = .key("5") }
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
