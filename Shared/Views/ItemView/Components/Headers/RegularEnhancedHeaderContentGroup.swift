//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import JellyfinAPI
import SwiftUI

extension ItemView {

    struct RegularEnhancedHeaderContentGroup: ContentGroup {

        let id: String = ItemView.Component.header
        let provider: ItemContentGroupProvider

        func body(with viewModel: Empty) -> Body {
            Body(provider: provider)
        }

        struct Body: View {

            @ObservedObject
            var provider: ItemContentGroupProvider

            @StoredValue(.User.itemViewAttributes)
            private var attributes

            private let headerAspectRatio = 2.0

            #if !os(tvOS)
            private var headerImageItem: BaseItemDto {
                if provider.item.type == .person || provider.item.type == .musicArtist,
                   let randomItem = provider.randomBackdropItem
                {
                    randomItem
                } else {
                    provider.item
                }
            }
            #endif

            private var logoHeight: CGFloat {
                UIDevice.isTV ? 100 : 70
            }

            @ViewBuilder
            private var logo: some View {
                ImageView(
                    provider.item.imageSource(
                        .logo,
                        environment: ImageSourceOptions(maxHeight: logoHeight)
                    )
                )
                .image { image in
                    image
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(height: logoHeight)
                }
                .placeholder { _ in
                    EmptyView()
                }
                .failure {
                    Text(provider.item.displayTitle)
                        .fixedSize(horizontal: false, vertical: true)
                        .font(.largeTitle)
                        .fontWeight(.semibold)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .foregroundStyle(.primary)
                }
                .accessibilityLabel(provider.item.displayTitle)
                .accessibilityRemoveTraits(.isImage)
            }

            #if os(tvOS)
            // Shared with the episode list so both align to the same left
            // edge — see ClearfinTheme.detailContentInset.
            private let posterDisplayWidth = ClearfinTheme.detailPosterWidth
            private let bannerHeight: CGFloat = 420

            private var backdropImageItem: BaseItemDto {
                if provider.item.type == .person || provider.item.type == .musicArtist,
                   let randomItem = provider.randomBackdropItem
                {
                    randomItem
                } else {
                    provider.item
                }
            }

            // A contained backdrop strip at the top — like Jellyfin web —
            // instead of a permanent full-screen image behind everything.
            // It fades into solid black at the bottom so it reads as a
            // banner, not competing with the poster/text below it.
            @ViewBuilder
            private var backdropBanner: some View {
                ZStack(alignment: .bottomTrailing) {
                    ImageView(backdropImageItem.landscapeImageSources(
                        environment: .init(maxWidth: 1920)
                    ))
                    .failure {
                        Color.black
                    }
                    .aspectRatio(contentMode: .fill)
                    // Crop from the top rather than the centre.
                    //
                    // A 16:9 backdrop filling a 420pt strip has to lose a lot
                    // of height, and SwiftUI crops equally from both edges by
                    // default — which takes the subject's head off, since
                    // that's usually near the top of the frame. Anchoring to
                    // the top keeps faces and titles in shot and drops the
                    // floor instead, which is almost always the throwaway
                    // part of a backdrop.
                    .frame(maxWidth: .infinity, alignment: .top)
                    .frame(height: bannerHeight, alignment: .top)
                    .clipped()

                    logo
                        .padding(EdgeInsets.edgePadding)
                }
                .frame(height: bannerHeight)
                .overlay(alignment: .bottom) {
                    LinearGradient(
                        colors: [.clear, .black],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: bannerHeight * 0.65)
                }
                .accessibilityHidden(true)
            }

            @ViewBuilder
            private var poster: some View {
                PosterImage(
                    item: provider.item,
                    type: .portrait,
                    size: .custom(width: 2000)
                )
                .frame(width: posterDisplayWidth)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .shadow(color: .black.opacity(0.5), radius: 24, y: 12)
                // Claim less vertical space than the poster actually draws.
                //
                // At 480pt wide a 2:3 poster is 720pt tall, while the text
                // beside it is only ~250pt — so the poster was dictating the
                // header's height and leaving a huge gap before the season
                // tabs. The reference instead runs the episode list alongside
                // the poster.
                //
                // A `.frame` shrinks the *layout* footprint without clipping,
                // so the artwork still renders full size and simply overflows
                // downward. That's safe here precisely because everything
                // below is indented past the poster column, leaving an empty
                // left margin for it to spill into.
                .frame(height: ClearfinTheme.detailPosterLayoutHeight, alignment: .top)
            }

            // Poster on the left as the dominant image, metadata/actions on
            // the right with the icon row pinned to the top-right next to
            // the title — sitting on a solid dark background below a
            // contained backdrop banner, matching the Jellyfin web
            // reference layout rather than the old full-screen cinematic
            // hero with content overlaid on top of it.
            @ViewBuilder
            private var tvOSOverlay: some View {
                VStack(alignment: .leading, spacing: 0) {
                    backdropBanner

                    HStack(alignment: .top, spacing: ClearfinTheme.detailPosterGutter) {
                        poster

                        VStack(alignment: .leading, spacing: 20) {
                            HStack(alignment: .center, spacing: EdgeInsets.edgePadding) {
                                VStack(alignment: .leading) {
                                    if let parentID = provider.item.parentRootID, let parentTitle = provider.item.parentTitle {
                                        ParentButton(title: parentTitle, id: parentID)
                                    }

                                    Text(provider.item.displayTitle)
                                        .font(.title)
                                        .fontWeight(.bold)
                                        .lineLimit(2)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                // One evenly-spaced row of icons.
                                //
                                // The gap here has to match ActionButtonHStack's
                                // own internal spacing, otherwise play sits at a
                                // different distance from the checkmark than the
                                // checkmark does from the heart. The fixed 260pt
                                // width is gone too — it sized a labelled pill,
                                // and an icon should size to its content.
                                HStack(alignment: .center, spacing: ClearfinTheme.actionButtonSpacing) {
                                    if provider.item.presentPlayButton {
                                        PlayButton(provider: provider, iconOnly: true)
                                    }

                                    ItemView.ActionButtonHStack(provider: provider)
                                }
                            }

                            HStack(alignment: .top) {
                                ItemView.AttributesHStack(
                                    attributes: attributes,
                                    item: provider.item,
                                    selectedMediaSource: provider.mediaPlayerItemProvider?.mediaSource,
                                    alignment: .leading
                                )

                                MetadataHStack(item: provider.item)
                            }
                            .foregroundStyle(.secondary)

                            ItemView.Description(item: provider.item)
                        }
                        .padding(.top, 10)
                    }
                    .edgePadding(.horizontal)
                    .padding(.top, 30)
                    .padding(.bottom, 40)
                    .frame(maxWidth: .infinity)
                    .background(Color.black)
                }
                .focusSection()
            }
            #endif

            @ViewBuilder
            private var overlay: some View {
                HStack(alignment: .bottom, spacing: EdgeInsets.edgePadding) {
                    VStack(alignment: .center, spacing: UIDevice.isTV ? 30 : 5) {
                        VStack(alignment: .leading) {
                            if let parentID = provider.item.parentRootID, let parentTitle = provider.item.parentTitle {
                                ParentButton(title: parentTitle, id: parentID)
                            }

                            logo
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        if provider.item.presentPlayButton {
                            PlayButton(provider: provider)
                        }

                        ItemView.ActionButtonHStack(provider: provider)
                    }
                    .frame(width: UIDevice.isTV ? 450 : 300)

                    VStack(alignment: .leading, spacing: 10) {
                        ItemView.Description(item: provider.item)

                        HStack(alignment: .top) {
                            ItemView.AttributesHStack(
                                attributes: attributes,
                                item: provider.item,
                                selectedMediaSource: provider.mediaPlayerItemProvider?.mediaSource,
                                alignment: .leading
                            )

                            MetadataHStack(item: provider.item)
                        }
                        .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                }
                #if os(tvOS)
                .focusSection()
                #else
                .edgePadding(.bottom)
                .background(
                    alignment: .bottom,
                    extendedBy: .init(horizontal: EdgeInsets.edgePadding)
                ) {
                    Rectangle()
                        .fill(Material.ultraThin)
                        .mask(gradient: .eased(.easeOut)) {
                            (location: 0, opacity: 0)
                            (location: 1, opacity: 1)
                        }
                }
                #endif
            }

            #if !os(tvOS)
            private func resolveColor(from image: UIImage, binding: Binding<Color>) {
                Task.detached(priority: .utility) {
                    guard let color = image.interestingColor() else { return }

                    await MainActor.run {
                        binding.wrappedValue = color
                    }
                }
            }
            #endif

            var body: some View {
                #if os(tvOS)
                // No outer horizontal padding here — the backdrop banner
                // inside `tvOSOverlay` needs to stay full-bleed edge to
                // edge; the content section pads itself.
                tvOSOverlay
                    .colorScheme(.dark)
                #else
                AlternateLayoutView(alignment: .bottom) {
                    Color.clear
                        .aspectRatio(headerAspectRatio, contentMode: .fit)
                } content: {
                    overlay
                        .edgePadding(.horizontal)
                        .frame(maxWidth: .infinity)
                        .colorScheme(.dark)
                }
                .backgroundParallaxHeader(multiplier: 0.3) {
                    StateAdapter(initialValue: Color.secondarySystemFill) { resolvedColor in
                        AlternateLayoutView {
                            Color.clear
                        } content: {
                            ImageView(headerImageItem.landscapeImageSources(environment: .init(maxWidth: 1920)))
                                .image { (image: UIImage) in
                                    Image(uiImage: image)
                                        .resizable()
                                        .aspectRatio(1.77, contentMode: .fill)
                                        .onAppear {
                                            resolveColor(from: image, binding: resolvedColor)
                                        }
                                }
                        }
                        .aspectRatio(headerAspectRatio, contentMode: .fit)
                        .bottomEdgeGradient(bottomColor: resolvedColor.wrappedValue)
                        .accessibilityHidden(true)
                    }
                }
                #endif
            }
        }
    }
}
