//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Defaults
import FactoryKit
import JellyfinAPI
import SwiftUI

/// The screen for a "home videos" library: every video in one oldest-first
/// grid, whatever folder it sits in, with a year bar in place of the letter bar.
/// Videos in a "Special" folder, or tagged "Hidden" from the web page, are kept
/// out of that grid and only appear when "Special" is chosen on the bar.
/// Collections made on the web page are listed above the grid. A collection's
/// subcategories (trips, birthday parties and so on) each show as one cover,
/// which opens that group's videos.
struct HomeMoviesView: View {

    let parent: BaseItemDto

    @Router
    private var router

    #if os(iOS)
    @StateObject
    private var share = HomeMovieShare()
    #endif

    @State
    private var videos: [BaseItemDto] = []
    @State
    private var collections: [HomeMovieCollection] = []
    @State
    private var selectedCollectionID: String?
    @State
    private var selectedYear: Int?
    @State
    private var showsSpecial = false
    @State
    private var openGroupName: String?
    @State
    private var isLoading = true
    @State
    private var loadError: String?

    private var everydayVideos: [BaseItemDto] {
        videos.filter { !$0.isSpecialHomeMovie }
    }

    private var hasSpecialVideos: Bool {
        videos.contains(where: \.isSpecialHomeMovie)
    }

    private var years: [Int] {
        Set(everydayVideos.compactMap(\.homeMovieYear)).sorted(by: >)
    }

    private var selectedCollection: HomeMovieCollection? {
        collections.first { $0.id == selectedCollectionID }
    }

    private var showsCovers: Bool {
        filteredVideos.contains { groupName(of: $0).isNotEmpty }
    }

    /// The group that is open, unless it has since been renamed or removed.
    private var openGroup: String? {
        guard let openGroupName, filteredVideos.contains(where: { groupName(of: $0) == openGroupName })
        else { return nil }
        return openGroupName
    }

    private var visibleVideos: [BaseItemDto] {
        guard let openGroup else { return filteredVideos }
        return filteredVideos.filter { groupName(of: $0) == openGroup }
    }

    private var filteredVideos: [BaseItemDto] {
        if showsSpecial {
            return videos.filter(\.isSpecialHomeMovie)
        }
        if let selectedCollection {
            return everydayVideos.filter { selectedCollection.contains($0) }
        }
        guard let selectedYear else { return everydayVideos }
        return everydayVideos.filter { $0.homeMovieYear == selectedYear }
    }

    /// The server records a video's subcategory as a tag naming the collection
    /// and the group, such as "Vacation: Laguna Beach 2025".
    private func groupName(of video: BaseItemDto) -> String {
        guard !showsSpecial, let selectedCollection else { return "" }
        let prefix = "\(selectedCollection.name): "
        return video.tags?.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) } ?? ""
    }

    private var sections: [(title: String, videos: [BaseItemDto])] {
        var titles: [String] = []
        var grouped: [String: [BaseItemDto]] = [:]

        for video in visibleVideos {
            let title = groupName(of: video)
            if grouped[title] == nil {
                titles.append(title)
            }
            grouped[title, default: []].append(video)
        }

        return titles.map { ($0, grouped[$0] ?? []) }
    }

    /// Videos play in the order they are listed: group by group, then any that
    /// belong to none.
    private var playOrder: [BaseItemDto] {
        let groups = sections
        return (groups.filter(\.title.isNotEmpty) + groups.filter(\.title.isEmpty)).flatMap(\.videos)
    }

    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: UIDevice.isTV ? 380 : 160), spacing: UIDevice.isTV ? 40 : 12, alignment: .top)]
    }

    var body: some View {
        Group {
            if isLoading {
                ProgressView()
            } else if let loadError {
                VStack(spacing: 20) {
                    Text(loadError)
                    Button("Try Again") {
                        Task { await load() }
                    }
                }
            } else if videos.isEmpty {
                Text("No home movies yet")
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 0) {
                    grid
                    yearBar
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(iOS)
            .homeMovieShare(share)
        #endif
            .task {
                // Reloaded on each visit so changes made on the web page show up.
                await load()
            }
    }

    private var grid: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: UIDevice.isTV ? 40 : 16) {
                if collections.isNotEmpty {
                    collectionBar
                }

                if openGroup != nil {
                    Button {
                        openGroupName = nil
                    } label: {
                        Label("Back to \(selectedCollection?.name ?? "Collection")", systemImage: "chevron.left")
                            .font(.headline)
                    }
                    .buttonStyle(.bordered)
                }

                Button {
                    play(playOrder, startingAt: 0, resume: false)
                } label: {
                    Label(
                        showsSpecial ? "Play All Special"
                            : openGroup.map { "Play All \($0)" }
                            ?? selectedCollection.map { "Play All \($0.name)" }
                            ?? selectedYear.map { "Play All \(String($0))" }
                            ?? "Play All",
                        systemImage: "play.fill"
                    )
                    .font(.headline)
                    .padding(.horizontal, UIDevice.isTV ? 20 : 4)
                }
                .buttonStyle(.bordered)

                if showsCovers, openGroup == nil {
                    groupCovers
                } else {
                    ForEach(sections, id: \.title) { section in
                        if section.title.isNotEmpty {
                            Text(section.title)
                                .font(.title3.weight(.bold))
                                .accessibilityAddTraits(.isHeader)
                        }

                        videoGrid(section.videos)
                    }
                }
            }
            .padding(UIDevice.isTV ? 40 : 16)
        }
        .focusSection()
        // Opening or closing a group starts again from the top.
        .id(openGroup)
        #if os(tvOS)
            // The remote's back button closes the group before leaving the screen.
                .onExitCommand(perform: openGroup == nil ? nil : { openGroupName = nil })
        #endif
    }

    private func videoGrid(_ list: [BaseItemDto]) -> some View {
        LazyVGrid(columns: columns, spacing: UIDevice.isTV ? 50 : 16) {
            ForEach(list, id: \.id) { video in
                tile(video)
            }
        }
    }

    /// One cover for each group, then any videos that belong to none.
    @ViewBuilder
    private var groupCovers: some View {
        let groups = sections.filter(\.title.isNotEmpty)
        let loose = sections.first { $0.title.isEmpty }?.videos ?? []

        LazyVGrid(columns: columns, spacing: UIDevice.isTV ? 50 : 16) {
            ForEach(groups, id: \.title) { group in
                groupCover(group.title, videos: group.videos)
            }
        }

        if loose.isNotEmpty {
            videoGrid(loose)
        }
    }

    private func groupCover(_ title: String, videos: [BaseItemDto]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                openGroupName = title
            } label: {
                // From the middle of the group, past the drive or the setting up.
                PosterImage(item: videos[videos.count / 2], type: .landscape, size: .medium)
                    .overlay(alignment: .bottomTrailing) {
                        badge(videos.count == 1 ? "1 video" : "\(videos.count) videos")
                    }
            }
            #if os(tvOS)
            .buttonStyle(.card)
            #else
            .buttonStyle(.plain)
            #endif
            .accessibilityLabel("\(title), \(videos.count) videos")

            Text(title)
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.caption.monospacedDigit().weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 6))
            .padding(8)
    }

    private var collectionBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: UIDevice.isTV ? 30 : 8) {
                ForEach(collections) { collection in
                    Button {
                        // Choosing the same collection again clears it.
                        selectedCollectionID = selectedCollectionID == collection.id ? nil : collection.id
                        openGroupName = nil
                        selectedYear = nil
                        showsSpecial = false
                    } label: {
                        Text(collection.name)
                            .lineLimit(1)
                            .font(.headline)
                            .foregroundStyle(selectedCollectionID == collection.id ? Color.clearfinAccent : Color.primary)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityAddTraits(selectedCollectionID == collection.id ? .isSelected : [])
                }
            }
            .padding(.vertical, UIDevice.isTV ? 20 : 0)
        }
        .focusSection()
    }

    private func tile(_ video: BaseItemDto) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                let list = playOrder
                let index = list.firstIndex { $0.id == video.id } ?? 0
                play(list, startingAt: index, resume: true)
            } label: {
                PosterImage(item: video, type: .landscape, size: .medium)
                    .overlay(alignment: .bottomTrailing) {
                        if let length = video.homeMovieLength {
                            badge(length)
                        }
                    }
            }
            #if os(tvOS)
            .buttonStyle(.card)
            #else
            .buttonStyle(.plain)
            .contextMenu {
                if HomeMovieShare.isAllowed {
                    Button("Share", systemImage: "square.and.arrow.up") {
                        share.start(video)
                    }
                }
            }
            #endif

            Text(video.homeMovieTitle)
                .font(.footnote)
                .lineLimit(1)

            Text(video.homeMovieSubtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var yearBar: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: UIDevice.isTV ? 12 : 4) {
                yearButton("All", isSelected: selectedYear == nil && selectedCollectionID == nil && !showsSpecial) {
                    selectedCollectionID = nil
                    openGroupName = nil
                    selectedYear = nil
                    showsSpecial = false
                }

                ForEach(years, id: \.self) { year in
                    yearButton(String(year), isSelected: selectedYear == year) {
                        // Choosing the same year again clears it.
                        selectedYear = selectedYear == year ? nil : year
                        selectedCollectionID = nil
                        showsSpecial = false
                    }
                }

                if hasSpecialVideos {
                    yearButton("Special", isSelected: showsSpecial) {
                        showsSpecial.toggle()
                        selectedCollectionID = nil
                        selectedYear = nil
                    }
                }
            }
            .padding(.vertical, UIDevice.isTV ? 40 : 16)
            .padding(.horizontal, UIDevice.isTV ? 20 : 4)
        }
        .frame(width: UIDevice.isTV ? 240 : 72)
        .focusSection()
    }

    private func yearButton(_ title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .font(UIDevice.isTV ? .system(size: 26, weight: .semibold) : .footnote.weight(.semibold))
                .foregroundStyle(isSelected ? Color.clearfinAccent : Color.primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, UIDevice.isTV ? 0 : 6)
        }
        #if os(iOS)
        .buttonStyle(.plain)
        #endif
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func play(_ list: [BaseItemDto], startingAt index: Int, resume: Bool) {
        guard list.indices.contains(index) else { return }

        var provider = HomeMovieQueue.provider(for: list[index])

        if !resume {
            provider = provider.modifyingItem {
                $0.userData?.playbackPositionTicks = 0
            }
        }

        router.route(
            to: .videoPlayer(
                provider: provider,
                queue: HomeMovieQueue(items: list)
            )
        )
    }

    private func load() async {
        guard let userSession = Container.shared.currentUserSession(), let parentID = parent.id else { return }

        isLoading = videos.isEmpty
        loadError = nil

        var parameters = Paths.GetItemsParameters()
        parameters.userID = userSession.user.id
        parameters.parentID = parentID
        parameters.isRecursive = true
        parameters.includeItemTypes = [.video]
        parameters.fields = .MinimumFields.appending(.path).appending(.tags)
        parameters.enableUserData = true

        do {
            let response = try await userSession.client.send(Paths.getItems(parameters: parameters))

            let all = response.value.items ?? []

            // The same clip can sit in two folders; show it once. Hidden and
            // Special copies go first so hiding one hides the clip.
            var seen: Set<String> = []
            videos = (all.filter(\.isSpecialHomeMovie) + all.filter { !$0.isSpecialHomeMovie })
                .filter { seen.insert($0.homeMovieClipKey).inserted }
                .sorted { ($0.premiereDate ?? .distantPast) < ($1.premiereDate ?? .distantPast) }
            collections = await loadCollections(of: all, session: userSession)
        } catch {
            if videos.isEmpty {
                loadError = "Couldn't load home movies."
            }
        }

        isLoading = false
    }

    /// The collections made on the web page. A problem here only costs the
    /// collection buttons, never the videos.
    private func loadCollections(of videos: [BaseItemDto], session: UserSession) async -> [HomeMovieCollection] {
        var parameters = Paths.GetItemsParameters()
        parameters.userID = session.user.id
        parameters.isRecursive = true
        parameters.includeItemTypes = [.boxSet]
        parameters.tags = ["Clearfin Home"]
        parameters.sortBy = [.sortName]

        guard let boxes = try? await session.client.send(Paths.getItems(parameters: parameters)).value.items else { return [] }

        let keysByID = Dictionary(videos.compactMap { video in video.id.map { ($0, video.homeMovieClipKey) } }) { first, _ in first }
        var result: [HomeMovieCollection] = []

        for box in boxes {
            guard let id = box.id else { continue }
            var members = Paths.GetItemsParameters()
            members.userID = session.user.id
            members.parentID = id

            let items = try? await session.client.send(Paths.getItems(parameters: members)).value.items
            let keys = Set((items ?? []).compactMap { $0.id.flatMap { keysByID[$0] } })

            if keys.isNotEmpty {
                result.append(HomeMovieCollection(id: id, name: box.displayTitle, clipKeys: keys))
            }
        }

        return result
    }
}

private struct HomeMovieCollection: Identifiable {

    let id: String
    let name: String
    let clipKeys: Set<String>

    func contains(_ video: BaseItemDto) -> Bool {
        clipKeys.contains(video.homeMovieClipKey)
    }
}

private extension BaseItemDto {

    var isSpecialHomeMovie: Bool {
        tags?.contains("Hidden") == true ||
            path?.split(separator: "/").dropLast().contains { $0.caseInsensitiveCompare("Special") == .orderedSame } == true
    }

    var homeMovieClipKey: String {
        "\(name ?? "")|\(premiereDate?.timeIntervalSince1970 ?? 0)|\(runTimeTicks ?? 0)"
    }

    var homeMovieYear: Int? {
        premiereDate.map { Calendar.current.component(.year, from: $0) } ?? productionYear
    }

    /// Camera filenames such as "MVI_8471" or "3W1B8542" say nothing; show the date instead.
    var isCameraFilename: Bool {
        displayTitle.range(
            of: #"^[A-Z0-9_]{0,8}[0-9]{3,}(_[0-9]+)?$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    var homeMovieTitle: String {
        guard isCameraFilename, let premiereDate else { return displayTitle }
        return premiereDate.formatted(date: .abbreviated, time: .omitted)
    }

    var homeMovieSubtitle: String {
        guard let premiereDate else { return " " }
        return isCameraFilename
            ? premiereDate.formatted(date: .omitted, time: .shortened)
            : premiereDate.formatted(date: .abbreviated, time: .omitted)
    }

    var homeMovieLength: String? {
        guard let runTimeTicks, runTimeTicks > 0 else { return nil }
        let seconds = runTimeTicks / 10_000_000
        let (hours, minutes, rest) = (seconds / 3600, seconds / 60 % 60, seconds % 60)
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, rest)
            : String(format: "%d:%02d", minutes, rest)
    }
}
