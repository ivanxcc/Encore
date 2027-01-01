import SwiftUI
import EncoreKit

enum GuideMetrics {
    #if os(tvOS)
    static let channel: CGFloat = 200
    static let row: CGFloat = 96
    static let gap: CGFloat = 6
    static let header: CGFloat = 250
    static let timeBar: CGFloat = 48
    static let corner: CGFloat = 10
    static let end: CGFloat = 50
    #elseif os(macOS)
    static let channel: CGFloat = 130
    static let row: CGFloat = 62
    static let gap: CGFloat = 4
    static let header: CGFloat = 170
    static let timeBar: CGFloat = 36
    static let corner: CGFloat = 8
    static let end: CGFloat = 20
    #else
    static let channel: CGFloat = 120
    static let row: CGFloat = 68
    static let gap: CGFloat = 4
    static let header: CGFloat = 180
    static let timeBar: CGFloat = 40
    static let corner: CGFloat = 8
    static let end: CGFloat = 20
    #endif
    /// How much time is across the screen, and how far one step moves it.
    static let span: TimeInterval = 2 * 3600
    static let step: TimeInterval = 3600
    /// How far ahead the guide goes.
    static let ahead: TimeInterval = 22 * 3600
}

enum GuideTime {
    static func clock(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }
    static func range(_ program: LiveProgram) -> String { "\(clock(program.start)) – \(clock(program.end))" }

    static func left(_ program: LiveProgram, at now: Date) -> String {
        let minutes = max(1, Int((program.end.timeIntervalSince(now) / 60).rounded(.up)))
        return minutes < 60 ? "\(minutes) min left" : "\(minutes / 60) hr \(minutes % 60) min left"
    }

    /// The half hour `date` is in: where the guide starts.
    static func halfHour(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 1800).rounded(.down) * 1800)
    }
}

/// How far through a program it is.
struct GuideProgress: View {
    let program: LiveProgram
    var now = Date()

    var body: some View {
        GeometryReader { space in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.Colors.progressTrack)
                Capsule().fill(GuideRed.color).frame(width: space.size.width * program.progress(at: now))
            }
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }
}

enum GuideRed { static let color = Color(red: 0.90, green: 0.16, blue: 0.18) }

/// Where the focus can be in the guide.
struct GuideSpot: Hashable {
    enum Place: Hashable {
        case slot(Date)
        /// The ends of a row: reaching one moves the whole guide in time.
        case earlier, later
    }
    var channel: String
    var place: Place
}

/// What the top of the guide describes. Its own object, so moving the focus redraws that and not every row.
@MainActor
final class GuideDetail: ObservableObject {
    struct Item: Equatable { var channel: LiveChannel; var program: LiveProgram? }
    @Published var item: Item?
}

// MARK: - The grid (Apple TV, Mac, iPad)

/// The guide: channels down the side, time across the top, and the program in focus described above.
struct GuideBoard: View {
    let channels: [LiveChannel]
    @Binding var category: String?
    var showsFilter = true
    /// The channel that's on, when the guide is over the player: it opens there.
    var playing: String?
    let onWatch: (LiveChannel) -> Void

    @EnvironmentObject private var live: LiveTVModel
    @StateObject private var holder = Holder()
    @State private var now = Date()
    @State private var from = GuideTime.halfHour(Date())
    @State private var upcoming: GuideDetail.Item?
    @FocusState private var focus: GuideSpot?

    /// Keeps the detail alive without this view watching it.
    @MainActor private final class Holder: ObservableObject { let detail = GuideDetail() }

    private var earliest: Date { GuideTime.halfHour(now) }
    private var to: Date { from.addingTimeInterval(GuideMetrics.span) }
    private var canGoEarlier: Bool { from > earliest }
    private var canGoLater: Bool { to < earliest.addingTimeInterval(GuideMetrics.ahead) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            GuideHeader(detail: holder.detail, fallback: first, now: now)
                .frame(height: GuideMetrics.header)
            if showsFilter, live.guideCategories.count > 1 {
                CategoryBar(categories: live.guideCategories, selection: $category)
                    #if !os(tvOS)
                    .padding(.vertical, 12)
                    #endif
            }
            grid
        }
        #if os(tvOS)
        .ignoresSafeArea(.container, edges: [.horizontal, .bottom])
        #endif
        .task { await keepTime() }
        .onChange(of: focus) { _, spot in moved(to: spot) }
        .onReceive(NotificationCenter.default.publisher(for: .init("guide"))) { note in
            guard let to = note.object as? String else { return }
            if to == "state" { print("CHECK guide focus \(String(describing: focus)) from \(from) item \(holder.detail.item?.program?.title ?? "-")"); fflush(stdout) }
            else if let c = channels.dropFirst(2).first { focus = to == "now" ? spot(c.id, at: now) : GuideSpot(channel: c.id, place: to == "later" ? .later : .earlier) }
        }
        .alert(upcoming?.program?.title ?? "", isPresented: Binding(get: { upcoming != nil }, set: { if !$0 { upcoming = nil } }),
               presenting: upcoming) { item in
            Button("Watch \(item.channel.name) Now") { onWatch(item.channel) }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            if let program = item.program {
                Text([GuideTime.range(program) + " on " + item.channel.name, program.summary].compactMap { $0 }.joined(separator: "\n\n"))
            }
        }
    }

    private var first: GuideDetail.Item? {
        let channel = channels.first { $0.id == playing } ?? channels.first
        return channel.map { .init(channel: $0, program: live.program(on: $0, at: now)) }
    }

    private var grid: some View {
        GeometryReader { space in
            let scale = max(0.01, (space.size.width - Theme.Metrics.edge - GuideMetrics.channel - GuideMetrics.end) / GuideMetrics.span)
            VStack(spacing: 0) {
                timeBar(scale)
                if channels.isEmpty {
                    ContentUnavailableView("No Channels", systemImage: "play.tv").frame(maxHeight: .infinity)
                } else {
                    rows(scale)
                }
            }
            .overlay(alignment: .topLeading) { nowLine(scale) }
        }
    }

    private func rows(_ scale: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: GuideMetrics.gap) {
                    ForEach(channels) { channel in
                        GuideRow(channel: channel, slots: live.guide.row(channel.id, from: from, to: to), now: now, scale: scale,
                                 isFavorite: live.isFavorite(channel), isOn: channel.id == playing,
                                 hasFocus: focus?.channel == channel.id, canGoEarlier: canGoEarlier, canGoLater: canGoLater,
                                 focus: $focus,
                                 onPick: { pick(channel, $0) },
                                 onHover: { holder.detail.item = .init(channel: channel, program: $0.program) },
                                 onWatch: { onWatch(channel) },
                                 onFavorite: { live.toggleFavorite(channel) })
                            .equatable()
                            .id(channel.id)
                    }
                }
                .padding(.top, 6)
                .padding(.bottom, 60)
            }
            .tvFocusSection()
            .task {
                guard let playing else { return }
                proxy.scrollTo(playing, anchor: .center)
                #if os(tvOS)
                // The row has to exist before it can take the focus.
                try? await Task.sleep(for: .milliseconds(120))
                focus = spot(playing, at: now)
                #endif
            }
            .onChange(of: category) { _, _ in
                if let top = channels.first { proxy.scrollTo(top.id, anchor: .top) }
            }
        }
    }

    private func timeBar(_ scale: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(0..<Int(GuideMetrics.span / 1800), id: \.self) { index in
                let time = from.addingTimeInterval(Double(index) * 1800)
                Text(GuideTime.clock(time))
                    .font(Theme.Fonts.meta)
                    .foregroundStyle(Theme.Colors.secondary)
                    .contentTransition(.numericText())
                    .offset(x: Theme.Metrics.edge + GuideMetrics.channel + CGFloat(time.timeIntervalSince(from)) * scale)
            }
            HStack(spacing: 6) {
                #if !os(tvOS)
                step("chevron.left", "Earlier", canGoEarlier) { shift(-1) }
                step("chevron.right", "Later", canGoLater) { shift(1) }
                #else
                Text(day).font(Theme.Fonts.meta).foregroundStyle(Theme.Colors.primary)
                #endif
            }
            .padding(.leading, Theme.Metrics.edge)
        }
        .frame(maxWidth: .infinity, minHeight: GuideMetrics.timeBar, maxHeight: GuideMetrics.timeBar, alignment: .topLeading)
    }

    private var day: String {
        Calendar.current.isDate(from, inSameDayAs: now) ? "Today" : from.formatted(.dateTime.weekday(.wide))
    }

    #if !os(tvOS)
    private func step(_ image: String, _ label: String, _ enabled: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: image).font(Theme.Fonts.meta).frame(width: 34, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? Theme.Colors.primary : Theme.Colors.tertiary)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }
    #endif

    /// A thin line down the guide at the time it is.
    @ViewBuilder private func nowLine(_ scale: CGFloat) -> some View {
        if now >= from, now < to {
            Rectangle()
                .fill(GuideRed.color)
                .frame(width: 2)
                .padding(.top, GuideMetrics.timeBar - 8)
                .offset(x: Theme.Metrics.edge + GuideMetrics.channel + CGFloat(now.timeIntervalSince(from)) * scale)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    // MARK: Moving

    private func keepTime() async {
        while !Task.isCancelled {
            now = Date()
            if from < earliest { from = earliest }
            try? await Task.sleep(for: .seconds(20))
        }
    }

    private func pick(_ channel: LiveChannel, _ slot: LiveSlot) {
        if let program = slot.program, program.start > Date() {
            upcoming = .init(channel: channel, program: program)
        } else {
            onWatch(channel)
        }
    }

    private func moved(to spot: GuideSpot?) {
        guard let spot, let channel = channels.first(where: { $0.id == spot.channel }) else { return }
        switch spot.place {
        case let .slot(start):
            let slot = live.guide.row(channel.id, from: from, to: to).first { GuideRow.start($0) == start }
            holder.detail.item = .init(channel: channel, program: slot?.program)
        case .earlier:
            // To the program just before what was the edge.
            let edge = from.addingTimeInterval(-60)
            shift(-1)
            land(channel.id, at: edge)
        case .later:
            let edge = to.addingTimeInterval(60)
            shift(1)
            land(channel.id, at: edge)
        }
    }

    private func shift(_ steps: Double) {
        let latest = earliest.addingTimeInterval(GuideMetrics.ahead - GuideMetrics.span)
        withAnimation(Theme.Motion.content) {
            from = min(latest, max(earliest, from.addingTimeInterval(steps * GuideMetrics.step)))
        }
    }

    /// Puts the focus on what's on a channel at a time, once the row has been drawn for it.
    private func land(_ channel: String, at time: Date) {
        let target = spot(channel, at: max(from, min(time, to.addingTimeInterval(-60))))
        Task {
            try? await Task.sleep(for: .milliseconds(40))
            focus = target
        }
    }

    private func spot(_ channel: String, at time: Date) -> GuideSpot {
        let slots = live.guide.row(channel, from: from, to: to)
        let slot = slots.first { $0.start <= time && time < $0.end } ?? slots.first
        return GuideSpot(channel: channel, place: .slot(slot.map(GuideRow.start) ?? from))
    }
}

/// A channel and what's on it. Redrawn only when something in it changes.
private struct GuideRow: View, Equatable {
    let channel: LiveChannel
    let slots: [LiveSlot]
    let now: Date
    let scale: CGFloat
    let isFavorite: Bool
    let isOn: Bool
    let hasFocus: Bool
    let canGoEarlier: Bool
    let canGoLater: Bool
    let focus: FocusState<GuideSpot?>.Binding
    let onPick: (LiveSlot) -> Void
    let onHover: (LiveSlot) -> Void
    let onWatch: () -> Void
    let onFavorite: () -> Void

    nonisolated static func == (a: GuideRow, b: GuideRow) -> Bool {
        a.channel == b.channel && a.slots == b.slots && a.now == b.now && a.scale == b.scale && a.isFavorite == b.isFavorite
            && a.isOn == b.isOn && a.hasFocus == b.hasFocus && a.canGoEarlier == b.canGoEarlier && a.canGoLater == b.canGoLater
    }

    /// What tells a slot apart: when its program really starts, which stays the same as the guide moves.
    nonisolated static func start(_ slot: LiveSlot) -> Date { slot.program?.start ?? slot.start }

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                ChannelLogo(channel: channel, maxPixel: 300)
                    .frame(width: GuideMetrics.channel * 0.58, height: GuideMetrics.row * 0.6)
                if isOn {
                    Image(systemName: "waveform").font(Theme.Fonts.cardSubtitle).accessibilityLabel("On now")
                } else if isFavorite {
                    Image(systemName: "star.fill").font(Theme.Fonts.cardSubtitle).foregroundStyle(Theme.Colors.tertiary)
                        .accessibilityLabel("Favorite")
                }
                Spacer(minLength: 0)
            }
            .frame(width: GuideMetrics.channel, height: GuideMetrics.row)
            .overlay(alignment: .trailing) { edge(.earlier, hasFocus && canGoEarlier) }
            ForEach(slots, id: \.identity) { slot in
                cell(slot)
            }
            edge(.later, hasFocus && canGoLater)
            Spacer(minLength: 0)
        }
        .padding(.leading, Theme.Metrics.edge)
        .frame(height: GuideMetrics.row)
    }

    /// Something for the remote to reach at the end of the row in focus; never drawn.
    @ViewBuilder private func edge(_ place: GuideSpot.Place, _ active: Bool) -> some View {
        #if os(tvOS)
        Color.clear
            .frame(width: 16, height: GuideMetrics.row)
            .contentShape(Rectangle())
            .focusable(active)
            .focusEffectDisabled()
            .focused(focus, equals: GuideSpot(channel: channel.id, place: place))
            .accessibilityHidden(true)
        #endif
    }

    private func cell(_ slot: LiveSlot) -> some View {
        let width = max(4, CGFloat(slot.end.timeIntervalSince(slot.start)) * scale - GuideMetrics.gap)
        let isNow = slot.start <= now && now < slot.end
        return Button { onPick(slot) } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(title(slot)).font(GuideType.title).lineLimit(1)
                if let program = slot.program {
                    HStack(spacing: 6) {
                        if program.isLive { Text("LIVE").fontWeight(.heavy).foregroundStyle(GuideRed.color) }
                        Text(GuideTime.range(program)).opacity(0.6)
                    }
                    .font(Theme.Fonts.cardSubtitle)
                    .lineLimit(1)
                }
            }
            .padding(.horizontal, width > 60 ? GuideMetrics.row * 0.18 : 2)
            .opacity(width > 60 ? 1 : 0)
            .frame(width: width, height: GuideMetrics.row, alignment: .leading)
            .clipped()
        }
        .buttonStyle(GuideCellStyle(isNow: isNow, hasProgram: slot.program != nil))
        #if os(tvOS)
        .focusEffectDisabled()
        #elseif os(macOS)
        .onHover { if $0 { onHover(slot) } }
        #endif
        .focused(focus, equals: GuideSpot(channel: channel.id, place: .slot(Self.start(slot))))
        .contextMenu {
            Button { onWatch() } label: { Label("Watch \(channel.name)", systemImage: "play.fill") }
            Button { onFavorite() } label: {
                isFavorite ? Label("Remove from Favorites", systemImage: "star.slash") : Label("Add to Favorites", systemImage: "star")
            }
        }
        .padding(.trailing, GuideMetrics.gap)
        .accessibilityLabel("\(channel.name), \(title(slot))")
    }

    private func title(_ slot: LiveSlot) -> String { slot.program?.title ?? GuideText.unknown(channel) }
}

private extension LiveSlot {
    var identity: Date { GuideRow.start(self) }
}

enum GuideText {
    /// The free feeds under a broadcast network's name are mostly local stations' own streams.
    static func unknown(_ channel: LiveChannel) -> String {
        GuideMatch.isBroadcastNetwork(channel.name) ? "\(channel.name) Local Streams" : channel.name
    }

    static func unknownDetail(_ channel: LiveChannel) -> String {
        GuideMatch.isBroadcastNetwork(channel.name)
            ? "Free streams from local stations and news. The network's own shows usually aren't on them."
            : "No program information for this channel."
    }
}

enum GuideType {
    #if os(tvOS)
    static let title = Font.system(size: 27, weight: .semibold)
    static let header = Font.system(size: 50, weight: .bold)
    #elseif os(macOS)
    static let title = Font.system(size: 13, weight: .semibold)
    static let header = Font.system(size: 26, weight: .bold)
    #else
    static let title = Font.system(.subheadline, weight: .semibold)
    static let header = Font.system(.title, weight: .bold)
    #endif
}

/// White under the focus, a little brighter when it's on now.
private struct GuideCellStyle: ButtonStyle {
    let isNow: Bool
    let hasProgram: Bool

    func makeBody(configuration: Configuration) -> some View {
        Cell(configuration: configuration, rest: isNow ? 0.17 : hasProgram ? 0.09 : 0.06)
    }

    private struct Cell: View {
        let configuration: Configuration
        let rest: Double
        @Environment(\.isFocused) private var focused
        @State private var hovering = false

        var body: some View {
            let active = focused && Self.usesFocus
            configuration.label
                .foregroundStyle(active ? Color.black : .white)
                .background(Color.white.opacity(active ? 1 : hovering ? rest + 0.1 : rest),
                            in: RoundedRectangle(cornerRadius: GuideMetrics.corner, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: GuideMetrics.corner, style: .continuous))
                .scaleEffect(configuration.isPressed ? 0.98 : 1)
                .animation(.easeOut(duration: 0.14), value: active)
                .animation(.easeOut(duration: 0.14), value: hovering)
                #if os(macOS)
                .onHover { hovering = $0 }
                #endif
        }

        private static var usesFocus: Bool {
            #if os(tvOS)
            return true
            #else
            return false
            #endif
        }
    }
}

/// The program in focus: its name, when it's on, what it is, and its picture fading in from the right.
private struct GuideHeader: View {
    @ObservedObject var detail: GuideDetail
    let fallback: GuideDetail.Item?
    let now: Date
    /// The picture waits for the focus to settle, so running along a row doesn't load every one.
    @State private var picture: URL?

    private var item: GuideDetail.Item? { detail.item ?? fallback }

    var body: some View {
        ZStack(alignment: .leading) {
            if let picture {
                Artwork(url: picture, maxPixel: 1200, fade: 0.3)
                    .frame(width: GuideMetrics.header * 16 / 9, height: GuideMetrics.header)
                    .clipped()
                    .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.55)],
                                         startPoint: .leading, endPoint: .trailing))
                    .mask(LinearGradient(stops: [.init(color: .black, location: 0.7), .init(color: .clear, location: 1)],
                                         startPoint: .top, endPoint: .bottom))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .accessibilityHidden(true)
            }
            if let item {
                VStack(alignment: .leading, spacing: 8) {
                    Spacer(minLength: 0)
                    Text(item.program?.title ?? item.channel.name).font(GuideType.header).lineLimit(1).minimumScaleFactor(0.7)
                    HStack(spacing: 12) {
                        if item.program?.isOn(at: now) ?? true { LiveBadge() }
                        Text(line(item)).lineLimit(1)
                    }
                    .font(Theme.Fonts.meta)
                    .foregroundStyle(Theme.Colors.secondary)
                    Text(item.program.map { $0.summary ?? "" } ?? GuideText.unknownDetail(item.channel))
                        .font(Theme.Fonts.meta)
                        .foregroundStyle(Theme.Colors.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: GuideMetrics.header * 4.2, alignment: .leading)
                .padding(.leading, Theme.Metrics.edge)
                .padding(.trailing, GuideMetrics.header * 0.9)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: item?.program?.image) {
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            picture = item?.program?.image
        }
    }

    private func line(_ item: GuideDetail.Item) -> String {
        guard let program = item.program else { return item.channel.categories.first ?? item.channel.name }
        return [item.channel.name, GuideTime.range(program), program.isOn(at: now) ? GuideTime.left(program, at: now) : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

// MARK: - The list (iPhone)

#if os(iOS)
/// The guide on a phone: a row per channel with what's on, how far through it is, and what's next.
struct GuideList: View {
    let channels: [LiveChannel]
    @Binding var category: String?
    let showsFilter: Bool
    let onWatch: (LiveChannel) -> Void
    @EnvironmentObject private var live: LiveTVModel

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { clock in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if showsFilter, live.guideCategories.count > 1 {
                        CategoryBar(categories: live.guideCategories, selection: $category).padding(.bottom, 10)
                    }
                    if channels.isEmpty { ContentUnavailableView.search.frame(maxWidth: .infinity).padding(.top, 60) }
                    ForEach(channels) { row($0, clock.date) }
                }
                .padding(.vertical, 10)
            }
        }
    }

    private func row(_ channel: LiveChannel, _ now: Date) -> some View {
        let program = live.program(on: channel, at: now)
        let next = live.guide.next(on: channel.id, after: now)
        let isFavorite = live.isFavorite(channel)
        return Button { onWatch(channel) } label: {
            HStack(spacing: 14) {
                ChannelTile(channel: channel, maxPixel: 300)
                    .frame(width: 112)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Metrics.cornerRadius, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text(program?.title ?? GuideText.unknown(channel)).font(GuideType.title).lineLimit(1)
                    HStack(spacing: 5) {
                        if isFavorite { Image(systemName: "star.fill").imageScale(.small) }
                        Text([channel.name, program.map { GuideTime.left($0, at: now) }].compactMap { $0 }.joined(separator: " · ")).lineLimit(1)
                    }
                    .font(Theme.Fonts.cardSubtitle)
                    .foregroundStyle(Theme.Colors.secondary)
                    if let program { GuideProgress(program: program, now: now) }
                    if let next {
                        Text("\(GuideTime.clock(next.start))  \(next.title)")
                            .font(Theme.Fonts.cardSubtitle)
                            .foregroundStyle(Theme.Colors.tertiary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Metrics.edge)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(EncoreCardStyle())
        .contextMenu {
            Button { onWatch(channel) } label: { Label("Watch", systemImage: "play.fill") }
            Button { live.toggleFavorite(channel) } label: {
                isFavorite ? Label("Remove from Favorites", systemImage: "star.slash") : Label("Add to Favorites", systemImage: "star")
            }
        }
    }
}
#endif
