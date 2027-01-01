import AVKit
import SwiftUI
import EncoreKit
#if os(macOS)
import AppKit
#endif

/// Live TV, full screen.
///
///  - Apple TV: up and down change channel, a click opens the guide over the picture, left or right shows the
///    options, and back closes whatever is open, then the player.
///  - iPhone and iPad: swipe up or down to change channel (the picture follows the finger), tap for controls.
///  - Mac: the arrow keys change channel; the pointer brings up the controls.
struct LivePlayerScreen: View {
    let onClose: () -> Void
    @EnvironmentObject private var live: LiveTVModel
    @StateObject private var session: LivePlayerSession

    /// The name and logo at the bottom, shown for a few seconds after a change of channel.
    @State private var showsInfo = true
    /// The buttons too.
    @State private var showsControls = false
    @State private var showsList = false
    @State private var hideTask: Task<Void, Never>?
    @State private var drag: CGFloat = 0
    /// The remote's hints, for the first few times.
    @AppStorage("encore.live.hintsShown") private var hintsShown = 0
    #if os(tvOS)
    @FocusState private var focus: LiveFocus?
    @State private var lastMove = Date.distantPast
    #endif

    init(channel: LiveChannel, onClose: @escaping () -> Void) {
        self.onClose = onClose
        _session = StateObject(wrappedValue: LivePlayerSession(channel: channel))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            picture
                .offset(y: drag)
                .ignoresSafeArea()
            if session.phase != .playing {
                TuningCurtain(session: session)
                    .id(session.channel.id)
                    .offset(y: drag)
                    .transition(.asymmetric(insertion: .push(from: session.direction > 0 ? .bottom : .top), removal: .opacity))
            }
            surface
            #if !os(tvOS)
            // Above the touch surface, so it can be pressed.
            if case .offAir = session.phase {
                Button("Try Again") { session.retry() }
                    .pillButtonStyle(.primary)
                    .offset(y: 130)
                    .transition(.opacity)
            }
            #endif
            if session.isBuffering { ProgressView().tint(.white).scaleEffect(1.5).allowsHitTesting(false) }
            chrome
            #if os(tvOS)
            if showsList {
                guidePanel.transition(.move(edge: .bottom).combined(with: .opacity))
            }
            #elseif os(macOS)
            if showsList {
                channelPanel
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
            #endif
        }
        // Not clipped: that cut the picture off at the TV's safe area, with the page showing around it.
        .animation(Theme.Motion.content, value: showsInfo)
        .animation(Theme.Motion.content, value: showsControls)
        .animation(Theme.Motion.content, value: showsList)
        .preferredColorScheme(.dark)
        #if os(iOS)
        .sheet(isPresented: $showsList, onDismiss: { reveal() }) {
            ChannelList(session: session) { showsList = false }
                .environmentObject(live)
                .presentationDetents([.medium, .large])
                .presentationBackground(.ultraThinMaterial)
                .preferredColorScheme(.dark)
        }
        .persistentSystemOverlays(.hidden)
        .statusBarHidden()
        #elseif os(tvOS)
        .onExitCommand { back() }
        .onPlayPauseCommand { session.togglePause(); reveal(controls: false) }
        #endif
        .onAppear {
            session.start(model: live)
            hintsShown += 1
            reveal(controls: false)
        }
        .onDisappear { session.close() }
        .onReceive(NotificationCenter.default.publisher(for: .init("check"))) { note in
            switch note.object as? String {
            case "list": openList()
            case "closelist": closeList()
            case "controls":
                #if os(tvOS)
                openControls()
                #else
                reveal()
                #endif
            default: break
            }
        }
        .onChange(of: session.channel.id) { _, _ in reveal(controls: showsControls) }
        .onChange(of: session.phase) { _, phase in if phase == .playing { reveal(controls: showsControls) } }
    }

    private var picture: some View {
        ZStack {
            #if os(tvOS)
            LivePicture(player: session.native?.player, fills: false)
            #else
            LivePicture(player: session.native?.player, fills: session.fillsScreen) { session.attach($0) }
            #endif
            if let mpv = session.mpv {
                MPVVideoView(engine: mpv).id(ObjectIdentifier(mpv))
            }
        }
    }

    // MARK: Input

    @ViewBuilder private var surface: some View {
        #if os(tvOS)
        Button { openList() } label: { Color.clear.contentShape(Rectangle()) }
            .buttonStyle(InvisibleButtonStyle())
            .focusEffectDisabled()
            .focused($focus, equals: .surface)
            .disabled(showsList || showsControls)
            .onAppear { focus = .surface }
            .onMoveCommand { direction in
                switch direction {
                case .up: move(-1)
                case .down: move(1)
                default: openControls()
                }
            }
            .accessibilityLabel(session.channel.name)
        #elseif os(macOS)
        Color.clear
            .contentShape(Rectangle())
            .onContinuousHover { phase in if case .active = phase { reveal() } }
            .onTapGesture(count: 2) { toggleFullScreen() }
            .onTapGesture { if showsList { showsList = false } else { toggleControls() } }
            .background { shortcuts }
        #else
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { session.toggleFill() }
            .onTapGesture { toggleControls() }
            .gesture(DragGesture(minimumDistance: 18)
                .onChanged { value in
                    guard abs(value.translation.height) > abs(value.translation.width) else { return }
                    drag = value.translation.height * 0.55
                }
                .onEnded { value in
                    let far = abs(value.translation.height) > 90 || abs(value.predictedEndTranslation.height) > 320
                    let vertical = abs(value.translation.height) > abs(value.translation.width)
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { drag = 0 }
                    if far, vertical { session.change(by: value.translation.height < 0 ? 1 : -1) }
                })
            .sensoryFeedback(.selection, trigger: session.channel.id)
        #endif
    }

    #if os(tvOS)
    /// One swipe is one channel: the remote reports a long swipe as several moves.
    private func move(_ step: Int) {
        let now = Date()
        guard now.timeIntervalSince(lastMove) > 0.28 else { return }
        lastMove = now
        session.change(by: step)
    }

    private func openControls() {
        showsInfo = true
        showsControls = true
        hideTask?.cancel()
        Task {
            try? await Task.sleep(for: .milliseconds(60))
            focus = .control(0)
        }
    }

    private func returnToPicture() {
        Task {
            try? await Task.sleep(for: .milliseconds(60))
            focus = .surface
        }
    }
    #endif

    private func openList() {
        showsControls = false
        showsInfo = false
        showsList = true
    }

    private func closeList() {
        showsList = false
        #if os(tvOS)
        returnToPicture()
        #endif
        reveal(controls: false)
    }

    private func back() {
        if showsList {
            closeList()
        } else {
            #if os(tvOS)
            if showsControls {
                showsControls = false
                returnToPicture()
                reveal(controls: false)
                return
            }
            #endif
            close()
        }
    }

    private func close() {
        session.close()
        onClose()
    }

    private func toggleControls() {
        if showsControls { showsControls = false; showsInfo = false } else { reveal() }
    }

    private func reveal(controls: Bool = true) {
        showsInfo = !showsList
        #if !os(tvOS)
        if controls, !showsList { showsControls = true }
        #endif
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            #if os(tvOS)
            // The options stay until they're closed: a menu open from them mustn't vanish.
            guard !showsControls else { return }
            #endif
            guard session.phase == .playing, !session.isPaused else { return }
            showsInfo = false
            showsControls = false
            #if os(macOS)
            NSCursor.setHiddenUntilMouseMoves(true)
            #endif
        }
    }

    // MARK: What's drawn over the picture

    @ViewBuilder private var chrome: some View {
        VStack(spacing: 0) {
            #if !os(tvOS)
            if showsControls {
                topBar
                    .padding(.horizontal, Theme.Metrics.edge)
                    .padding(.top, 16)
                    .padding(.bottom, 30)
                    .background(shade(.top))
                    .transition(.opacity)
            }
            #endif
            Spacer(minLength: 0)
            if showsInfo || showsControls {
                bottomBar
                    .padding(.horizontal, Theme.Metrics.edge)
                    .padding(.top, 60)
                    .padding(.bottom, bottomPadding)
                    .background(shade(.bottom))
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        #if !os(tvOS)
        .overlay {
            if showsControls, session.phase == .playing { centerButtons.transition(.opacity) }
        }
        #endif
    }

    private func shade(_ edge: VerticalEdge) -> some View {
        LinearGradient(colors: [.black.opacity(0.8), .clear], startPoint: edge == .top ? .top : .bottom,
                       endPoint: edge == .top ? .bottom : .top)
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }

    private var bottomPadding: CGFloat {
        #if os(tvOS)
        return 60
        #else
        return 20
        #endif
    }

    private var bottomBar: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(alignment: .center, spacing: 18) {
                ChannelTile(channel: session.channel)
                    .frame(width: LiveMetrics.rowTile * 1.25)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Metrics.cornerRadius, style: .continuous))
                VStack(alignment: .leading, spacing: 5) {
                    Text(program?.title ?? session.channel.name).font(LiveType.name).lineLimit(1)
                    HStack(spacing: 10) {
                        LiveBadge(paused: session.isPaused)
                        Text(details).font(Theme.Fonts.meta).foregroundStyle(Theme.Colors.secondary).lineLimit(1)
                    }
                    if let program { GuideProgress(program: program).frame(maxWidth: 420).padding(.top, 4) }
                }
                .id(session.channel.id)
                .transition(.opacity)
                Spacer(minLength: 0)
                #if os(tvOS)
                if hintsShown <= 4, !showsControls { RemoteHints() }
                #else
                if showsControls {
                    FavoriteButton(channel: session.channel)
                    PlayerIcon(systemImage: "list.bullet", label: "Channels") { openList() }
                }
                #endif
            }
            #if os(tvOS)
            if showsControls { options.transition(.opacity) }
            #endif
        }
        .allowsHitTesting(showsControls)
    }

    private var program: LiveProgram? { live.program(on: session.channel) }

    private var details: String {
        [program == nil ? session.channel.categories.first : session.channel.name,
         program.map { GuideTime.range($0) }, session.quality].compactMap { $0 }.joined(separator: " · ")
    }

    #if os(tvOS)
    private var options: some View {
        HStack(spacing: 20) {
            Button { openList() } label: { Label("Guide", systemImage: "list.bullet") }
                .pillButtonStyle(.secondary)
                .focused($focus, equals: .control(0))
            Button { live.toggleFavorite(session.channel) } label: {
                Label(live.isFavorite(session.channel) ? "Favorite" : "Add to Favorites",
                      systemImage: live.isFavorite(session.channel) ? "star.fill" : "star")
            }
            .pillButtonStyle(.secondary)
            .focused($focus, equals: .control(1))
            if session.hasCaptions {
                Button { session.toggleCaptions() } label: {
                    Label(session.captionsOn ? "Captions On" : "Captions Off",
                          systemImage: session.captionsOn ? "captions.bubble.fill" : "captions.bubble")
                }
                .pillButtonStyle(.secondary)
                .focused($focus, equals: .control(2))
            }
            if session.feeds.count > 1 {
                FeedMenu(session: session)
                    .menuStyle(.button)
                    .pillButtonStyle(.secondary)
                    .focused($focus, equals: .control(3))
            }
        }
        .tvFocusSection()
    }
    #endif

    #if !os(tvOS)
    private var topBar: some View {
        HStack(spacing: 14) {
            CloseButton(action: close)
            Spacer()
            if session.hasCaptions {
                PlayerIcon(systemImage: session.captionsOn ? "captions.bubble.fill" : "captions.bubble",
                           label: session.captionsOn ? "Turn Captions Off" : "Turn Captions On") { session.toggleCaptions() }
            }
            if session.feeds.count > 1 {
                FeedMenu(session: session)
                    .menuStyle(.button)
                    .buttonStyle(.plain)
            }
            if session.canUsePictureInPicture, session.native != nil {
                PlayerIcon(systemImage: "pip.enter", label: "Picture in Picture") { session.togglePictureInPicture() }
            }
            #if os(iOS)
            if session.native != nil {
                AirPlayButton().frame(width: 44, height: 44).accessibilityLabel("AirPlay")
            }
            #else
            PlayerIcon(systemImage: "arrow.up.left.and.arrow.down.right", label: "Full Screen") { toggleFullScreen() }
            #endif
        }
        .font(.system(size: 20, weight: .semibold))
        .foregroundStyle(.white)
    }

    private var centerButtons: some View {
        HStack(spacing: 52) {
            PlayerIcon(systemImage: "chevron.up", label: "Previous Channel", size: 28) { session.change(by: -1) }
            PlayerIcon(systemImage: session.isPaused ? "play.fill" : "pause.fill",
                       label: session.isPaused ? "Play" : "Pause", size: 42) { session.togglePause(); reveal() }
                .contentTransition(.symbolEffect(.replace))
            PlayerIcon(systemImage: "chevron.down", label: "Next Channel", size: 28) { session.change(by: 1) }
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.5), radius: 12)
    }
    #endif

    #if os(macOS)
    /// Keys work whether or not the controls are showing.
    private var shortcuts: some View {
        Group {
            Button("Close") { back() }.keyboardShortcut(.cancelAction)
            Button("Previous Channel") { session.change(by: -1) }.keyboardShortcut(.upArrow, modifiers: [])
            Button("Next Channel") { session.change(by: 1) }.keyboardShortcut(.downArrow, modifiers: [])
            Button("Play or Pause") { session.togglePause(); reveal() }.keyboardShortcut(.space, modifiers: [])
            Button("Full Screen") { toggleFullScreen() }.keyboardShortcut("f", modifiers: [])
            Button("Channels") { if showsList { closeList() } else { openList() } }.keyboardShortcut("l", modifiers: [])
            Button("Captions") { session.toggleCaptions() }.keyboardShortcut("c", modifiers: [])
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func toggleFullScreen() {
        NSApp.keyWindow?.toggleFullScreen(nil)
        reveal()
    }
    #endif

    #if os(tvOS)
    /// The guide over the picture, which keeps playing above it.
    private var guidePanel: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            GuideBoard(channels: live.guideChannels(in: nil), category: .constant(nil), showsFilter: false,
                       playing: session.channel.id) { channel in
                session.change(to: channel)
                closeList()
            }
            .frame(height: 760)
        }
        .background {
            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black.opacity(0.82), location: 0.42),
                                   .init(color: .black.opacity(0.94), location: 1)], startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
    }
    #endif

    #if os(macOS)
    private var channelPanel: some View {
        ChannelList(session: session) { closeList() }
            .frame(width: panelWidth)
            .frame(maxHeight: .infinity)
            .liquidGlass(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
            .shadow(color: .black.opacity(0.5), radius: 40, x: 10)
            .padding(panelMargin)
            .frame(maxWidth: .infinity, alignment: .leading)
            .ignoresSafeArea()
    }

    private var panelWidth: CGFloat { 380 }
    private var panelMargin: CGFloat { 14 }
    #endif
}

#if os(tvOS)
enum LiveFocus: Hashable { case surface, control(Int) }
#endif

enum LiveType {
    #if os(tvOS)
    static let name = Font.system(size: 44, weight: .bold)
    static let row = Font.system(size: 30, weight: .semibold)
    #elseif os(macOS)
    static let name = Font.system(size: 22, weight: .bold)
    static let row = Font.system(size: 14, weight: .semibold)
    #else
    static let name = Font.system(.title3, weight: .bold)
    static let row = Font.system(.body, weight: .semibold)
    #endif
}

/// "LIVE" in red, or "PAUSED".
struct LiveBadge: View {
    var paused = false

    var body: some View {
        Text(paused ? "PAUSED" : "LIVE")
            .font(Theme.Fonts.cardSubtitle.weight(.heavy))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(paused ? Color.white.opacity(0.22) : Color(red: 0.90, green: 0.16, blue: 0.18),
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

/// While a channel comes in: its logo, and what's happening. Slides in the way the channel was changed.
private struct TuningCurtain: View {
    @ObservedObject var session: LivePlayerSession

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(white: 0.13), .black], startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            VStack(spacing: 30) {
                ChannelLogo(channel: session.channel, maxPixel: 900)
                    .frame(width: logoSize.width, height: logoSize.height)
                    .shadow(color: .black.opacity(0.4), radius: 24, y: 10)
                status
                    .font(Theme.Fonts.meta)
                    .foregroundStyle(Theme.Colors.secondary)
                    .multilineTextAlignment(.center)
                    .frame(minHeight: 30)
            }
            .padding(Theme.Metrics.edge)
        }
    }

    @ViewBuilder private var status: some View {
        switch session.phase {
        case let .tuning(feed):
            HStack(spacing: 12) { ProgressView(); Text(feed > 1 ? "Trying another feed…" : "Tuning in…") }
        case .reconnecting:
            HStack(spacing: 12) { ProgressView(); Text("Reconnecting…") }
        case let .offAir(message):
            VStack(spacing: 20) {
                Text(message).font(Theme.Fonts.body).foregroundStyle(.white)
                #if os(tvOS)
                Text("Press up or down for another channel, or play to try again.")
                #endif
            }
        case .playing:
            EmptyView()
        }
    }

    private var logoSize: CGSize {
        #if os(tvOS)
        return CGSize(width: 460, height: 240)
        #else
        return CGSize(width: 220, height: 120)
        #endif
    }
}

/// Every channel, over the picture, opened at the one that's on.
struct ChannelList: View {
    @ObservedObject var session: LivePlayerSession
    let close: () -> Void
    @EnvironmentObject private var live: LiveTVModel
    @State private var category: String?
    @FocusState private var focused: String?

    private static let favorites = "Favorites"

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Channels")
                .font(Theme.Fonts.shelfTitle)
                .padding(.horizontal, inset)
                .padding(.top, inset)
            CategoryBar(categories: (live.favorites.isEmpty ? [] : [Self.favorites]) + live.categories,
                        selection: $category, inset: inset)
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 4) {
                        ForEach(shown) { channel in
                            Button {
                                session.change(to: channel)
                                close()
                            } label: {
                                ChannelRow(channel: channel, isOn: channel.id == session.channel.id,
                                           program: live.program(on: channel)?.title,
                                           isEmpty: live.empty.contains(channel.id), isFavorite: live.isFavorite(channel))
                            }
                            .buttonStyle(ChannelRowStyle())
                            #if os(tvOS)
                            .focusEffectDisabled()
                            #endif
                            .focused($focused, equals: channel.id)
                            .id(channel.id)
                        }
                    }
                    .padding(.horizontal, inset * 0.6)
                    .padding(.vertical, 12)
                }
                .tvFocusSection()
                .task {
                    proxy.scrollTo(session.channel.id, anchor: .center)
                    #if os(tvOS)
                    // The row has to exist before it can take the focus.
                    try? await Task.sleep(for: .milliseconds(120))
                    focused = session.channel.id
                    #endif
                }
            }
        }
    }

    private var shown: [LiveChannel] {
        guard let category else { return live.channels }
        return category == Self.favorites ? live.favorites : live.channels(in: category)
    }

    private var inset: CGFloat {
        #if os(tvOS)
        return 36
        #else
        return 20
        #endif
    }
}

private struct ChannelRow: View {
    let channel: LiveChannel
    let isOn: Bool
    let program: String?
    let isEmpty: Bool
    let isFavorite: Bool

    var body: some View {
        HStack(spacing: 16) {
            ChannelTile(channel: channel)
                .frame(width: LiveMetrics.rowTile)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(channel.name).font(LiveType.row).lineLimit(1)
                Text(isEmpty ? "Not on right now" : program ?? channel.categories.first ?? "")
                    .font(Theme.Fonts.cardSubtitle)
                    .opacity(0.6)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if isFavorite { Image(systemName: "star.fill").font(Theme.Fonts.cardSubtitle).opacity(0.7) }
            if isOn {
                Image(systemName: "waveform")
                    .symbolEffect(.variableColor.iterative, options: .repeating)
                    .accessibilityLabel("On now")
            }
        }
        .opacity(isEmpty ? 0.45 : 1)
    }
}

/// A row that turns white under the focus (Apple TV) or lights up under the pointer.
private struct ChannelRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Row(configuration: configuration) }

    private struct Row: View {
        let configuration: Configuration
        @Environment(\.isFocused) private var focused
        @State private var hovering = false

        var body: some View {
            let active = focused && Self.usesFocus
            configuration.label
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundStyle(active ? Color.black : .white)
                .background(Color.white.opacity(active ? 1 : hovering ? 0.12 : 0),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .scaleEffect(configuration.isPressed ? 0.98 : active ? 1.02 : 1)
                .animation(Theme.Motion.focus, value: active)
                .animation(Theme.Motion.focus, value: hovering)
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

/// The channel's other feeds, for when the one Encore chose isn't the right one.
private struct FeedMenu: View {
    @ObservedObject var session: LivePlayerSession

    var body: some View {
        Menu {
            ForEach(Array(session.feeds.prefix(30).enumerated()), id: \.offset) { index, feed in
                Button { session.choose(feed: index) } label: {
                    if index == session.currentFeed {
                        Label(LiveFeed.label(feed, number: index + 1), systemImage: "checkmark")
                    } else {
                        Text(LiveFeed.label(feed, number: index + 1))
                    }
                }
            }
        } label: {
            #if os(tvOS)
            Label("Feed", systemImage: "antenna.radiowaves.left.and.right")
            #else
            Image(systemName: "antenna.radiowaves.left.and.right").frame(width: 44, height: 44).contentShape(Rectangle())
            #endif
        }
        .accessibilityLabel("Choose Feed")
    }
}

#if os(tvOS)
private struct RemoteHints: View {
    var body: some View {
        HStack(spacing: 28) {
            Label("Change Channel", systemImage: "chevron.up.chevron.down")
            Label("Click for Guide", systemImage: "list.bullet")
            Label("Options", systemImage: "chevron.left.chevron.right")
        }
        .font(Theme.Fonts.meta)
        .foregroundStyle(Theme.Colors.secondary)
    }
}
#else
private struct PlayerIcon: View {
    let systemImage: String
    let label: String
    var size: CGFloat = 20
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: size, weight: .semibold))
                .frame(width: max(44, size * 1.5), height: max(44, size * 1.5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        #if os(macOS)
        .help(label)
        #endif
    }
}

private struct FavoriteButton: View {
    let channel: LiveChannel
    @EnvironmentObject private var live: LiveTVModel

    var body: some View {
        let isFavorite = live.isFavorite(channel)
        PlayerIcon(systemImage: isFavorite ? "star.fill" : "star",
                   label: isFavorite ? "Remove from Favorites" : "Add to Favorites") { live.toggleFavorite(channel) }
            .contentTransition(.symbolEffect(.replace))
    }
}
#endif

#if os(iOS)
private struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.activeTintColor = .white
        view.prioritizesVideoDevices = true
        return view
    }
    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}
#endif
