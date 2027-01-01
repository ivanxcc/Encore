import Foundation

/// One live channel: what an add-on's `tv` catalog lists, with its name tidied and its categories.
public struct LiveChannel: Codable, Hashable, Identifiable, Sendable {
    public var meta: MetaPreview
    public var categories: [String]

    public var id: String { meta.id }
    public var name: String { meta.name }
    public var logo: URL? { meta.logo ?? meta.poster }

    public init(meta: MetaPreview, categories: [String] = []) {
        var meta = meta
        // "National Geographic  Wild", "CW ": add-ons leave stray spaces in names.
        meta.name = meta.name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        self.meta = meta
        self.categories = categories
    }

    /// Whether a Kids profile may see it: the add-on files it under children's channels.
    public var isForKids: Bool {
        categories.contains { category in
            ["kid", "child", "cartoon"].contains { category.localizedCaseInsensitiveContains($0) }
        }
    }
}

/// Every channel the installed live TV add-ons offer, in add-on order.
public struct LiveLineup: Codable, Hashable, Sendable {
    public var channels: [LiveChannel]
    /// In the order the add-ons list them.
    public var categories: [String]

    public init(channels: [LiveChannel] = [], categories: [String] = []) {
        self.channels = channels; self.categories = categories
    }

    public func channels(in category: String) -> [LiveChannel] {
        channels.filter { $0.categories.contains(category) }
    }

    /// Channels whose name matches what was typed: names starting with it first ("fx" finds FX before
    /// "Spectrum FX"), ignoring spaces and punctuation ("aande", "hbo2").
    public static func search(_ query: String, in channels: [LiveChannel]) -> [LiveChannel] {
        let wanted = key(query)
        guard !wanted.isEmpty else { return [] }
        let hits = channels.compactMap { channel -> (Int, LiveChannel)? in
            let name = key(channel.name)
            if name == wanted { return (0, channel) }
            if name.hasPrefix(wanted) { return (1, channel) }
            return name.contains(wanted) ? (2, channel) : nil
        }
        return hits.enumerated().sorted { ($0.element.0, $0.offset) < ($1.element.0, $1.offset) }.map(\.element.1)
    }

    private static func key(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: "&", with: "and").filter { $0.isLetter || $0.isNumber }
    }

    /// The channel `step` places from `id`, skipping the ones with nothing to play, around the ends.
    public static func neighbor(of id: String, step: Int, in channels: [LiveChannel], skipping empty: Set<String> = []) -> LiveChannel? {
        guard step != 0, !channels.isEmpty else { return nil }
        let count = channels.count
        // A channel that isn't in the list (opened from Favorites after it was dropped) starts at an end.
        var index = channels.firstIndex { $0.id == id } ?? (step > 0 ? -1 : count)
        for _ in 0..<count {
            index = ((index + (step > 0 ? 1 : -1)) % count + count) % count
            let channel = channels[index]
            if channel.id == id { return nil }
            if !empty.contains(channel.id) { return channel }
        }
        return nil
    }
}

// MARK: - Add-ons

/// A live catalog entry: a normal preview, the single `genre` some add-ons use, and the streams some
/// add-ons list right in the catalog.
private struct LiveEntry: Decodable {
    let meta: MetaPreview
    let genre: String?
    let listsNoStreams: Bool

    init(from decoder: Decoder) throws {
        meta = try MetaPreview(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        genre = try? c.decodeIfPresent(String.self, forKey: .genre)
        listsNoStreams = (try? c.decodeIfPresent([Lossy<AddonStream>].self, forKey: .streams))?.isEmpty ?? false
    }

    private enum CodingKeys: String, CodingKey { case genre, streams }
}

private struct LiveCatalogResponse: Decodable { let metas: [Lossy<LiveEntry>]? }

public extension AddonService {
    /// Stremio's type for live channels ("channel" is for YouTube-style channels of videos).
    static func isLive(type: String) -> Bool { type == "tv" }

    /// The live TV catalogs the add-ons offer: every `tv` catalog that needs nothing, or only a genre.
    static func liveCatalogs(from addons: [Addon]) -> [CatalogRef] {
        addons.flatMap { addon in
            addon.manifest.catalogs
                .filter { catalog in
                    isLive(type: catalog.type)
                        && (catalog.extra ?? []).allSatisfy { $0.isRequired != true || ($0.name == "genre" && $0.options?.isEmpty == false) }
                }
                .map { CatalogRef(addon: addon, catalog: $0) }
        }
    }

    struct LiveResult: Sendable {
        public var lineup: LiveLineup
        /// Channels the catalog itself says have no streams. Only a hint: catalogs lag behind.
        public var maybeEmpty: Set<String>
    }

    /// Every channel of every live catalog. nil when none of them answered.
    func liveLineup(from addons: [Addon]) async -> LiveResult? {
        let refs = Self.liveCatalogs(from: addons)
        let pages = await withTaskGroup(of: (Int, [LiveEntry]?).self) { group in
            for (index, ref) in refs.enumerated() {
                group.addTask { (index, await liveEntries(ref)) }
            }
            var all: [Int: [LiveEntry]] = [:]
            for await (index, entries) in group { all[index] = entries }
            return all
        }
        guard !pages.isEmpty else { return nil }

        var channels: [LiveChannel] = [], seen: [String: Int] = [:], categories: [String] = [], empty = Set<String>()
        for (index, ref) in refs.enumerated() {
            guard let entries = pages[index] else { continue }
            let used = Set(entries.flatMap { Self.categories(of: $0, in: ref) })
            for name in ref.catalog.genres where used.contains(name) && !categories.contains(name) { categories.append(name) }
            for entry in entries {
                let own = Self.categories(of: entry, in: ref)
                for name in own where !categories.contains(name) { categories.append(name) }
                if let at = seen[entry.meta.id] {
                    // The same channel in a second catalog: one channel, in both categories.
                    for name in own where !channels[at].categories.contains(name) { channels[at].categories.append(name) }
                    continue
                }
                seen[entry.meta.id] = channels.count
                channels.append(LiveChannel(meta: entry.meta, categories: own))
                if entry.listsNoStreams { empty.insert(entry.meta.id) }
            }
        }
        return LiveResult(lineup: LiveLineup(channels: channels, categories: categories), maybeEmpty: empty)
    }

    private static func categories(of entry: LiveEntry, in ref: CatalogRef) -> [String] {
        let named = (entry.meta.genres ?? []) + (entry.genre.map { [$0] } ?? [])
        var seen = Set<String>()
        let own = named.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && seen.insert($0).inserted }
        return own.isEmpty ? [ref.title] : own
    }

    private func liveEntries(_ ref: CatalogRef) async -> [LiveEntry]? {
        // A catalog that insists on a genre is asked for each of them.
        let needsGenre = ref.catalog.extra?.contains { $0.name == "genre" && $0.isRequired == true } ?? false
        let genres: [String?] = needsGenre ? ref.catalog.genres.prefix(40).map { $0 } : [nil]
        var all: [LiveEntry] = [], ids = Set<String>(), answered = false
        for genre in genres {
            var skip = 0
            while skip < 5000 {
                var extra: [(String, String)] = []
                if let genre { extra.append(("genre", genre)) }
                if skip > 0 { extra.append(("skip", String(skip))) }
                let url = ref.addon.resourceURL("catalog", type: ref.catalog.type, id: ref.catalog.id, extra: extra)
                guard let page = try? await http.get(url, as: LiveCatalogResponse.self, timeout: 20) else { break }
                answered = true
                let entries = page.metas?.compactMap(\.value) ?? []
                let fresh = entries.filter { ids.insert($0.meta.id).inserted }
                all += fresh
                guard ref.catalog.supportsSkip, !fresh.isEmpty else { break }
                skip += entries.count
            }
        }
        return answered ? all : nil
    }

    /// A channel's feeds right now, in the add-on's order. nil when no add-on answered.
    func liveFeeds(_ channel: LiveChannel, in addons: [Addon]) async -> [AddonStream]? {
        let candidates = addons.filter { $0.manifest.supports("stream", type: channel.meta.type, id: channel.id) }
        let http = self.http
        let answers = await withTaskGroup(of: (Int, [AddonStream]?).self) { group in
            for (index, addon) in candidates.enumerated() {
                group.addTask {
                    let url = addon.resourceURL("stream", type: channel.meta.type, id: channel.id)
                    let response = try? await http.get(url, as: StreamsResponse.self, timeout: 8)
                    return (index, response.map { $0.streams?.compactMap(\.value) ?? [] })
                }
            }
            var all: [Int: [AddonStream]] = [:]
            for await (index, streams) in group { all[index] = streams }
            return all
        }
        guard !answers.isEmpty else { return nil }
        return LiveFeed.playable(answers.sorted { $0.key < $1.key }.flatMap(\.value))
    }
}
