//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI

/// Clearfin's visual design tokens.
///
/// DECISION (2026-08): these values are ported from the Abyss theme for
/// Jellyfin (https://github.com/AumGupta/abyss-jellyfin, MIT), which the
/// user chose as the target look. Abyss is CSS and cannot be applied to a
/// SwiftUI app directly, so the *values* were read out of `abyss.css` and
/// re-expressed here natively. Keeping them in one file means a future
/// retheme is a single edit rather than a hunt through every view.
///
/// Where a CSS concept has no clean SwiftUI equivalent (Google Sans,
/// `backdrop-filter`) the closest native behaviour is used and noted.
enum ClearfinTheme {

    // MARK: - Colour

    /// Near-white accent. Abyss `--abyss-accent: 245, 245, 247`.
    ///
    /// Used for highlights, active states and progress fills. Deliberately
    /// not a saturated colour — the theme's character comes from contrast
    /// and blur rather than hue.
    static let accent = Color(red: 245 / 255, green: 245 / 255, blue: 247 / 255)

    /// Text/iconography drawn *on top of* `accent`. Abyss uses `#121212`.
    ///
    /// This pairing is the theme's signature: a focused element flips to a
    /// solid near-white fill with near-black content on it.
    static let onAccent = Color(red: 0x12 / 255, green: 0x12 / 255, blue: 0x12 / 255)

    /// Tint behind frosted surfaces. Abyss `--abyss-glass-tint: 42, 42, 42`
    /// at 0.69 alpha.
    static let glassTint = Color(red: 42 / 255, green: 42 / 255, blue: 42 / 255)
    static let glassTintOpacity: Double = 0.69

    /// Hairline border on glass surfaces — `rgba(245, 245, 247, 0.2)`.
    static let hairline = accent.opacity(0.2)

    /// Pill background for counts and badges — `--abyss-indicator: 55, 55, 55`.
    static let indicator = Color(red: 55 / 255, green: 55 / 255, blue: 55 / 255).opacity(0.8)

    /// Favourite heart — the one genuinely saturated colour in the theme.
    static let favorite = Color(red: 249 / 255, green: 38 / 255, blue: 114 / 255)

    /// Resting fill for buttons. Abyss `.raised`: `rgba(40, 40, 40, 0.8)`.
    ///
    /// Flat, not a material — no blur, no vibrancy, no gloss.
    static let raised = Color(red: 40 / 255, green: 40 / 255, blue: 40 / 255).opacity(0.8)

    // MARK: - Buttons

    /// Spacing between action icons on the item detail page.
    ///
    /// Shared so play, played, favourite, trailers and more sit at equal
    /// distances. Previously the header used one value and the action row
    /// another, which made the gap after the play button visibly different
    /// from the gaps between everything else.
    static let actionButtonSpacing: CGFloat = 30

    /// Corner radius for buttons.
    ///
    /// Small on purpose. Abyss's `--abyss-radius` is 12px and it reserves
    /// fully-round pills for tab bars only — buttons stay rectangular.
    static let buttonRadius: CGFloat = 8

    // MARK: - Shape

    /// Abyss `--abyss-radius: 12px`, applied to most surfaces.
    static let radius: CGFloat = 12

    /// Larger panels: drawers, dialogs, detail posters.
    static let radiusLarge: CGFloat = 24

    /// Largest containers — the floating sidebar and settings panels.
    static let radiusPanel: CGFloat = 32

    // MARK: - Motion

    /// Abyss `--abyss-ease: cubic-bezier(0.16, 1, 0.3, 1)` at 0.37s.
    ///
    /// A pronounced ease-out: fast start, long soft settle. SwiftUI has no
    /// direct cubic-bezier initialiser for `Animation`, so this uses the
    /// closest built-in curve at the same duration.
    static let ease: Animation = .easeOut(duration: 0.37)

    /// Abyss `--abyss-ease-snappy: cubic-bezier(0.4, 0, 0.2, 1)` at 0.18s.
    static let easeSnappy: Animation = .easeInOut(duration: 0.18)

    // MARK: - Detail page layout

    #if os(tvOS)
    /// Width of the poster column on item detail pages.
    ///
    /// Measured off the Abyss reference: the poster occupies 25.1% of the
    /// screen width, which is 482pt at 1080p. The artwork is meant to be the
    /// dominant element on the page, and at the previous 340 it read as an
    /// afterthought beside the text.
    static let detailPosterWidth: CGFloat = 480

    /// Gap between the poster and the content beside it.
    ///
    /// Sized so content begins at 32.3% of screen width, matching the
    /// reference (480 poster + 88 gutter + 50 edge padding ≈ 620pt).
    static let detailPosterGutter: CGFloat = 88

    /// Vertical space the poster claims in the header's layout.
    ///
    /// Intentionally far less than the poster's drawn height (480pt wide at
    /// 2:3 is 720pt tall). The poster renders full size and overflows into
    /// the empty left margin beside the season tabs and episode list, which
    /// is how the reference gets its episodes to sit alongside the artwork
    /// instead of far below it.
    ///
    /// Sized to roughly the height of the text column next to it, so the
    /// header ends where the description ends.
    static let detailPosterLayoutHeight: CGFloat = 300

    /// Extra trailing inset on content below the header.
    ///
    /// Without it the episode rows run almost to the screen edge, giving
    /// long unreadable lines of description. The reference stops its rows at
    /// 94.8% of screen width.
    static let detailContentTrailingInset: CGFloat = 50

    /// How far content below the header must be inset to line up with the
    /// description rather than the poster.
    ///
    /// Abyss keeps the poster in its own column and aligns *everything*
    /// else — title, description, season tabs, episode list — to a single
    /// left edge beside it. Sharing this value means the header and the
    /// episode list can't drift apart; hardcoding it in both places is
    /// exactly how that alignment rots.
    static var detailContentInset: CGFloat {
        detailPosterWidth + detailPosterGutter
    }
    #endif

    // MARK: - Backdrop

    /// Abyss dims item backdrops with
    /// `blur(23px) saturate(120%) contrast(120%) brightness(25%)`.
    ///
    /// The brightness clamp is the important part: the backdrop is
    /// atmosphere, never something text has to compete with.
    static let backdropBlurRadius: CGFloat = 23
    static let backdropBrightness: Double = 0.25
    static let backdropSaturation: Double = 1.2
}

// MARK: - Surfaces

extension View {

    /// Abyss's frosted panel: blurred tint, hairline border, soft shadow.
    ///
    /// `backdrop-filter` blurs whatever sits *behind* an element; SwiftUI's
    /// `.ultraThinMaterial` is the native equivalent and is used here rather
    /// than a manual blur, so it picks up system vibrancy correctly.
    func clearfinGlass(cornerRadius: CGFloat = ClearfinTheme.radiusLarge) -> some View {
        background {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(ClearfinTheme.glassTint.opacity(ClearfinTheme.glassTintOpacity))
                }
        }
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .stroke(ClearfinTheme.hairline, lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .shadow(color: .black.opacity(0.1), radius: 30, y: 4)
    }

    /// Applies Abyss's backdrop treatment to a background image.
    ///
    /// Kept as one modifier so every screen dims backdrops identically —
    /// inconsistency here was the specific complaint that the backdrop
    /// "interfered with the text" on the detail page.
    func clearfinBackdrop() -> some View {
        blur(radius: ClearfinTheme.backdropBlurRadius)
            .saturation(ClearfinTheme.backdropSaturation)
            // CSS `brightness(25%)` multiplies each channel by 0.25, but
            // SwiftUI's `.brightness()` *adds* a constant — they are not the
            // same operation and using it here would crush midtones to black.
            // Compositing black at 75% is the true multiplicative equivalent.
            .overlay(Color.black.opacity(1 - ClearfinTheme.backdropBrightness))
            .clipped()
    }
}
