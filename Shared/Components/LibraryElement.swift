//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import CollectionVGrid
import SwiftUI

// TODO: Make an Environemnt?
//       - for libraryStyle, action, etc.

@MainActor
protocol LibraryElement: Displayable, Hashable, Identifiable {

    associatedtype Body: View

    static var supportedLibraryStyleOptions: LibraryStyleOptions { get }

    var supportedLibraryStyleOptions: LibraryStyleOptions { get }

    func libraryDidSelectElement(
        router: Router.Wrapper,
        in namespace: Namespace.ID
    )

    @ViewBuilder
    func makeBody(
        libraryStyle: LibraryStyle,
        action: (() -> Void)?
    ) -> Body

    static func layout(
        for libraryStyle: LibraryStyle,
        options: LibraryStyleOptions,
        insets: EdgeInsets
    ) -> CollectionVGridLayout
}

extension LibraryElement {

    static var supportedLibraryStyleOptions: LibraryStyleOptions {
        .init(
            displayTypes: [.list],
            posterDisplayTypes: [.portrait],
            fallbackPosterDisplayType: .portrait
        )
    }

    var supportedLibraryStyleOptions: LibraryStyleOptions {
        Self.supportedLibraryStyleOptions
    }

    func resolvedLibraryStyle(_ libraryStyle: LibraryStyle) -> LibraryStyle {
        supportedLibraryStyleOptions.normalized(libraryStyle)
    }

    func libraryDidSelectElement(router: Router.Wrapper, in namespace: Namespace.ID) {}

    @ViewBuilder
    func makeBody(libraryStyle: LibraryStyle) -> Body {
        makeBody(libraryStyle: libraryStyle, action: nil)
    }

    static func layout(
        for libraryStyle: LibraryStyle,
        options: LibraryStyleOptions,
        insets: EdgeInsets
    ) -> CollectionVGridLayout {
        let libraryStyle = options.normalized(libraryStyle)

        #if os(iOS)
        let gridLayout: CollectionVGridLayout = {
            switch libraryStyle.posterDisplayType {
            case .landscape:
                .minWidth(220, insets: insets)
            case .portrait, .square:
                .minWidth(140, insets: insets)
            }
        }()

        let phoneGridLayout: CollectionVGridLayout = {
            switch libraryStyle.posterDisplayType {
            case .landscape:
                .columns(2, insets: insets)
            case .portrait, .square:
                .columns(3, insets: insets)
            }
        }()

        switch libraryStyle.displayType {
        case .grid:
            return UIDevice.isPhone ? phoneGridLayout : gridLayout
        case .list:
            return .columns(
                libraryStyle.listColumnCount,
                insets: .init(top: insets.top, leading: 0, bottom: insets.bottom, trailing: 0),
                itemSpacing: 0,
                lineSpacing: 0
            )
        }
        #else
        switch libraryStyle.displayType {
        case .grid:
            switch libraryStyle.posterDisplayType {
            case .landscape:
                return .columns(
                    4,
                    insets: .init(vertical: 0, horizontal: EdgeInsets.edgePadding),
                    itemSpacing: EdgeInsets.edgePadding,
                    lineSpacing: EdgeInsets.edgePadding
                )
            case .portrait, .square:
                // DECISION (2026-09): 5 columns on tvOS, was 7.
                //
                // Seven portrait posters across a 1080p-or-wider screen left
                // each one small enough that cover art stopped doing its job —
                // titles on the artwork were unreadable from the couch and the
                // truncated labels underneath were carrying too much of the
                // load. Five gives each poster roughly 40% more width for the
                // price of two fewer items per row, which is the right trade
                // on a screen viewed from across a room.
                return .columns(
                    5,
                    insets: .init(vertical: 0, horizontal: EdgeInsets.edgePadding),
                    itemSpacing: EdgeInsets.edgePadding,
                    lineSpacing: EdgeInsets.edgePadding
                )
            }
        case .list:
            return .columns(
                libraryStyle.listColumnCount,
                insets: .init(vertical: 0, horizontal: EdgeInsets.edgePadding),
                itemSpacing: EdgeInsets.edgePadding,
                lineSpacing: EdgeInsets.edgePadding
            )
        }
        #endif
    }
}
