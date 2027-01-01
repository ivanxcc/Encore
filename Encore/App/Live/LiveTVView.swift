import SwiftUI
import EncoreKit

enum LiveMetrics {
    #if os(tvOS)
    static let cardWidth: CGFloat = 330
    static let rowTile: CGFloat = 132
    #elseif os(macOS)
    static let cardWidth: CGFloat = 212
    static let rowTile: CGFloat = 84
    #else
    static let cardWidth: CGFloat = 164
    static let rowTile: CGFloat = 84
    #endif
}

/// Live TV: the guide. What's on every channel, now and next; one press and it's on.
struct LiveTVView: View {
    @EnvironmentObject private var app: AppModel
    @EnvironmentObject private var live: LiveTVModel
    @EnvironmentObject private var playback: PlaybackCenter
    @State private var category: String?
    #if os(iOS)
    @State private var query = ""
    @Environment(\.horizontalSizeClass) private var width
    #endif

    var body: some View {
        content
            .onAppear { live.refresh() }
            #if os(iOS)
            .searchable(text: $query, prompt: "Channels")
            #endif
            #if !os(tvOS)
            // On Apple TV the section's own label is enough, and the guide needs the room.
            .pageTitle("Live TV")
            #endif
    }

    @ViewBuilder private var content: some View {
        if live.channels.isEmpty {
            ScrollView { emptyPage.padding(.vertical, 24) }
        } else {
            #if os(iOS)
            if width == .compact {
                GuideList(channels: shown, category: $category, showsFilter: !isSearching) { playback.watch($0) }
                    .refreshable { live.refresh(force: true) }
            } else {
                GuideBoard(channels: shown, category: $category, showsFilter: !isSearching) { playback.watch($0) }
            }
            #else
            GuideBoard(channels: shown, category: $category) { playback.watch($0) }
            #endif
        }
    }

    private var shown: [LiveChannel] {
        #if os(iOS)
        if isSearching { return live.search(query) }
        #endif
        return live.guideChannels(in: category.flatMap { live.guideCategories.contains($0) ? $0 : nil })
    }

    #if os(iOS)
    private var isSearching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }
    #endif

    @ViewBuilder private var emptyPage: some View {
        if live.failed {
            VStack(spacing: 24) {
                ContentUnavailableView("Couldn't Load Channels", systemImage: "wifi.exclamationmark",
                                       description: Text("Your live TV add-on didn't answer."))
                Button("Try Again") { live.refresh(force: true) }.pillButtonStyle(.primary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 60)
        } else if live.isLoading {
            ProgressView().frame(maxWidth: .infinity).padding(.top, 160)
        } else {
            ContentUnavailableView("No Channels", systemImage: "play.tv",
                                   description: Text(app.activeProfile?.isKids == true
                                                     ? "Your add-ons have no children's channels for this profile."
                                                     : "Your live TV add-on has no channels right now."))
                .frame(maxWidth: .infinity)
                .padding(.top, 60)
        }
    }
}

/// "All", then each category: a row of pills that scrolls sideways.
struct CategoryBar: View {
    let categories: [String]
    @Binding var selection: String?
    var inset: CGFloat = Theme.Metrics.edge

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                pill("All", nil)
                ForEach(categories, id: \.self) { pill($0, $0) }
            }
            .padding(.horizontal, inset)
            #if os(tvOS)
            .padding(.vertical, 20)   // room for the focus lift
            #endif
        }
        .scrollClipDisabled()
        .tvFocusSection()
    }

    private func pill(_ title: String, _ value: String?) -> some View {
        Button(title) { withAnimation(Theme.Motion.content) { selection = value } }
            .pillButtonStyle(.tab(selected: selection == value))
            .accessibilityAddTraits(selection == value ? .isSelected : [])
    }
}

/// A channel: its logo on a wide tile, and its name. Press to watch; hold for Favorites.
struct ChannelCard: View {
    let channel: LiveChannel
    @EnvironmentObject private var live: LiveTVModel
    @EnvironmentObject private var playback: PlaybackCenter

    var body: some View {
        let isEmpty = live.empty.contains(channel.id)
        let isFavorite = live.isFavorite(channel)
        VStack(alignment: .leading, spacing: 10) {
            Button { playback.watch(channel) } label: {
                ChannelTile(channel: channel)
                    .overlay(alignment: .topTrailing) {
                        if isFavorite {
                            Image(systemName: "star.fill")
                                .font(Theme.Fonts.cardSubtitle)
                                .foregroundStyle(.white.opacity(0.85))
                                .padding(10)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Metrics.cornerRadius, style: .continuous))
            }
            .cardButtonStyle()
            .contextMenu {
                Button { playback.watch(channel) } label: { Label("Watch", systemImage: "play.fill") }
                Button { live.toggleFavorite(channel) } label: {
                    isFavorite ? Label("Remove from Favorites", systemImage: "star.slash") : Label("Add to Favorites", systemImage: "star")
                }
            }
            .accessibilityLabel(channel.name)
            .accessibilityHint(isEmpty ? "Not on right now" : "")
            VStack(alignment: .leading, spacing: 2) {
                Text(channel.name)
                    .font(Theme.Fonts.cardTitle)
                    .foregroundStyle(Theme.Colors.secondary)
                    .lineLimit(1)
                if let line = isEmpty ? "Not on right now" : live.program(on: channel)?.title {
                    Text(line)
                        .font(Theme.Fonts.cardSubtitle)
                        .foregroundStyle(Theme.Colors.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .opacity(isEmpty ? 0.4 : 1)
    }
}

/// A channel's logo on a softly lit dark tile. Channel logos are drawn for dark backgrounds (many are plain
/// white), so the tile is never light; the light from above keeps a black one from disappearing.
struct ChannelTile: View {
    let channel: LiveChannel
    var maxPixel = 500

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(white: 0.235), Color(white: 0.125)], startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [.white.opacity(0.10), .clear], center: .top, startRadius: 0, endRadius: 260)
            GeometryReader { space in
                ChannelLogo(channel: channel, maxPixel: maxPixel)
                    .frame(width: space.size.width * 0.66, height: space.size.height * 0.62)
                    .frame(width: space.size.width, height: space.size.height)
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Metrics.cornerRadius, style: .continuous)
                .strokeBorder(.white.opacity(0.07), lineWidth: 1)
        }
    }
}

/// The logo alone, fading in over nothing (no grey box behind a see-through image); its name until then,
/// and for good if the add-on has no logo.
struct ChannelLogo: View {
    let channel: LiveChannel
    var maxPixel = 500
    @State private var image: CGImage?
    @State private var missing = false

    init(channel: LiveChannel, maxPixel: Int = 500) {
        self.channel = channel
        self.maxPixel = maxPixel
        _image = State(initialValue: channel.logo.flatMap { ImagePipeline.shared.cached($0, maxPixel: maxPixel) })
    }

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit).transition(.opacity)
            } else if missing || channel.logo == nil {
                Text(channel.name)
                    .font(Theme.Fonts.shelfTitle)
                    .minimumScaleFactor(0.4)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(Theme.Colors.primary)
            }
        }
        .task(id: channel.logo) {
            guard let url = channel.logo else { return }
            if let hit = ImagePipeline.shared.cached(url, maxPixel: maxPixel) { image = hit; return }
            let loaded = await ImagePipeline.shared.image(url, maxPixel: maxPixel)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) { image = loaded; missing = loaded == nil }
        }
    }
}
