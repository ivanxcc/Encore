import SwiftUI
import EncoreKit

/// Where a shelf or search result leads.
enum Route: Hashable {
    case title(MetaPreview)
    case episode(MetaDetail, Video)
}

/// The app's frame: the Apple TV sidebar on tvOS and iPad (a tab bar on iPhone), floating glass
/// controls and a slide-over sidebar on the Mac, with the "Who's watching?" picker over everything until a profile is chosen.
struct RootView: View {
    @EnvironmentObject private var app: AppModel
    @EnvironmentObject private var playback: PlaybackCenter
    @StateObject private var live = LiveTVModel()
    @State private var tab: AppTab = .home
    #if os(macOS)
    @State private var sidebarOpen = false
    @State private var searchQuery = ""
    @State private var searchExpanded = false
    @State private var windowButtons = MacWindowButtons()
    @FocusState private var searchFocused: Bool
    @StateObject private var homeNav = MacNavigator()
    @StateObject private var liveNav = MacNavigator()
    @StateObject private var searchNav = MacNavigator()
    @StateObject private var libraryNav = MacNavigator()
    @StateObject private var downloadsNav = MacNavigator()
    @StateObject private var settingsNav = MacNavigator()
    #endif

    enum AppTab: Hashable { case home, live, search, library, downloads, settings }

    var body: some View {
        ZStack {
            if app.activeProfile != nil {
                tabs
                    .transition(.opacity)
            } else {
                ProfilePickerView()
                    .transition(.opacity.combined(with: .scale(scale: 1.04)))
            }
        }
        .animation(Theme.Motion.content, value: app.activeProfile?.id)
        #if !os(tvOS)
        // A TV's QR code, scanned with this phone, lands here: choose the account and approve.
        .sheet(item: $app.pendingPair) { request in
            NavigationStack { ApproveDeviceView(initialCode: request.code) }
                .environmentObject(app)
        }
        #endif
        .encoreCanvas()
        .playerPresentation(playback)
        #if os(macOS)
        // Encore draws its own controls over the artwork, lined up with the window buttons, as Safari
        // does. While a video plays the window is all picture.
        .background(WindowChromeController(hidden: playback.isPresenting, buttons: $windowButtons))
        #endif
        .task(id: LiveTVModel.Source(app)) { live.load(using: app) }
        .onChange(of: hasLiveTV) { _, has in if !has, tab == .live { tab = .home } }
        .environmentObject(live)
        .task { await check() }
    }

    private func check() async {
        func say(_ s: String) { print("CHECK " + s); fflush(stdout) }
        func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        func shot(_ n: String) async { say("SHOT \(n)"); await wait(4) }
        await wait(3)
        do { try await app.installAddon("https://raw.githubusercontent.com/yowmamasita/usa-tv-next/main/manifest.json") } catch { say("install failed \(error)") }
        await wait(1); tab = .live
        await wait(12); say("channels \(live.channels.count) categories \(live.categories) empty \(live.empty.count) failed \(live.failed)")
        for n in ["CBS", "Court TV", "Fox Weather"] { if let c = live.channels.first(where: { $0.name == n }), !live.isFavorite(c) { live.toggleFavorite(c) } }
        for i in 0..<30 { if !live.guide.programs.isEmpty { say("guide after \(i)s more, \(live.guide.programs.count) channels"); break }; await wait(1) }
        say("unmatched \(live.channels.filter { live.guide.programs[$0.id] == nil && !live.empty.contains($0.id) }.map(\.name))")
        await wait(2); await shot("1-page")
        for step in ["now", "later", "later", "earlier"] {
            NotificationCenter.default.post(name: .init("guide"), object: step); await wait(1.5)
            NotificationCenter.default.post(name: .init("guide"), object: "state"); await wait(0.5)
            if step == "now" { await shot("1b-focus") }
        }
        await shot("1c-later")
        let names = ["CNN", "ESPN", "TNT", "Court TV", "HGTV", "CBS"]
        guard let first = live.channels.first(where: { $0.name == names[0] }) else { say("no channel"); say("DONE"); return }
        playback.watch(first); await wait(0.35); await shot("2-tuning")
        for (i, n) in names.enumerated() {
            guard let s = LiveNowPlaying.shared.session, let c = live.channels.first(where: { $0.name == n }) else { continue }
            let t = Date(); if i > 0 { s.change(to: c) }
            while Date().timeIntervalSince(t) < 40 {
                if s.phase == .playing { break }
                if case .offAir = s.phase { break }
                await wait(0.05)
            }
            say("TUNE \(n): \(s.phase) after \(String(format: "%.1f", Date().timeIntervalSince(t)))s feed \(s.currentFeed ?? -1) of \(s.feeds.count) engine \(s.mpv != nil ? "mpv" : "native")")
            await wait(i < 2 ? 9 : 3)
            say("  then \(s.phase) \(s.quality ?? "-") captions \(s.hasCaptions)")
            if i == 1 {
                NotificationCenter.default.post(name: .init("check"), object: "controls"); await wait(1); await shot("3-controls")
                NotificationCenter.default.post(name: .init("check"), object: "list"); await wait(1.5); await shot("4-list")
                NotificationCenter.default.post(name: .init("check"), object: "closelist"); await wait(1)
            }
            if i == 2 { await shot("5-info"); let b = s.channel.name; s.change(by: 1); say("down from \(b) -> \(s.channel.name)"); await wait(6); s.change(by: -1); say("up -> \(s.channel.name)"); await wait(5) }
        }
        checkAllowsMPV = true
        if let s = LiveNowPlaying.shared.session, let c = live.channels.first(where: { $0.name == "ESPN" }) { say("mpv pass"); s.change(to: c); await wait(25); say("mpv pass over \(s.phase)") }
        playback.live = nil; await wait(2); say("recents \(live.recents.map(\.name))"); await shot("6-after"); say("DONE")
    }

    /// The Live TV section is there once an add-on with live channels is installed.
    private var hasLiveTV: Bool { !AddonService.liveCatalogs(from: app.settings.addons).isEmpty }

    /// An iPhone's tab bar holds five; with Live TV among them, Downloads moves into Library.
    private var showsDownloadsTab: Bool {
        #if os(iOS)
        return !(hasLiveTV && UIDevice.current.userInterfaceIdiom == .phone)
        #else
        return true
        #endif
    }

    @ViewBuilder private var tabs: some View {
        #if os(macOS)
        macTabs
        #else
        tabView
        #endif
    }

    #if os(macOS)
    /// Mac: every section fills the window, artwork edge to edge. Floating glass controls sit just after
    /// the window buttons: the sidebar button, a back button when there is somewhere to go back to, and
    /// a search pill that grows into a field when clicked. The sidebar slides in over the page (the page
    /// never shifts), and while it is open only its own button stays, to close it.
    private var macTabs: some View {
        ZStack(alignment: .topLeading) {
            // Every section keeps its own navigation while another is showing, like tabs.
            ZStack {
                section(.home, homeNav) { HomeView() }
                if hasLiveTV { section(.live, liveNav) { LiveTVView() } }
                section(.search, searchNav) { SearchView(query: $searchQuery) }
                section(.library, libraryNav) { LibraryView() }
                section(.downloads, downloadsNav) { DownloadsView() }
                section(.settings, settingsNav) { SettingsView() }
            }
            // A click anywhere on the page takes the focus out of the search field (the Mac doesn't do
            // that by itself for clicks on things that can't take focus), which folds an empty field.
            .simultaneousGesture(TapGesture().onEnded { if searchFocused { searchFocused = false } })

            // Always in place and slid in or out, rather than added and removed, so closing runs the
            // very same motion as opening, in reverse (a removed glass panel vanished abruptly).
            Color.black.opacity(sidebarOpen ? 0.28 : 0)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { setSidebar(false) }
                .allowsHitTesting(sidebarOpen)
            MacSidebar(selection: tab, hasLiveTV: hasLiveTV, headerHeight: controlsBottom) { select($0) }
                .offset(x: sidebarOpen ? 0 : -290)
                .opacity(sidebarOpen ? 1 : 0)
                .allowsHitTesting(sidebarOpen)
                .accessibilityHidden(!sidebarOpen)

            // On the window buttons' line, just after them (in full screen, where they're gone, the corner).
            controls
                .padding(.leading, windowButtons.fullScreen ? 20 : windowButtons.trailing + 16)
                .padding(.top, windowButtons.fullScreen ? 12 : max(4, windowButtons.midY - ChromeButton.size / 2))
                .opacity(playback.isPresenting ? 0 : 1)
        }
        .ignoresSafeArea(edges: .top)
        .animation(.smooth(duration: 0.38), value: searchExpanded)
        .animation(.smooth(duration: 0.3), value: navigator(for: tab).canGoBack)
        .onChange(of: app.household.id) { _, _ in
            for navigator in [homeNav, liveNav, searchNav, libraryNav, downloadsNav, settingsNav] { navigator.reset() }
        }
        .onChange(of: searchQuery) { _, query in
            if !query.isEmpty, tab != .search { tab = .search }
        }
        .onChange(of: searchFocused) { _, focused in
            // Clicking away folds the field back into its pill, unless it is holding a search.
            if !focused, searchQuery.isEmpty { searchExpanded = false }
        }
        .id(app.household.id)
    }

    /// Where the floating controls end, from the top of the window.
    private var controlsBottom: CGFloat {
        windowButtons.fullScreen ? 12 + ChromeButton.size : max(4, windowButtons.midY - ChromeButton.size / 2) + ChromeButton.size
    }

    private var controls: some View {
        HStack(spacing: 10) {
            // With the sidebar open the button becomes part of its header, beside the window buttons, as in
            // the Mac's own sidebars; closed, it floats as a glass circle.
            ChromeButton(systemImage: "sidebar.leading", help: sidebarOpen ? "Hide Sidebar" : "Show Sidebar",
                         glass: !sidebarOpen) {
                setSidebar(!sidebarOpen)
            }
            .keyboardShortcut("s", modifiers: [.command, .control])

            if !sidebarOpen {
                if navigator(for: tab).canGoBack {
                    ChromeButton(systemImage: "chevron.left", help: "Back") { navigator(for: tab).goBack() }
                        .keyboardShortcut("[", modifiers: .command)
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                }
                searchPill
                    .transition(.scale(scale: 0.6, anchor: .leading).combined(with: .opacity))
            }
        }
    }

    /// A magnifying glass that opens into a search field, and folds back when you click away.
    private var searchPill: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 18)
            if searchExpanded {
                TextField("Movies, Shows, and More", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($searchFocused)
                    .onSubmit { tab = .search }
                    .onExitCommand { closeSearch() }
                    .transition(.opacity)
                if !searchQuery.isEmpty {
                    Button { searchQuery = ""; searchFocused = true } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .transition(.opacity)
                }
            }
        }
        .padding(.horizontal, searchExpanded ? 12 : 0)
        .frame(width: searchExpanded ? 300 : ChromeButton.size, height: ChromeButton.size)
        .liquidGlass(in: Capsule())
        .contentShape(Capsule())
        .onTapGesture { openSearch() }
        .help("Search")
        .background {
            Button("Search") { openSearch() }
                .keyboardShortcut("f", modifiers: .command)
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func openSearch() {
        guard !searchExpanded else { searchFocused = true; return }
        searchExpanded = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { searchFocused = true }
    }

    private func closeSearch() {
        searchQuery = ""
        searchFocused = false
        searchExpanded = false
    }

    private func setSidebar(_ open: Bool) {
        if open { searchFocused = false }
        withAnimation(.smooth(duration: 0.42)) { sidebarOpen = open }
    }

    private func select(_ which: AppTab) {
        tab = which
        setSidebar(false)
        if which == .search {
            openSearch()
        } else if searchQuery.isEmpty == false {
            closeSearch()
        }
    }

    private func navigator(for which: AppTab) -> MacNavigator {
        switch which {
        case .home: homeNav
        case .live: liveNav
        case .search: searchNav
        case .library: libraryNav
        case .downloads: downloadsNav
        case .settings: settingsNav
        }
    }

    private func section<Content: View>(_ which: AppTab, _ navigator: MacNavigator,
                                        @ViewBuilder content: () -> Content) -> some View {
        MacSection(navigator: navigator, root: content())
            .environment(\.macNavigator, navigator)
            .environment(\.macChromeInset, controlsBottom)
            .opacity(tab == which ? 1 : 0)
            .allowsHitTesting(tab == which)
            .accessibilityHidden(tab != which)
    }
    #endif

    private var tabView: some View {
        TabView(selection: $tab) {
            Tab("Home", systemImage: "house", value: AppTab.home) {
                NavigationStack { HomeView().withRoutes() }
            }
            if hasLiveTV {
                Tab("Live TV", systemImage: "play.tv", value: AppTab.live) {
                    NavigationStack { LiveTVView().withRoutes() }
                }
            }
            Tab("Search", systemImage: "magnifyingglass", value: AppTab.search) {
                NavigationStack { SearchView().withRoutes() }
            }
            Tab("Library", systemImage: "rectangle.stack", value: AppTab.library) {
                NavigationStack { LibraryView(linksToDownloads: !showsDownloadsTab).withRoutes() }
            }
            #if !os(tvOS)
            // Offline viewing: not on Apple TV, which streams.
            if showsDownloadsTab {
                Tab("Downloads", systemImage: "arrow.down.circle", value: AppTab.downloads) {
                    NavigationStack { DownloadsView().withRoutes() }
                }
            }
            #endif
            Tab("Settings", systemImage: "gearshape", value: AppTab.settings) {
                NavigationStack { SettingsView().withRoutes() }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .id(app.household.id)   // a household switch rebuilds every screen from the new session
    }
}

extension View {
    func withRoutes() -> some View {
        navigationDestination(for: Route.self) { route in
            switch route {
            case .title(let meta): DetailView(preview: meta).pushedPage()
            case let .episode(meta, video): EpisodeDetailView(meta: meta, video: video).pushedPage()
            }
        }
    }
}

#if os(macOS)
import AppKit

/// Where the window's close / minimize / zoom buttons are, in the window's top-left coordinates, so
/// Encore's floating controls line up with them (centered on the same line, just after them).
struct MacWindowButtons: Equatable {
    var midY: CGFloat = 26
    var trailing: CGFloat = 72
    var fullScreen = false
}

/// Gives the window Safari's title bar: a tall, transparent unified toolbar with nothing in it, so the
/// window buttons sit lower, on the same line as Encore's glass controls, over full-size content. In
/// full screen the empty toolbar is taken away (it would show as a grey strip); while a video plays the
/// window buttons hide. Reports where the buttons are.
private struct WindowChromeController: NSViewRepresentable {
    let hidden: Bool
    @Binding var buttons: MacWindowButtons

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            context.coordinator.attach(window) { if buttons != $0 { buttons = $0 } }
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(kind)?.isHidden = hidden
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        private weak var window: NSWindow?
        private var tokens: [NSObjectProtocol] = []
        private var report: (MacWindowButtons) -> Void = { _ in }
        private lazy var toolbar: NSToolbar = {
            let toolbar = NSToolbar(identifier: "EncoreWindow")
            toolbar.showsBaselineSeparator = false
            toolbar.allowsUserCustomization = false
            return toolbar
        }()

        func attach(_ window: NSWindow, report: @escaping (MacWindowButtons) -> Void) {
            self.report = report
            guard window !== self.window else { return }
            self.window = window
            window.styleMask.insert(.fullSizeContentView)
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.toolbarStyle = .unified
            applyToolbar(fullScreen: window.styleMask.contains(.fullScreen))

            tokens.forEach(NotificationCenter.default.removeObserver)
            let center = NotificationCenter.default
            tokens = [
                center.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.applyToolbar(fullScreen: true) }
                },
                center.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.applyToolbar(fullScreen: false) }
                },
                center.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.measure() }
                },
            ]
        }

        private func applyToolbar(fullScreen: Bool) {
            guard let window else { return }
            window.toolbar = fullScreen ? nil : toolbar
            measure(fullScreen: fullScreen)
            // The title bar settles after the change; measure again once it has.
            DispatchQueue.main.async { [weak self] in self?.measure(fullScreen: fullScreen) }
        }

        private func measure(fullScreen: Bool? = nil) {
            guard let window, let content = window.contentView,
                  let zoom = window.standardWindowButton(.zoomButton), let host = zoom.superview else { return }
            let frame = host.convert(zoom.frame, to: nil)   // window coordinates, bottom-left origin
            let top = content.frame.height - frame.maxY
            report(MacWindowButtons(midY: top + frame.height / 2, trailing: frame.maxX,
                                    fullScreen: fullScreen ?? window.styleMask.contains(.fullScreen)))
        }

        deinit { tokens.forEach(NotificationCenter.default.removeObserver) }
    }
}

/// A Mac section: its root page in a navigation stack, with titles and episodes opened over it as
/// layers (see `MacNavigator`), each laid out at the full window size from its first frame.
private struct MacSection<Root: View>: View {
    @ObservedObject var navigator: MacNavigator
    let root: Root

    var body: some View {
        ZStack {
            NavigationStack(path: navigator.path) { root.withRoutes() }
                .allowsHitTesting(navigator.layers.isEmpty)
            ForEach(navigator.layers) { layer in
                NavigationStack(path: navigator.path) {
                    Group {
                        switch layer.route {
                        case .title(let meta): DetailView(preview: meta)
                        case let .episode(meta, video): EpisodeDetailView(meta: meta, video: video)
                        }
                    }
                    .withRoutes()
                }
                .opacity(navigator.shown.contains(layer.id) ? 1 : 0)
                .allowsHitTesting(layer.id == navigator.layers.last?.id && navigator.shown.contains(layer.id))
            }
        }
    }
}

/// A round glass button for the Mac's floating window controls.
private struct ChromeButton: View {
    static let size: CGFloat = 34
    let systemImage: String
    let help: String
    var glass = true
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(glass ? .primary : .secondary)
                .frame(width: Self.size, height: Self.size)
                .background {
                    if glass {
                        Color.clear.liquidGlass(in: Circle())
                    } else {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(.white.opacity(hovering ? 0.12 : 0))
                            .frame(width: 30, height: 26)
                    }
                }
                .scaleEffect(glass && hovering ? 1.06 : 1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.2), value: hovering)
    }
}

/// The Mac sidebar: a floating glass panel over the page, with the sections and who's watching.
private struct MacSidebar: View {
    let selection: RootView.AppTab
    let hasLiveTV: Bool
    /// The window buttons and the sidebar button sit in the panel's header, above the sections.
    let headerHeight: CGFloat
    let select: (RootView.AppTab) -> Void
    @EnvironmentObject private var app: AppModel

    private let items: [(RootView.AppTab, String, String)] = [
        (.home, "Home", "house"),
        (.live, "Live TV", "play.tv"),
        (.search, "Search", "magnifyingglass"),
        (.library, "Library", "rectangle.stack"),
        (.downloads, "Downloads", "arrow.down.circle"),
        (.settings, "Settings", "gearshape"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(items.filter { $0.0 != .live || hasLiveTV }, id: \.0) { item in
                SidebarRow(title: item.1, systemImage: item.2, selected: selection == item.0) { select(item.0) }
            }
            Spacer()
            if let profile = app.activeProfile {
                Button { app.showProfilePicker() } label: {
                    HStack(spacing: 10) {
                        ProfileAvatar(profile: profile, size: 30)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(profile.name).font(.system(size: 13, weight: .semibold))
                            Text("Switch Profile").font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(8)
                    .contentShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, headerHeight + 8)
        .padding(.bottom, 12)
        .frame(width: 250)
        .frame(maxHeight: .infinity)
        .liquidGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: .black.opacity(0.35), radius: 30, x: 8)
        // Close to the window's corner, so the window buttons and the sidebar button sit inside the
        // panel's header, exactly where they are with the sidebar closed.
        .padding(6)
    }
}

private struct SidebarRow: View {
    let title: String
    let systemImage: String
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 14, weight: selected ? .semibold : .regular))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(.white.opacity(selected ? 0.16 : hovering ? 0.08 : 0))
                }
                .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
#endif
