//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Defaults
import SwiftUI

extension SelectUserView {

    struct ConnectToJellyfinView: View {

        @Default(.accentColor)
        private var accentColor

        @Router
        private var router

        var body: some View {
            VStack {
                Text(L10n.connectToJellyfinServerStart)
                    .multilineTextAlignment(.center)

                Button {
                    router.route(to: .connectToServer)
                } label: {
                    Text(L10n.connect)
                        .frame(maxWidth: .infinity)
                }
                .fontWeight(.semibold)
                .backport
                .buttonStyle(.glassProminent.shadow(false))
                .tint(accentColor)
                // CORRECTION (2026-09): see ConnectToServerView -- `accentColor`
                // defaults to a near-white highlight token, not a self-contained
                // button fill; native `.glassProminent` doesn't derive a
                // contrasting label color from it, so without this the text
                // vanished into the near-white pill. This button has no
                // disabled state, so unlike ConnectToServerView's, a plain
                // `.foregroundStyle` here is enough.
                .foregroundStyle(accentColor.overlayColor)
                #if os(iOS)
                    .controlSize(.large)
                #endif
                    .frame(
                        height: UIDevice.isTV ? 75 : 44
                    )
            }
            .frame(maxWidth: UIDevice.isTV ? 400 : 250)
        }
    }
}
