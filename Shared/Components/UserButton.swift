//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Defaults
import JellyfinAPI
import SwiftUI

struct UserButton: View {

    @Default(.accentColor)
    private var accentColor

    @Environment(\.isEditing)
    private var isEditing
    @Environment(\.isEnabled)
    private var isEnabled
    @Environment(\.isSelected)
    private var isSelected

    private let image: UserProfileImage
    private let title: String
    private let subtitle: String?
    private let action: () -> Void
    private let onDelete: (() -> Void)?

    /// DECISION (2026-09): profiles with no access policy are marked.
    ///
    /// A saved profile's PIN lives in this install's local store, not on the
    /// Jellyfin server, and the stored `accessPolicy` defaults to `.none`.
    /// A reinstall — or an account added on tvOS before the sign-in flow
    /// offered a security step — therefore leaves an adult profile wide open
    /// with nothing on screen to say so. The only way to notice was to tap it
    /// and find yourself already inside.
    ///
    /// An unlocked badge makes that state visible from the picker. It is
    /// deliberately shown rather than hidden as an embarrassment: the whole
    /// point is that an unprotected profile should be impossible to miss.
    ///
    /// `nil` for the public-user list on the sign-in screen, where no local
    /// policy exists yet.
    private let isProtected: Bool?

    private var labelForegroundStyle: HierarchicalShapeStyle {
        if onDelete == nil {
            isEnabled ? .primary : .secondary
        } else {
            isSelected || !isEditing ? .primary : .secondary
        }
    }

    var body: some View {
        Button(action: action) {
            labelView
        }
        .contextMenu {
            if let onDelete, !isEditing {
                Button(
                    L10n.delete,
                    role: .destructive,
                    action: onDelete
                )
            }
        }
        .foregroundStyle(.primary, .secondary)
        #if os(tvOS)
            .buttonStyle(.borderless)
            .backport
            .buttonBorderShape(.circle)
        #endif
    }

    @ViewBuilder
    private var labelView: some View {
        // tvOS breaks HoverEffects when using a VStack
        #if os(tvOS)
        imageView

        titleView
        #else
        VStack {
            imageView

            titleView
        }
        #endif
    }

    @ViewBuilder
    private var unprotectedBadge: some View {
        Image(systemName: "lock.open.fill")
            .font(.system(size: UIDevice.isTV ? 28 : 15, weight: .bold))
            .foregroundStyle(.black)
            .padding(UIDevice.isTV ? 14 : 7)
            .background {
                Circle().fill(.orange)
            }
            .accessibilityLabel(L10n.profileNotProtected)
    }

    @ViewBuilder
    private var imageView: some View {
        image
            .hoverEffect(.highlight)
            .overlay(alignment: .topTrailing) {
                // Hidden while editing so it can't be confused with, or sit
                // on top of, the selection checkmark in the opposite corner.
                if isProtected == false, !isEditing {
                    unprotectedBadge
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if onDelete != nil, isEditing, isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(
                            width: UIDevice.isTV ? 75 : 40,
                            height: UIDevice.isTV ? 75 : 40
                        )
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(accentColor.overlayColor, accentColor)
                        .hoverEffect(.lift)
                }
            }
    }

    @ViewBuilder
    private var titleView: some View {
        Text(title)
            .font(.headline)
            .fontWeight(.semibold)
            .foregroundStyle(labelForegroundStyle)
            .lineLimit(1)

        AlternateLayoutView {
            // Setting the subtitle here ensures that we reserve the horizonal spacing
            // swiftlint:disable:next hard_coded_display_string
            Text(subtitle ?? "Hidden")
                .lineLimit(1)
        } content: {
            if let subtitle {
                Marquee(subtitle)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.footnote)
    }
}

extension UserButton {

    init(
        user: UserState,
        server: ServerState,
        showServer: Bool,
        action: @escaping () -> Void,
        onDelete: @escaping () -> Void
    ) {
        self.init(
            image: .init(
                userID: user.id,
                source: user.profileImageSource(
                    client: server.client
                ),
                pipeline: .Swiftfin.local
            ),
            title: user.username,
            subtitle: showServer ? server.name : nil,
            action: action,
            onDelete: onDelete,
            isProtected: user.accessPolicy != .none
        )
    }

    init(
        user: UserDto,
        client: JellyfinClient,
        action: @escaping () -> Void
    ) {
        self.init(
            image: .init(
                userID: user.id,
                source: user.profileImageSource(
                    client: client,
                    maxWidth: 240
                ),
                pipeline: .Swiftfin.local
            ),
            title: user.name ?? .emptyDash,
            subtitle: nil,
            action: action,
            onDelete: nil,
            // A public user on the sign-in screen has no local policy yet —
            // it's chosen as part of signing them in.
            isProtected: nil
        )
    }
}
