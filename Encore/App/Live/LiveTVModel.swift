import SwiftUI
import EncoreKit

/// The channels, this profile's favorites and recents, and the feeds last seen on each channel.
@MainActor
final class LiveTVModel: ObservableObject {
    /// What the line-up depends on: a change of any of these loads it again.
    struct Source: Hashable {
        let household: UUID
        let profile: UUID?
        let addons: [String]

        @MainActor init(_ app: AppModel) {
            household = app.household.id
            profile = app.activeProfile?.id
            addons = AddonService.liveCatalogs(from: app.settings.addons).map(\.id)
        }
    }

    @Published private(set) var channels: [LiveChannel] = []
    @Published private(set) var categories: [String] = []
    /// Channels with nothing to play right now.
    @Published private(set) var empty: Set<String> = []
    @Published private(set) var isLoading = false
    @Published private(set) var failed = false
    @Published private var state = LiveTVState()
    @Published private(set) var guide = LiveGuide()

    private var source: Source?
    private var store: LiveTVStore?
    private var profile: Profile?
    private var service = AddonService()
    private var addons: [Addon] = []
    private var loadedAt: Date?
    private var memory: [String: LiveMemory] = [:]
    private var feedCache: [String: (feeds: [AddonStream], at: Date)] = [:]
    private var lineup = LiveLineup()
    private var loader: Task<Void, Never>?
    private var checks: Task<Void, Never>?
    private var guideLoader: Task<Void, Never>?
    private var guideTriedAt: Date?

    // MARK: Loading

    func load(using app: AppModel) {
        let next = Source(app)
        guard next != source else { refresh(); return }
        let sameChannels = next.household == source?.household && next.addons == source?.addons
        source = next
        profile = app.activeProfile
        let store = LiveTVStore(scope: app.session.scope)
        self.store = store
        state = profile.map { store.state(for: $0.id) } ?? LiveTVState()
        if !sameChannels {
            service = app.session.addonService
            addons = app.settings.addons
            memory = store.memory()
            loader?.cancel()
            checks?.cancel()
            isLoading = false
            failed = false
            feedCache = [:]
            empty = []
            loadedAt = nil
        }
        // The last line-up first, so the page opens full and only changes if something did.
        lineup = next.addons.isEmpty ? LiveLineup() : sameChannels ? lineup : store.lineup() ?? LiveLineup()
        show(lineup)
        refresh()
    }

    /// Reads the line-up again when it's more than a few minutes old (or `force`).
    func refresh(force: Bool = false) {
        loadGuide()
        guard let source, !source.addons.isEmpty, !isLoading else { return }
        if !force, let loadedAt, Date().timeIntervalSince(loadedAt) < 600 { return }
        isLoading = true
        failed = false
        let service = self.service, addons = self.addons
        loader = Task { [weak self] in
            let result = await service.liveLineup(from: addons)
            guard !Task.isCancelled, let self else { return }
            self.isLoading = false
            self.failed = result == nil
            guard let result else { return }
            self.loadedAt = Date()
            self.lineup = result.lineup
            self.store?.save(result.lineup)
            withAnimation(Theme.Motion.content) { self.show(result.lineup) }
            self.checkEmpty(result.maybeEmpty)
        }
    }

    private func show(_ lineup: LiveLineup) {
        // A Kids profile sees children's channels only.
        let visible = profile?.isKids == true ? lineup.channels.filter(\.isForKids) : lineup.channels
        channels = GuideMatch.ordered(visible)
        loadGuide()
        categories = lineup.categories.filter { name in visible.contains { $0.categories.contains(name) } }
    }

    /// A catalog's own word that a channel has no streams is often out of date, so each is asked before
    /// its card is dimmed. A few at a time, quietly, after the page is up.
    private func checkEmpty(_ maybe: Set<String>) {
        checks?.cancel()
        empty.subtract(Set(channels.map(\.id)).subtracting(maybe))
        let doubtful = channels.filter { maybe.contains($0.id) }
        guard !doubtful.isEmpty else { return }
        let service = self.service, addons = self.addons
        checks = Task { [weak self] in
            var found = Set<String>()
            await withTaskGroup(of: (String, Bool).self) { group in
                var waiting = doubtful.makeIterator()
                func next() {
                    guard let channel = waiting.next() else { return }
                    group.addTask { (channel.id, await service.liveFeeds(channel, in: addons)?.isEmpty ?? false) }
                }
                for _ in 0..<6 { next() }
                for await (id, isEmpty) in group {
                    if isEmpty { found.insert(id) }
                    if !Task.isCancelled { next() }
                }
            }
            guard !Task.isCancelled, let self else { return }
            withAnimation(Theme.Motion.content) {
                self.empty.subtract(doubtful.map(\.id))
                self.empty.formUnion(found)
            }
        }
    }

    // MARK: Guide

    /// The saved guide at once, then a new one when it's a few hours old or for other channels.
    private func loadGuide() {
        let all = lineup.channels
        guard !all.isEmpty, guideLoader == nil else { return }
        let isCurrent = guide.channels == all.count && Date().timeIntervalSince(guide.fetchedAt) < 6 * 3600
        // A failure waits a few minutes before it's tried again.
        guard !isCurrent, guideTriedAt.map({ Date().timeIntervalSince($0) > 300 }) ?? true else { return }
        let needsSaved = guide.programs.isEmpty
        guideLoader = Task { [weak self] in
            var isFresh = false
            if needsSaved, let saved = await Task.detached(operation: { LiveGuideService.cached() }).value {
                self?.guide = saved
                isFresh = saved.channels == all.count && Date().timeIntervalSince(saved.fetchedAt) < 6 * 3600
            }
            if !isFresh {
                self?.guideTriedAt = Date()
                let fetched = await Task.detached(priority: .utility) { await LiveGuideService.fetch(for: all) }.value
                if let fetched { withAnimation(Theme.Motion.content) { self?.guide = fetched } }
            }
            self?.guideLoader = nil
        }
    }

    func program(on channel: LiveChannel, at now: Date = Date()) -> LiveProgram? { guide.program(on: channel.id, at: now) }

    /// The guide's rows: favorites first, and nothing that has nothing to play.
    func guideChannels(in category: String?) -> [LiveChannel] {
        if category == Self.favoritesName { return favorites }
        let playable = channels.filter { !empty.contains($0.id) && (category == nil || $0.categories.contains(category!)) }
        return playable.filter { isFavorite($0) } + playable.filter { !isFavorite($0) }
    }

    static let favoritesName = "Favorites"

    /// What the filter above the guide offers.
    var guideCategories: [String] { (favorites.isEmpty ? [] : [Self.favoritesName]) + categories }

    // MARK: Channels

    /// Only channels this profile may see, with the add-on's latest name and logo.
    var favorites: [LiveChannel] { current(state.favorites) }
    var recents: [LiveChannel] { current(state.recents) }

    private func current(_ saved: [LiveChannel]) -> [LiveChannel] {
        guard !saved.isEmpty else { return [] }
        let known = Dictionary(channels.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return saved.compactMap { known[$0.id] }
    }

    /// A category's channels, the ones that play first.
    func channels(in category: String) -> [LiveChannel] {
        let all = channels.filter { $0.categories.contains(category) }
        return all.filter { !empty.contains($0.id) } + all.filter { empty.contains($0.id) }
    }

    func search(_ query: String) -> [LiveChannel] { LiveLineup.search(query, in: channels) }

    func isFavorite(_ channel: LiveChannel) -> Bool { state.isFavorite(channel.id) }

    func toggleFavorite(_ channel: LiveChannel) {
        withAnimation(Theme.Motion.content) { state.toggleFavorite(channel) }
        saveState()
    }

    func watched(_ channel: LiveChannel) {
        state.watched(channel)
        saveState()
    }

    private func saveState() {
        guard let profile else { return }
        store?.save(state, for: profile.id)
    }

    // MARK: Feeds

    /// A channel's feeds. Ones fetched in the last few minutes (or ahead of time, see `prepare`) are instant.
    /// nil when the add-on couldn't be reached.
    func feeds(for channel: LiveChannel, fresh: Bool = false) async -> [AddonStream]? {
        if !fresh, let hit = feedCache[channel.id], Date().timeIntervalSince(hit.at) < 300 { return hit.feeds }
        guard let feeds = await service.liveFeeds(channel, in: addons) else { return feedCache[channel.id]?.feeds }
        feedCache[channel.id] = (feeds, Date())
        if feeds.isEmpty { empty.insert(channel.id) } else { empty.remove(channel.id) }
        return feeds
    }

    /// Looks up the feeds of the channels either side, so changing channel starts at once.
    func prepare(around channel: LiveChannel) {
        for step in [1, -1] {
            guard let next = neighbor(of: channel, step: step) else { continue }
            Task { _ = await feeds(for: next) }
        }
    }

    func neighbor(of channel: LiveChannel, step: Int) -> LiveChannel? {
        LiveLineup.neighbor(of: channel.id, step: step, in: channels, skipping: empty)
    }

    func memory(for channel: LiveChannel) -> LiveMemory? { memory[channel.id] }

    func remember(_ attempt: LiveTuner.Attempt, for channel: LiveChannel) {
        memory[channel.id] = LiveMemory(url: attempt.source.url, engine: attempt.engine)
        store?.save(memory)
    }
}
