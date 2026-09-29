//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Defaults
import SwiftUI

/// Lets the household name and switch between saved ClearFin server
/// addresses (see `ClearFinServerAddress`) — e.g. "Home" for the LAN and
/// "Away" for a Tailscale address — instead of `ClearFinService` pointing at
/// a single hardcoded IP.
struct ClearFinServerSettingsView: View {

    @Default(.clearFinServerAddresses)
    private var addresses

    @Default(.selectedClearFinServerAddressID)
    private var selectedID

    @State
    private var isAddingAddress = false

    var body: some View {
        List {
            Section {
                if addresses.isEmpty {
                    Text(L10n.none)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(addresses) { address in
                        addressRow(address)
                    }
                }
            } footer: {
                Text(L10n.clearFinServerFooter)
            }

            Section {
                Button {
                    isAddingAddress = true
                } label: {
                    Label(L10n.add, systemImage: "plus")
                }
            }
        }
        .navigationTitle(L10n.clearFinServer)
        .sheet(isPresented: $isAddingAddress) {
            AddAddressView { newAddress in
                addresses.append(newAddress)

                if selectedID == nil {
                    selectedID = newAddress.id
                }
            }
        }
    }

    private func addressRow(_ address: ClearFinServerAddress) -> some View {
        Button {
            selectedID = address.id
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(address.name)
                        .fontWeight(.semibold)
                    Text(address.urlString)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if address.id == selectedID {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.primary, .secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        #if os(iOS)
            .swipeActions(edge: .trailing) {
                deleteButton(for: address)
            }
        #endif
            .contextMenu {
                    deleteButton(for: address)
                }
    }

    private func deleteButton(for address: ClearFinServerAddress) -> some View {
        Button(role: .destructive) {
            delete(address)
        } label: {
            Label(L10n.delete, systemImage: "trash")
        }
    }

    private func delete(_ address: ClearFinServerAddress) {
        addresses.removeAll { $0.id == address.id }

        // DECISION (2026-09): deleting the currently-selected address must
        // not silently leave `selectedID` pointing at nothing — that would
        // make `ClearFinService.baseURLString` fall back to whatever
        // `addresses.first` happens to be, invisibly, with no indication in
        // this screen of which address is actually now in effect. Falling
        // back explicitly to the new first address (or nil if the list is
        // now empty) keeps the checkmark in this UI honest.
        if selectedID == address.id {
            selectedID = addresses.first?.id
        }
    }
}

private struct AddAddressView: View {

    @Environment(\.dismiss)
    private var dismiss

    @State
    private var name = ""
    @State
    private var urlString = ""

    let onAdd: (ClearFinServerAddress) -> Void

    private var isSaveDisabled: Bool {
        name.trimmingCharacters(in: .whitespaces).isEmpty ||
            urlString.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField(L10n.name, text: $name)
                #if os(iOS)
                    .textInputAutocapitalization(.words)
                #endif

                TextField(L10n.url, text: $urlString)
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                #endif
                    .disableAutocorrection(true)
            }
            .navigationTitle(L10n.add)
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(L10n.cancel) {
                            dismiss()
                        }
                    }

                    ToolbarItem(placement: .confirmationAction) {
                        Button(L10n.save) {
                            onAdd(
                                ClearFinServerAddress(
                                    name: name.trimmingCharacters(in: .whitespaces),
                                    urlString: urlString.trimmingCharacters(in: .whitespaces)
                                )
                            )
                            dismiss()
                        }
                        .disabled(isSaveDisabled)
                    }
                }
        }
    }
}
