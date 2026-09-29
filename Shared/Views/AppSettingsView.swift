//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Defaults
import SwiftUI

// TODO: move sign out-stuff into super user when implemented

struct AppSettingsView: View {

    @Default(.selectUserUseSplashscreen)
    private var selectUserUseSplashscreen
    @Default(.selectUserAllServersSplashscreen)
    private var selectUserAllServersSplashscreen

    @Default(.backgroundSignOutInterval)
    private var backgroundSignOutInterval
    @Default(.signOutOnBackground)
    private var signOutOnBackground
    @Default(.signOutOnClose)
    private var signOutOnClose

    #if os(iOS)
    @Default(.appAppearance)
    private var appearance
    #endif

    @Router
    private var router

    @StateObject
    private var viewModel = SettingsViewModel()

    // DECISION (2026-09): the sign-out settings below are NOT individually
    // locked, because this whole screen sits behind the adult PIN already —
    // its only route in is the profile picker's Advanced menu, which is a
    // `ParentalLockedMenu`. Gating here as well would demand the PIN twice in
    // a row for one action.
    //
    // That holds only as long as `.appSettings` has exactly one entry point.
    // Anything that routes here from somewhere unprotected must either be
    // gated itself or bring the section-level lock back.

    /// Presents the two stored background sign-out defaults as the single
    /// choice they actually represent.
    ///
    /// `signOutOnBackground` and `backgroundSignOutInterval` were separate
    /// controls — a toggle and a free-form duration picker — which made
    /// "never sign out" reachable two different ways and gave the user a
    /// minute-precision dial for a decision that doesn't need one. The
    /// storage is unchanged so `UserSessionManager` keeps reading exactly
    /// what it always did; only the presentation is collapsed.
    private var backgroundSignOut: Binding<BackgroundSignOutInterval> {
        Binding(
            get: {
                BackgroundSignOutInterval.resolve(
                    isEnabled: signOutOnBackground,
                    interval: backgroundSignOutInterval
                )
            },
            set: { newValue in
                if let interval = newValue.timeInterval {
                    signOutOnBackground = true
                    backgroundSignOutInterval = interval
                } else {
                    signOutOnBackground = false
                }
            }
        )
    }

    #if os(tvOS)
    private var selectedServer: ServerState? {
        viewModel.servers.first { server in
            selectUserAllServersSplashscreen == .server(id: server.id)
        }
    }
    #endif

    private var serverPicker: some View {
        Picker(L10n.servers, selection: $selectUserAllServersSplashscreen) {
            Label(L10n.random, systemImage: "dice.fill")
                .tag(SelectUserServerSelection.all)

            ForEach(viewModel.servers) { server in
                Text(server.name)
                    .tag(SelectUserServerSelection.server(id: server.id))
            }
        }
    }

    private var backgroundSignOutPicker: some View {
        Picker(L10n.signoutBackground, selection: backgroundSignOut) {
            ForEach(BackgroundSignOutInterval.allCases) { interval in
                Text(interval.displayTitle)
                    .tag(interval)
            }
        }
    }

    var body: some View {
        Form(image: .clearfinLogo) {

            Section(L10n.swiftfin) {
                ChevronButton(L10n.about) {
                    router.route(to: .aboutApp)
                }
            }

            // DECISION (2026-09): lives in AppSettingsView rather than
            // somewhere behind a signed-in server, because its whole reason
            // to exist is reaching the Pi from outside the LAN — which is
            // exactly the situation where you're not signed in yet and need
            // to change this before you can be. AppSettingsView is already
            // reachable pre-sign-in from the profile picker's gear icon.
            Section {
                ChevronButton(L10n.clearFinServer) {
                    router.route(to: .clearFinServerSettings)
                }
            }

            #if os(iOS)
            Section(L10n.customize) {

                ChevronButton(L10n.appIcon) {
                    // TODO: Create NavigationRoute.appIconSelector
                    router.route(to: .appIconSelector(viewModel: viewModel))
                }

                if !selectUserUseSplashscreen {
                    Picker(
                        L10n.appearance,
                        selection: $appearance
                    )
                }
            }
            #endif

            Section {
                Toggle(L10n.useSplashscreen, isOn: $selectUserUseSplashscreen)

                if selectUserUseSplashscreen {

                    #if os(tvOS)
                    ListRowMenu(L10n.servers) {
                        if selectUserAllServersSplashscreen == .all {
                            Label(L10n.random, systemImage: "dice.fill")
                        } else if let selectedServer {
                            Text(selectedServer.name)
                        } else {
                            Text(L10n.none)
                        }
                    } content: {
                        serverPicker
                    }
                    #else
                    serverPicker
                    #endif
                }
            } header: {
                Text(L10n.splashscreen)
            } footer: {
                if selectUserUseSplashscreen {
                    Text(L10n.splashscreenFooter)
                }
            }

            Section {
                Toggle(L10n.signoutClose, isOn: $signOutOnClose)
            } footer: {
                Text(L10n.signoutCloseFooter)
            }

            Section {
                #if os(tvOS)
                ListRowMenu(
                    L10n.signoutBackground,
                    subtitle: Text(backgroundSignOut.wrappedValue.displayTitle)
                ) {
                    backgroundSignOutPicker
                }
                #else
                backgroundSignOutPicker
                #endif
            } footer: {
                Text(L10n.signoutBackgroundFooter)
            }

            ChevronButton(L10n.logs) {
                router.route(to: .log)
            }

            #if DEBUG
            ChevronButton("Debug") {
                router.route(to: .debugSettings)
            }
            #endif
        }
        .animation(.linear, value: selectUserUseSplashscreen)
        .animation(.linear, value: signOutOnBackground)
        .navigationTitle(L10n.advanced)
        .navigationBarCloseButton {
            router.dismiss()
        }
    }
}
