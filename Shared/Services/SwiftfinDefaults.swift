//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Defaults
import FactoryKit
import Foundation
import SwiftUI
import UIKit

// TODO: organize
// TODO: all user settings could be moved to `StoredValues`?

// Note: Only use Defaults for basic single-value settings.
//       For larger data types and collections, use `StoredValue` instead.

// MARK: Suites

extension UserDefaults {

    // MARK: App

    /// Settings that should apply to the app
    static let appSuite = UserDefaults(suiteName: "swiftfinApp")!

    // MARK: User

    static var currentUserSuite: UserDefaults {
        switch Defaults[.lastSignedInUserID] {
        case .signedOut:
            userSuite(id: "default")
        case let .signedIn(userID):
            userSuite(id: userID)
        }
    }

    static func userSuite(id: String) -> UserDefaults {
        UserDefaults(suiteName: id)!
    }
}

private extension Defaults.Keys {

    static func AppKey<Value: Defaults.Serializable>(_ name: String) -> Key<Value?> {
        Key(name, suite: .appSuite)
    }

    static func AppKey<Value: Defaults.Serializable>(_ name: String, default: Value) -> Key<Value> {
        Key(name, default: `default`, suite: .appSuite)
    }

    static func UserKey<Value: Defaults.Serializable>(_ name: String, default: Value) -> Key<Value> {
        Key(name, default: `default`, suite: .currentUserSuite)
    }
}

// MARK: App

extension Defaults.Keys {

    /// The _real_ accent color key to be used.
    ///
    /// This is set externally whenever the app or user accent colors change,
    /// depending on the current app state.
    static var accentColor: Key<Color> = AppKey("accentColor", default: .clearfinAccent)

    /// The _real_ appearance key to be used.
    ///
    /// This is set externally whenever the app or user appearances change,
    /// depending on the current app state.
    static let appearance: Key<AppAppearance> = AppKey("appearance", default: .system)

    /// The appearance default for non-user contexts.
    /// /// Only use for `set`, use `appearance` for `get`.
    static let appAppearance: Key<AppAppearance> = AppKey("appAppearance", default: .system)

    /// DECISION (2026-09): default 0, was 3600.
    ///
    /// tvOS suspends apps rather than terminating them, so pressing the TV
    /// button and coming back never triggers `signOutOnClose` — this interval
    /// is the only thing that re-asks for a PIN in normal use. An hour of
    /// grace meant a child could reopen Clearfin long after an adult had
    /// finished with it and inherit that session, filtering and all, which is
    /// precisely what the Kids profile exists to prevent.
    ///
    /// 0 means any trip to the background requires signing back in. See
    /// `BackgroundSignOutInterval` for the values exposed in settings.
    ///
    /// Note this only affects fresh installs — an existing install keeps
    /// whatever it already stored, so set it explicitly in Settings once.
    static let backgroundSignOutInterval: Key<TimeInterval> = AppKey("backgroundSignOutInterval", default: 0)
    static let backgroundTimeStamp: Key<Date> = AppKey("backgroundTimeStamp", default: Date.now)
    static let lastSignedInUserID: Key<UserSessionState> = AppKey("lastSignedInUserID", default: .signedOut)
    static let lastServerInformationRefreshDate: Key<Date> = AppKey("lastServerInformationRefreshDate", default: .distantPast)

    static let selectUserDisplayType: Key<LibraryDisplayType> = AppKey("selectUserDisplayType", default: .grid)
    static let selectUserServerSelection: Key<SelectUserServerSelection> = AppKey("selectUserServerSelection", default: .all)
    static let selectUserSortOrder: Key<SelectUserSortOrder> = AppKey("selectUserSortOrder", default: .name)
    static let selectUserAllServersSplashscreen: Key<SelectUserServerSelection> = AppKey("selectUserAllServersSplashscreen", default: .all)
    static let selectUserUseSplashscreen: Key<Bool> = AppKey("selectUserUseSplashscreen", default: true)

    static let signOutOnBackground: Key<Bool> = AppKey("signOutOnBackground", default: true)
    // Clearfin default: family/shared-device use means a fresh launch
    // should never silently resume whoever last used the app — always
    // land on the profile picker so a kid opening the app doesn't
    // inherit an adult's session from the day before.
    static let signOutOnClose: Key<Bool> = AppKey("signOutOnClose", default: true)

    /// Named addresses for the ClearFin companion server (see
    /// `ClearFinServerAddress`). Device-level, not per-Jellyfin-user — the
    /// Connect screen needs this before anyone is signed in, so it lives
    /// alongside the other app-suite settings rather than in `StoredValue`,
    /// which is scoped to a signed-in user or server.
    static let clearFinServerAddresses: Key<[ClearFinServerAddress]> = AppKey("clearFinServerAddresses", default: [])

    /// Which of `clearFinServerAddresses` `ClearFinService` currently talks
    /// to. `nil` until the user has added and selected at least one.
    static let selectedClearFinServerAddressID: Key<UUID?> = AppKey("selectedClearFinServerAddressID")
}

// MARK: User

extension Defaults.Keys {

    /// The accent color default for user contexts.
    /// Only use for `set`, use `accentColor` for `get`.
    static var userAccentColor: Key<Color> {
        UserKey("userAccentColor", default: .clearfinAccent)
    }

    /// The appearance default for user contexts.
    /// /// Only use for `set`, use `appearance` for `get`.
    static var userAppearance: Key<AppAppearance> {
        UserKey("userAppearance", default: .system)
    }

    enum Customization {

        static var itemViewType: Key<ItemViewType> {
            UserKey("mediaItemViewType", default: .enhanced)
        }

        static var nextUpPosterType: Key<PosterDisplayType> {
            UserKey("nextUpPosterType", default: .portrait)
        }

        static var recentlyAddedPosterType: Key<PosterDisplayType> {
            UserKey("recentlyAddedPosterType", default: .portrait)
        }

        static var latestInLibraryPosterType: Key<PosterDisplayType> {
            UserKey("latestInLibraryPosterType", default: .portrait)
        }

        static var shouldShowMissingSeasons: Key<Bool> {
            UserKey("shouldShowMissingSeasons", default: true)
        }

        static var shouldShowMissingEpisodes: Key<Bool> {
            UserKey("shouldShowMissingEpisodes", default: true)
        }

        static var similarPosterType: Key<PosterDisplayType> {
            UserKey("similarPosterType", default: .portrait)
        }

        // TODO: have search poster type by types of items if applicable
        static var searchPosterType: Key<PosterDisplayType> {
            UserKey("searchPosterType", default: .portrait)
        }

        enum Episodes {

            static var useSeriesLandscapeBackdrop: Key<Bool> {
                UserKey("useSeriesBackdrop", default: true)
            }
        }

        enum Indicators {

            static var enabled: Key<PosterIndicator> {
                UserKey("enabledPosterIndicators", default: .clearfinDefault)
            }

            static var unplayedStyle: Key<UnplayedIndicatorType> {
                UserKey("unplayedIndicatorStyle", default: .indicator)
            }
        }

        enum Library {

            static var cinematicBackground: Key<Bool> {
                UserKey("libraryCinematicBackground", default: true)
            }

            static var enabledDrawerFilters: Key<[ItemFilterType]> {
                UserKey(
                    "libraryEnabledDrawerFilters",
                    default: ItemFilterType.allCases
                )
            }

            static var letterPickerOrientation: Key<LetterPickerOrientation> {
                // Clearfin default: on tvOS, show the A-Z jump list on the
                // right edge of library grids by default (matches the
                // reference Jellyfin web layout). Left off by default on
                // iOS/iPadOS, where it wasn't requested.
                #if os(tvOS)
                UserKey("letterPickerOrientation", default: .trailing)
                #else
                UserKey("letterPickerOrientation", default: .disabled)
                #endif
            }

            static var style: Key<LibraryStyle> {
                UserKey(
                    "libraryStyle",
                    default: .init(
                        displayType: .grid,
                        posterDisplayType: .portrait,
                        listColumnCount: 1
                    )
                )
            }

            static var randomImage: Key<Bool> {
                UserKey("libraryRandomImage", default: true)
            }

            static var showFavorites: Key<Bool> {
                UserKey("libraryShowFavorites", default: true)
            }

            static var rememberLayout: Key<Bool> {
                UserKey("libraryRememberLayout", default: false)
            }

            static var rememberSort: Key<Bool> {
                UserKey("libraryRememberSort", default: false)
            }
        }

        enum Home {
            static var showRecentlyAdded: Key<Bool> {
                UserKey("showRecentlyAdded", default: true)
            }

            static var resumeNextUp: Key<Bool> {
                UserKey("homeResumeNextUp", default: false)
            }

            static var maxNextUp: Key<TimeInterval> {
                UserKey(
                    "homeMaxNextUp",
                    default: 366 * 86400
                )
            }

            static var showRecentlyPlayed: Key<Bool> {
                UserKey("showRecentlyPlayed", default: false)
            }
        }

        enum Search {

            static var enabledDrawerFilters: Key<[ItemFilterType]> {
                UserKey(
                    "searchEnabledDrawerFilters",
                    default: ItemFilterType.allCases
                )
            }
        }
    }

    enum VideoPlayer {

        static var appMaximumBitrate: Key<PlaybackBitrate> {
            UserKey("appMaximumBitrate", default: .max)
        }

        static var appMaximumBitrateTest: Key<PlaybackBitrateTestSize> {
            UserKey("appMaximumBitrateTest", default: .regular)
        }

        static var autoPlayEnabled: Key<Bool> {
            UserKey("autoPlayEnabled", default: true)
        }

        static var barActionButtons: Key<[VideoPlayerActionButton]> {
            UserKey(
                "barActionButtons",
                default: VideoPlayerActionButton.defaultBarActionButtons
            )
        }

        static var jumpBackwardInterval: Key<MediaJumpInterval> {
            UserKey("jumpBackwardLength", default: .fifteen)
        }

        static var jumpForwardInterval: Key<MediaJumpInterval> {
            UserKey("jumpForwardLength", default: .fifteen)
        }

        static var menuActionButtons: Key<[VideoPlayerActionButton]> {
            UserKey(
                "menuActionButtons",
                default: VideoPlayerActionButton.defaultMenuActionButtons
            )
        }

        static var resumeOffset: Key<Int> {
            UserKey("resumeOffset", default: 0)
        }

        static var supplements: Key<[VideoPlayerSupplement]> {
            UserKey(
                "videoPlayerSupplements",
                default: VideoPlayerSupplement.supportedCases
            )
        }

        // DECISION (2026-08): default is `.native`, not `.swiftfin` (VLC).
        // VLCUI 0.8.1 does not expose volume/mute control on
        // `VLCVideoPlayer.Proxy` — see `setMuted` in
        // `MediaPlayerProxy+VLC.swift`, which is a documented no-op.
        // ClearFin's whole purpose is muting flagged segments, and that
        // cannot be enforced on the VLC player, so native (AVPlayer) has
        // to be the default. Do not flip this back to `.swiftfin` without
        // either an upstream VLCUI update that adds mute support, or a
        // fallback that disables/warns about filtering when VLC is
        // selected.
        static var videoPlayerType: Key<VideoPlayerType> {
            UserKey("videoPlayerType", default: .native)
        }

        enum Gesture {

            static var horizontalPanAction: Key<PanGestureAction> {
                UserKey("videoPlayerHorizontalPanGesture", default: .none)
            }

            static var horizontalSwipeAction: Key<SwipeGestureAction> {
                UserKey("videoPlayerhorizontalSwipeAction", default: .none)
            }

            static var longPressAction: Key<LongPressGestureAction> {
                UserKey("videoPlayerLongPressGesture", default: .gestureLock)
            }

            static var longPressSpeedMultiplier: Key<PlaybackSpeed> {
                UserKey(
                    "videoPlayerLongPressSpeedMultiplier",
                    default: .two
                )
            }

            static var multiTapGesture: Key<MultiTapGestureAction> {
                UserKey("videoPlayerMultiTapGesture", default: .none)
            }

            static var doubleTouchGesture: Key<DoubleTouchGestureAction> {
                UserKey("videoPlayerDoubleTouchGesture", default: .none)
            }

            static var pinchGesture: Key<PinchGestureAction> {
                UserKey("videoPlayerSwipeGesture", default: .aspectFill)
            }

            static var verticalPanLeftAction: Key<PanGestureAction> {
                UserKey("videoPlayerverticalPanLeftAction", default: .none)
            }

            static var verticalPanRightAction: Key<PanGestureAction> {
                UserKey("videoPlayerverticalPanRightAction", default: .none)
            }
        }

        enum Overlay {

            static var chapterSlider: Key<Bool> {
                UserKey("chapterSlider", default: true)
            }

            // Timestamp
            static var trailingTimestampType: Key<TrailingTimestampType> {
                UserKey("trailingTimestamp", default: .timeLeft)
            }
        }

        enum Playback {
            static var appMaximumResolution: Key<PlaybackResolution> {
                UserKey("appMaximumResolution", default: .max)
            }

            static var appMaximumBitrate: Key<PlaybackBitrate> {
                UserKey("appMaximumBitrate", default: .auto)
            }

            static var appMaximumBitrateTest: Key<PlaybackBitrateTestSize> {
                UserKey("appMaximumBitrateTest", default: .regular)
            }

            static var compatibilityMode: Key<PlaybackCompatibility> {
                UserKey("compatibilityMode", default: .auto)
            }

            static var customDeviceProfileAction: Key<CustomDeviceProfileAction> {
                UserKey("customDeviceProfileAction", default: .add)
            }

            static var rates: Key<[Float]> {
                UserKey("videoPlayerPlaybackRates", default: [0.5, 1.0, 1.25, 1.5, 2.0])
            }

            static var playbackRate: Key<Float> {
                UserKey("playbackRate", default: Float(1.0))
            }
        }

        enum Subtitle {

            static var configuration: Key<SubtitleConfiguration> {
                UserKey("subtitleConfiguration", default: .default)
            }
        }

        enum Transition {
            static var pauseOnBackground: Key<Bool> {
                UserKey("playInBackground", default: true)
            }
        }
    }

    // Experimental settings
    enum Experimental {

        static var downloads: Key<Bool> {
            UserKey("experimentalDownloads", default: false)
        }

        static var serverConnectionAutoSwitch: Key<Bool> {
            UserKey("experimentalServerConnectionAutoSwitch", default: false)
        }
    }

    // tvos specific

    static var confirmClose: Key<Bool> {
        UserKey("confirmClose", default: false)
    }
}

// MARK: Debug

#if DEBUG

extension UserDefaults {

    static let debugSuite = UserDefaults(suiteName: "swiftfinstore-debug-defaults")!
}

extension Defaults.Keys {

    static func DebugKey<Value: Defaults.Serializable>(_ name: String, default: Value) -> Key<Value> {
        Key(name, default: `default`, suite: .appSuite)
    }

    static let sendProgressReports: Key<Bool> = DebugKey("sendProgressReports", default: true)
}
#endif
