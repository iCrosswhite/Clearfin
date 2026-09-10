# Clearfin — Technical Handoff

Last updated: 2026-09-10

---

## 0. READ THIS FIRST — THREE THINGS THAT WILL BITE YOU

**1. None of this work is committed to git.** `git log` shows only upstream
Swiftfin commits (Weblate translation commits). Every Clearfin change —
roughly 60 modified files and 30 new ones — exists solely as uncommitted
working-tree state in `/Users/michael/Developer/Clearfin`. There is no backup
and no history. **Commit before doing anything else.** A single careless
`git checkout .` destroys months of work.

**2. The Pi runs a scoreboard server that must not be disturbed.**
Do not use port 8765. Do not kill `scoreboard_server.py`. Do not restart the
scoreboard systemd service. This is unrelated to Clearfin and lives on the
same machine.

**3. The adult PIN `1983` is compromised.** It was rendered in clear text on
screen (now fixed — see §5.9) and appears in screenshots in prior
conversation history. Change it.

---

## 1. WHAT THIS PROJECT IS

Clearfin is a fork of **Swiftfin** (the official Jellyfin client for
iOS/tvOS) that adds **automatic content filtering for family viewing** —
skipping or muting flagged segments of movies and TV episodes.

It has two halves:

- **Clearfin (Swift app)** — iOS + tvOS. A rebranded Swiftfin that asks a
  companion server whether a title has flagged segments and, if so, plays a
  pre-filtered copy.
- **clearfin-web (Python/Flask)** — a private admin app running in Docker on
  a Raspberry Pi. Used to scrub through a movie or episode and mark
  skip/mute timecodes, and to build the filtered media files with ffmpeg.

**Standing constraint from the owner: all programming is done by the
assistant.** Michael is not a programmer. Explain in plain terms, give exact
terminal commands, and do not assume familiarity with Xcode or Swift.

**Standing instruction (verbatim):** *"When we make decisions like this in
the future, I want you to leave comments in the code to explain what we did
and why. So whatever is decided here, explain that in a comment so that
future conversations can see it in the code."*

That instruction has been followed throughout. Every non-obvious choice
carries a `DECISION (YYYY-MM):` comment at the relevant code site. **Continue
this practice.** `grep -rn "DECISION (20" --include="*.swift" --include="*.py"`
returns ~37 of them and is the fastest way to understand why the code looks
the way it does. One is marked `CORRECTION (2026-09)` where an earlier
comment stated something later proven false — do that too rather than
silently deleting a wrong rationale.

---

## 2. INFRASTRUCTURE / NETWORK

| Thing | Address | Notes |
|---|---|---|
| Raspberry Pi | `10.0.4.44` | user `michaelcrosswhite`, password auth (no key) |
| Jellyfin server | `http://10.0.4.44:8096` | "Crosswhite Media Server" |
| clearfin-web | `http://10.0.4.44:8099` | Flask in Docker |
| Scoreboard server | port **8765** | **DO NOT TOUCH** — unrelated project |
| Second Pi | `10.0.4.48` | seen in shell history; unrelated to Clearfin |

Media lives on an external SSD mounted at `/mnt/media` on the Pi.
Jellyfin sees it as `/data`; clearfin-web mounts it read-only at `/media`
and translates the prefix.

Library paths observed:
- Movies: `/data/Movies/<Title (Year)>/<Title (Year)>.mkv`
- TV: `/data/TVShows/<Show>/Season NN/<Show> - SNNENN - <Title>.mkv`

Library is **H.264 + AAC in MKV containers** throughout. This matters a lot
— see §5.5.

---

## 3. EXTERNAL SERVICES, APIS, DATA SOURCES

| Name | Used for |
|---|---|
| **Jellyfin Server API** | The entire media library: items, images, playback URLs, users, chapters. Consumed by the Swift app via the official SDK, and by clearfin-web via plain HTTP. |
| **jellyfin-sdk-swift 3.0.0** | Typed Swift client for the above. Note: it exposes `MediaSegmentDto`/`MediaSegmentType`, which Clearfin **does not use** — segment data is Clearfin's own, stored on the Pi. |
| **clearfin-web REST API** | Clearfin's own segment store, filtered-build pipeline, and review streaming. Full route list in §7. |
| **ffmpeg** | Runs inside the clearfin-web container. Does all muting, cutting, and container remuxing. |
| **SQLite** | Segment storage inside the clearfin-web container (`/data/segments.db` on a Docker volume). |
| **Apple App Store Connect / TestFlight** | Distribution. App record name **"Clearfin Media"** (plain "Clearfin" was rejected for a name conflict). |
| **Abyss Jellyfin theme** (MIT) | Visual design source, ported by hand to native SwiftUI. https://github.com/AumGupta/abyss-jellyfin |

There is **no third-party analytics, telemetry, crash reporting, or cloud
service**. Everything is LAN-local except App Store distribution.

---

## 4. CONFIG, ENVIRONMENT VARIABLES, SECRETS (names only)

**clearfin-web** (`clearfin-web/.env`, template at `.env.example`):
- `JELLYFIN_URL` — defaults to `http://10.0.4.44:8096`
- `JELLYFIN_API_KEY` — Jellyfin admin API key. **The only real secret in the
  project.** Not in git. Lives in `.env` on the Pi.

**Hardcoded and should be config but isn't:**
- `Shared/Services/ClearFinService.swift` → `baseURLString = "http://10.0.4.44:8099"`.
  There is a `TODO` on it. The app will not work outside this LAN.
- `Shared/Objects/ParentalGate.swift` → `kidsUsername = "Children"`.
  The Kids profile is identified **by Jellyfin username string**. Renaming
  that account in Jellyfin silently disables forced filtering.

**Xcode signing:**
- Bundle ID `com.crosswhite.clearfin` — **shared by both iOS and tvOS
  targets**, so one App Store Connect record covers both platforms.
- Development team `6N8WGEJ6TL`, automatic signing.

**Constants worth knowing** (all in `clearfin-web/app.py`):
- `CUT_PAD_SECONDS = 1.0`
- `MUTE_PAD_SECONDS = 0.25`
- `JELLYFIN_PATH_PREFIX = "/data"` → `LOCAL_MEDIA_PREFIX = "/media"`

---

## 5. TECH STACK

### Swift app
- **Swift / SwiftUI**, Xcode project `Swiftfin.xcodeproj`
- Targets: **`Swiftfin`** (iOS, deployment target **18.6**) and
  **`Swiftfin tvOS`** (deployment target **26.1**)
- Schemes: `Swiftfin` (iOS), `Swiftfin tvOS`
- Versions: tvOS **1.4.1 (70)**, iOS **1.0 (1)** — iOS never bumped
- Uses `PBXFileSystemSynchronizedRootGroup`: **new files in `Shared/`,
  `Swiftfin/`, `Swiftfin tvOS/` are picked up automatically — no pbxproj
  editing needed.**

Key packages (full list in `Package.resolved`):
`jellyfin-sdk-swift 3.0.0`, `Factory 3.3.2` (DI), `Defaults 9.0.9`,
`CoreStore 9.3.0` (persistence), `Nuke 13.0.6` (images),
`keychain-swift 24.0.0`, `CollectionVGrid`/`CollectionHStack` (LePips, main
branch), `VLCUI 0.8.1`, `StatefulMacro 0.1.7`, `Transmission 2.13.4`,
`Engine 2.12.4`, `swiftui-introspect 26.0.1`, `TVOSPicker 0.3.0`,
`Pulse 5.2.3` (logging).

Carthage supplies **MobileVLCKit / TVVLCKit 3.7.2**.

Codegen: **SwiftGen** (`swiftgen.yml`) generates `Shared/Strings/Strings.swift`
from `Translations/en.lproj/Localizable.strings`. That `.strings` file is
**UTF-16 encoded** — edit it with a script that respects the encoding, not a
naive text write. In practice both the `.strings` entry and the matching
`L10n` accessor in `Strings.swift` have been hand-edited together.

Lint/format: `.swiftlint.yml`, `.swiftformat`. There is a
`hard_coded_display_string` lint rule — user-visible strings must go through
`L10n`.

### clearfin-web
- **Python 3.12**, **Flask 3.0.3**, **requests 2.32.3**
- Docker (`python:3.12-slim` + `ffmpeg` via apt), `docker-compose.yml`
- Single file: `clearfin-web/app.py` (~860 lines), one template
  `templates/index.html` (~1100 lines, vanilla JS, no framework)
- Volumes: `./templates:/app/templates` (bind — **template edits are live on
  refresh, no rebuild**), `clearfin-data:/data` (SQLite),
  `/mnt/media:/media:ro`, `/mnt/media/ClearFinFiltered:/filtered`

---

## 6. FILE / FOLDER STRUCTURE

```
Clearfin/
├── CLEARFIN_HANDOFF.md          ← this file
├── Swiftfin.xcodeproj/
├── Shared/                      ← ~90% of Clearfin's code lives here
│   ├── App/  AppIcons/  Coordinators/  Errors/  Logging/
│   ├── Components/
│   │   ├── ClearfinTheme.swift            ★ design tokens (Abyss port)
│   │   ├── ClearFinBuildProgressView.swift ★
│   │   ├── ParentalLockedMenu.swift       ★ PIN gate for Advanced menu
│   │   ├── UserButton.swift               (unprotected-profile badge)
│   │   ├── WithUserAuthentication.swift   (PIN alert)
│   │   ├── ButtonStyles/
│   │   │   ├── ClearfinFlatButtonStyle.swift ★ the Clearfin button look
│   │   │   ├── ClearfinButtonStyle.swift  ★
│   │   │   └── LowProfileIconButtonStyle.swift ★
│   │   ├── LetterPickerBar/  Pickers/  PosterIndicators/  ...
│   ├── Extensions/
│   │   └── JellyfinAPI/BaseItemDto/
│   │       ├── BaseItemDto.swift          (getChapters, avMetadata)
│   │       └── BaseItemDto+NavigationMarkers.swift ★ tvOS chapters
│   ├── Objects/
│   │   ├── BackgroundSignOutInterval.swift ★
│   │   ├── ParentalGate.swift             ★ who counts as an adult
│   │   ├── PosterIndicator.swift          (clearfinDefault)
│   │   ├── ContentGroup/                  (detail-page section system)
│   │   ├── Libraries/  PagingLibrary/  Poster/
│   │   └── MediaPlayerManager/
│   │       ├── MediaPlayerManager.swift
│   │       ├── MediaSegmentObserver.swift ★ live mute enforcement
│   │       ├── MediaPlayerItem/
│   │       │   ├── MediaPlayerItem+Build.swift
│   │       │   └── MediaPlayerItem+BuildOffline.swift ★
│   │       ├── MediaPlayerProxy/
│   │       │   ├── MediaPlayerProxy+AVPlayer.swift ★★ core filtering logic
│   │       │   └── MediaPlayerProxy+VLC.swift
│   │       └── Supplements/
│   ├── Services/
│   │   ├── ClearFinService.swift          ★★ all Pi communication
│   │   ├── DownloadTask.swift / DownloadManager.swift (offline)
│   │   └── SwiftfinDefaults.swift         (all app defaults)
│   ├── Strings/Strings.swift              (SwiftGen output)
│   ├── SwiftfinStore/                     (CoreStore schemas V1–V3)
│   ├── ViewModels/
│   └── Views/
│       ├── AppSettingsView.swift          (sign-out settings)
│       ├── UserSignInView.swift           (tvOS security picker)
│       ├── SelectUserView/                (profile picker)
│       ├── ItemContentGroupView/          (detail page assembly)
│       ├── ItemView/Components/           (headers, play button, actions)
│       ├── SettingsView/
│       └── VideoPlayer/
├── Swiftfin/                    ← iOS-only views + assets
│   ├── Resources/Assets.xcassets/
│   │   ├── AppIcon-primary-primary.imageset ★ Clearfin icon (PNG)
│   │   ├── AppIcon-{light,dark,invertedLight,invertedDark}-{6 colors}/
│   │   │                                  ← STILL JELLYFIN ARTWORK
│   │   └── clearfin-logo.imageset         ★
│   └── Views/  Components/  Objects/
├── Swiftfin tvOS/               ← tvOS-only views + assets
│   ├── Components/
│   │   ├── CinematicHeroDetail.swift      ★ home hero
│   │   ├── CinematicContentGroupContainer.swift
│   │   ├── ListRowMenu.swift              (tvOS settings row pattern)
│   │   └── SplitLoginWindowView.swift
│   ├── Views/ProfileSwitcherView.swift    ★ quick profile switcher tab
│   └── Resources/Assets.xcassets/
│       ├── App Icon & Top Shelf Image.brandassets/ ★ 3-layer Clearfin icon
│       └── clearfin-logo.imageset         ★
├── clearfin-web/                ★ THE PI ADMIN APP
│   ├── app.py
│   ├── templates/index.html
│   ├── Dockerfile / docker-compose.yml / requirements.txt / .env.example
├── Translations/                (en.lproj is UTF-16)
├── Documentation/  Scripts/  fastlane/  XcodeConfig/  Carthage/
├── blueyframes/                 ← 12 PNGs, dead end (see §9)
└── swiftgen.yml, .swiftlint.yml, .swiftformat, AGENTS.md

★ = created or substantially rewritten for Clearfin
```

---

## 7. clearfin-web API SURFACE

```
GET  /                              admin UI
GET  /api/movies                    Jellyfin movies
GET  /api/series                    Jellyfin series
GET  /api/episodes/<series_id>      episodes for a series, season-sorted
GET  /api/image/<item_id>           poster proxy
GET  /api/segments/<item_id>        segments for an item  → {"Items":[...]}
GET  /api/segments-summary          item IDs having ≥1 segment → {"ItemIds":[...]}
POST /api/segments                  create
PUT  /api/segments/<segment_id>     update
DEL  /api/segments/<segment_id>     delete
GET  /api/preview/<item_id>/status  browser-preview remux state
POST /api/preview/<item_id>         start remux
GET  /api/stream/<item_id>          range-capable review stream
GET  /api/prepare/<item_id>         build/fetch the filtered copy
GET  /api/prepare/<item_id>/progress
GET  /api/filtered/<filename>       serve a built filtered file
```

Segment record: `{Id, ItemId, Type ("skip"|"mute"), StartTicks, EndTicks}`.
Ticks are Jellyfin ticks (10,000,000 per second).

**Route-naming trap:** `/api/segments-summary` is deliberately *not*
`/api/segments/summary`, which would collide with `/api/segments/<item_id>`.
Werkzeug happens to prefer the static rule, but relying on that is fragile.

---

## 8. ARCHITECTURE & DESIGN DECISIONS

### 8.1 Filtering strategy — server-side pre-render, not live playback control
The Pi builds a **physically filtered copy** with ffmpeg and the app plays
that file. Live skip-and-mute during playback exists only as a fallback when
the server build fails (`MediaSegmentObserver`).

Why: live enforcement is fragile — seek latency, buffering, and the ~23ms
audio-frame granularity all leak content. A pre-rendered file is exact.

### 8.2 ffmpeg ordering: MUTE BEFORE CUT (took real iteration — do not reorder)
Original code cut first, then muted, mapping mute timestamps through the cut
timeline. Measured **1.9 seconds of drift** because stream-copy trims snap to
keyframes, so the actual cut never lands where asked.

Current pipeline in `build_filtered_file`:
1. Apply all `volume=enable='between(t,a,b)':volume=0` filters to the
   **untouched source** (timestamps are therefore exact).
2. *Then* perform the trims.

Also measured: ffmpeg evaluates `volume=enable` per audio frame (~23ms), so
the frame straddling a boundary plays at **-12dB against -91dB** for the rest
of the window — audible, and it's the leading consonant of the word.
`MUTE_PAD_SECONDS = 0.25` covers that plus hand-marking imprecision. The
padding is deliberately asymmetric in effect: erring early costs unnoticed
silence, erring late defeats the feature.

### 8.3 Atomic writes for filtered files
Filtered output is written to a temp path then `os.replace()`d into the cache
path. Previously it wrote directly, so a container restart mid-build left a
truncated MP4 that was served forever afterward. Symptom was *"everything was
working, and then all of a sudden it just stopped skipping anything."*
Three corrupt files had to be deleted manually.

### 8.4 Native player, not VLC — and the consequences
`videoPlayerType` defaults to **`.native`** (AVPlayer) because **VLCKit
cannot mute**, and muting is the whole feature.

Consequences a fresh session must know:
- The tvOS UI you see during playback is **`AVPlayerViewController`'s own
  chrome**, not Swiftfin's custom player. Swiftfin's `MediaChaptersSupplement`,
  `PlaybackProgress` markers, and supplement bar **never appear on tvOS**.
- Chapters on tvOS therefore come from `AVPlayerItem.navigationMarkerGroups`
  (`BaseItemDto+NavigationMarkers.swift`). This API is **tvOS/visionOS only**
  — it does not exist on iOS and both the extension and its call site are
  `#if os(tvOS)`.
- On a filtered copy, chapter times are remapped through `skipMap`
  (`SegmentTimelineMap`), and chapters starting inside a cut are dropped.

### 8.5 MKV containers and the review player
Browsers play H.264+AAC but refuse MKV. The review player got a black frame.
Fix is a **container swap only** — `-c copy -movflags +faststart`, no
re-encode, no quality loss, fast on a Pi. Previews live on the SSD beside the
filtered copies.

### 8.6 Offline downloads bake in the filter choice
The filter decision is made **at download time**, not playback time
(`DownloadTask`, `MediaPlayerItem+BuildOffline`). Offline playback must never
touch the network — re-running the ClearFin chain would stall on an
unreachable Pi and, if it somehow succeeded, would filter an already-filtered
file. If a filtered copy can't be produced, the download **fails with a
plain-English reason** rather than silently downloading unfiltered media.

### 8.7 Kids profile gating
`AVMediaPlayerProxy.makePlayerItem`:
- Kids profile (`ParentalGate.kidsUsername == "Children"`) → **always
  filtered, no prompt, no choice.**
- Any other profile → prompted "Watch Filtered" / "Watch Original", choice
  respected exactly with no live-enforcement fallback.
- Server-side filtering failure → falls back to live enforcement.

### 8.8 tvOS suspends, it does not terminate — this bug appeared TWICE
Pressing the TV button leaves the app resident. Two separate failures traced
to this, both worth remembering:
1. `signOutOnClose` almost never fires, so the **background** interval is the
   only thing that re-asks for a PIN in normal use. Default was 3600s (an
   hour); now **0** via `BackgroundSignOutInterval`.
2. `ParentalLockedMenu`'s `@State` unlock survived backgrounding, so the
   Advanced menu came back already unlocked. Now re-locks on
   `applicationDidEnterBackground` (deliberately *not* `willResignActive`,
   which fires for system alerts and would drop the unlock mid-task).

### 8.9 Parental gating of settings
The profile picker's Advanced menu is reachable **before sign-in** and
contains both "Edit users" (can delete an account) and the sign-out settings.
It's gated **as a whole** by `ParentalLockedMenu` — gating individual rows
means remembering to gate every future addition. While locked it renders a
plain `Button`, because a `Menu` opens on tap with no chance to intervene.

`ParentalGate.guardians` = PIN-protected users **excluding** the Kids profile
(a child knows their own PIN). It **fails open when no PIN exists anywhere** —
necessary, or a fresh install locks you out of the settings needed to create
the first PIN. That failure is now *visible* via the unprotected-profile
badge rather than silent.

`AppSettingsView` deliberately does **not** gate its own sections, since its
only route in is the gated menu; a comment there says this holds only while
`.appSettings` has exactly one entry point.

### 8.10 Access policy is per-install and defaults to `.none`
The PIN lives in this install's local store (CoreStore + Keychain), **not on
the Jellyfin server**. Every reinstall silently drops all protection. This
caused a live incident: the adult profile was wide open after a rebuild.
Mitigations added: a Security picker in the tvOS sign-in flow (previously
`#if os(iOS)` only), and an orange unlocked badge on unprotected profiles in
both grid and list layouts.

### 8.11 Visual design — Abyss theme, ported natively
`ClearfinTheme.swift` holds tokens ported from the Abyss CSS. Notable
gotchas found along the way:
- SwiftUI `.brightness()` is **additive**; CSS `brightness()` is
  **multiplicative**. The correct equivalent of a CSS dim is a black overlay.
- `.buttonStyle(.card)` and `.hoverEffect(.lift)` grow artwork **past its
  layout frame** on focus. This caused episode descriptions to overlap
  thumbnails; fixed by widening the gap to 70pt, not by fighting the scale.
- The tvOS detail poster uses a deliberate **layout-height underflow trick**:
  `.frame(height: 300, alignment: .top)` on a 720pt-tall poster so it
  overflows downward into empty margin. **This only works because
  `ContentGroupVStack` indents every group below the header past the poster
  column.** Break that inset and Genres/Studios render on top of the poster.
- Focus signal is **inversion** (near-white fill, near-black content), not
  scale or glow — so nothing can grow over a neighbour.
- Purple is gone everywhere; `jellyfinPurple` survives only in the settings
  ColorPicker palette.

### 8.12 Deliberately removed features
- **"Recommended" row** on item detail — backed by Jellyfin's
  `/Items/{id}/Similar`, which applies no relevance floor. On a
  family-sized library it pads results with near-arbitrary titles (a kids'
  cartoon under a Bond film). `SimilarItemsLibrary` and the
  `similarPosterType` default are intentionally left in place so restoring is
  one `PosterGroup` block.
- **Played checkmarks** on posters — `PosterIndicator.clearfinDefault =
  [.favorited, .progress]`.

### 8.13 Things that turned out to be wrong (recorded so they aren't re-tried)
- `.keyboardShortcut(.defaultAction)` is **unavailable on tvOS**. The real
  reason the PIN alert focused Cancel was that `Done` was `.disabled` at the
  moment focus was assigned (the alert is built while `pin` is still empty).
  Fix was to stop disabling it.
- An earlier comment claimed `getFullItem` doesn't return chapters. **False** —
  verified against the live server: `/Users/{userID}/Items/{id}` returns the
  full `Chapters` array with no `Fields` parameter. Only the *list* endpoint
  needs it asked for. `getChapters()` survives as a guarded safety net.
- `AVNavigationMarkersGroup` is in **AVKit**, not AVFoundation, and is
  **tvOS-only**.

---

## 9. CURRENT STATE

### Working and verified
- Segment marking, editing in place, tenth-of-a-second precision
- In-browser review player with Begin/End Edit capture, I/O/S/F seek keys,
  W/E/R speed control
- Filtered-copy building; verified **-91dB** silence in mute windows
- Movies **and TV episodes** editable in clearfin-web (episodes verified
  end-to-end on the live Pi: Bluey, 155 episodes, seasons 1–3; path mapping
  and remux confirmed working)
- tvOS: Abyss-styled home, detail page, vertical episode list, 5-column
  library grid, A–Z letter picker, profile switcher tab
- tvOS 3-layer parallax app icon + Top Shelf images
- Clearfin logo replacing the Jellyfin blob in-app (both platforms)
- Offline downloads with the filter choice baked in
- Build-progress UI instead of a silent stall
- Parental PIN gate on the Advanced menu, re-locking on background
- PIN entry masked (`SecureField`)
- tvOS sign-in security picker + unprotected-profile badges
- Deployed and running on the Pi as of 2026-09-04

### In progress
- **iOS target testing.** Never compiled before 2026-09-10. First build
  surfaced the `AVNavigationMarkersGroup` errors (now fixed). Expect more.
  Nothing iOS-specific has been visually reworked — it is essentially stock
  Swiftfin with Clearfin naming, the new primary icon, and the shared
  filtering/offline code.

### Broken / unresolved
- **tvOS chapters still not appearing.** `navigationMarkerGroups` wiring was
  written and compiles, but was **never confirmed working on device**. The
  server definitely has the data (Frozen: 16 chapters, Frozen II: 20).
- **iOS alternate app icons are still Jellyfin's** — ~24 imagesets
  (`AppIcon-{light,dark,invertedLight,invertedDark}-{blue,green,jellyfin,
  orange,red,yellow}`). Home screen is correct; Settings → App Icon is not.
- **Bluey S1/S2 episodes are misnamed** (~104 files). No title tags, no
  chapters, no subtitles to match against. Title-card OCR was attempted —
  `blueyframes/` holds 12 sample frames — but frame sampling was too coarse
  (28s→32s gap missed the card). Dead end so far.
- **48-hour Pi cleanup job never built.** Filtered copies, review previews,
  and download-only copies accumulate on the SSD forever. Should distinguish
  the three kinds.
- **`PrivacyInfo.xcprivacy` missing.** Needed before wider distribution.
- **iOS version still 1.0 (1)** while tvOS is 1.4.1 (70).
- **Intro Skipper** — explicitly back-burnered by the owner.
- `ClearFinService.baseURLString` hardcoded; app is LAN-only.

### Open product questions
- **App rename to "Jellyskipper" — undecided, explicitly on hold.** If
  revisited, the owner chose **full scope**: bundle ID, `clearfin-web`, the
  Pi's Docker service, the workspace folder, and ~254 code references across
  55 files. Two checks were flagged and **not yet done**: (1) Jellyfin's
  trademark policy on third-party naming — any "Jelly-" or "-fin"
  construction is the risky category, which covers both current and proposed
  names; (2) an App Store name search, since "Clearfin" was already rejected
  once for a conflict. Changing the bundle ID means a new App Store Connect
  record, re-inviting TestFlight testers, and the existing install becoming a
  separate app with no saved users, PINs, or downloads.

---

## 10. WHAT WAS ABOUT TO HAPPEN NEXT

Michael was mid-cycle on **getting the iOS app running on his iPhone**. The
immediate loop is: build the `Swiftfin` scheme → paste errors → fix →
repeat. Two `AVNavigationMarkersGroup` errors were just fixed and a rebuild
had not yet been reported.

Once it builds, the areas most likely to be genuinely broken (as opposed to
merely unstyled) are: offline downloads, the filtered/original prompt, and
the profile PIN flow — all shared code that has only ever been exercised on
the Apple TV.

He also has three standing offers he hasn't taken up:
1. Recolor or remove the 24 iOS alternate icons
2. Bump the iOS version to match tvOS
3. Regenerate the tvOS icon as a flat 2-layer stack instead of 3-layer

---

## 11. OPERATIONAL RUNBOOK

**Deploy clearfin-web** (from `/Users/michael/Developer/Clearfin`):
```bash
scp clearfin-web/app.py michaelcrosswhite@10.0.4.44:~/clearfin-web/app.py
scp clearfin-web/templates/index.html michaelcrosswhite@10.0.4.44:~/clearfin-web/templates/index.html
ssh michaelcrosswhite@10.0.4.44 'cd ~/clearfin-web && docker compose up -d --build'
```
`templates/` is bind-mounted → HTML changes are live on refresh.
`app.py` is baked into the image → needs the rebuild.
**Verify the scp landed before rebuilding** — this was silently skipped once
and produced a confusing "the code didn't change" rebuild:
```bash
ssh michaelcrosswhite@10.0.4.44 'grep -c "api/series" ~/clearfin-web/app.py'
```
The restart kills any in-flight ffmpeg build and drops active streams. Don't
run it while someone is watching. It does not touch the scoreboard.

**Verifying against the live server:** the Jellyfin web UI at
`http://10.0.4.44:8096` stores credentials in `localStorage` under
`jellyfin_credentials`. Reading the `AccessToken` from there and calling the
API directly from the browser console is the fastest way to check what the
server actually holds — this is how the chapter and episode-path questions
were settled. **Verify against the server before theorising.**

---

## 12. WORKING STYLE NOTES

- Michael tests on a **tvOS 26.5 Apple TV 4K simulator** and a real Apple TV,
  and gives feedback as screenshots. He is a sharp visual critic — expect
  several rounds on any layout change and expect him to notice small things
  (icon stroke weight, negative space, a box around text).
- He values being told when something is a bad idea. He explicitly asked for
  a mentor who does not sugarcoat and who tests ideas until they're
  bulletproof. He has caught real security holes himself (the settings PIN
  bypass, the visible PIN) — take his bug reports seriously and look for the
  *structural* version of the problem, not just the instance.
- Keep responses tight. Answer the exact question first. Don't expand scope
  without asking.
- He is Reformed Baptist; the content filtering is for his family. The Kids
  profile is the whole point of the project — treat anything that weakens it
  as a serious bug, not a papercut.
