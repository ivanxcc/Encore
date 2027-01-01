import Foundation

/// What a channel's feeds are called and which can play.
public enum LiveFeed {
    /// Web addresses only, each once, in the add-on's own order: unlike films, live add-ons put the right
    /// region and the steadiest feed first, so a sharper label ("FHD") never jumps the queue. Sound-only
    /// feeds go last.
    public static func playable(_ streams: [AddonStream]) -> [AddonStream] {
        var seen = Set<URL>()
        let usable = streams.filter { stream in
            guard let url = stream.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  url.host?.isEmpty == false else { return false }
            return seen.insert(url).inserted
        }
        return usable.filter { !isSoundOnly($0) } + usable.filter(isSoundOnly)
    }

    public static func isSoundOnly(_ stream: AddonStream) -> Bool {
        let name = (stream.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return name == "audio" || name.contains("audio only") || name == "radio"
    }

    /// "Feed 3 · HD", for choosing one by hand.
    public static func label(_ stream: AddonStream, number: Int) -> String {
        let name = (stream.name ?? "").split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let unverified = stream.details.localizedCaseInsensitiveContains("unverified")
        return ["Feed \(number)", name.isEmpty || name.count > 24 ? nil : name, unverified ? "Unverified" : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

/// The feed (and player) that worked last time on a channel.
public struct LiveMemory: Codable, Hashable, Sendable {
    public var url: URL
    public var engine: String
    public var at: Date

    public init(url: URL, engine: PlaybackSource.Engine, at: Date = Date()) {
        self.url = url; self.engine = engine.rawValue; self.at = at
    }
}

/// Finds a feed that plays, quickly, and keeps the channel on when one drops.
///
///  - The feed that worked last time goes first, then the add-on's order, at most `maxFeeds` of them.
///  - A feed Apple's player can't decode goes straight to libmpv. One that's silent or refuses is left for
///    the next feed, and only tried in libmpv once the others have had their turn.
///  - A feed that stops while playing is reconnected once; if it stops again within a minute, it's dropped.
public struct LiveTuner: Sendable {
    public struct Attempt: Hashable, Sendable {
        /// The feed's place in the channel's list.
        public let feed: Int
        public let source: PlaybackSource
        public let engine: PlaybackSource.Engine

        /// How long to wait for a feed that sends nothing at all, and for one that is clearly arriving.
        public var silentTimeout: TimeInterval { engine == .native ? 6 : 10 }
        public var arrivingTimeout: TimeInterval { engine == .native ? 14 : 20 }
    }

    public enum Failure: Sendable {
        case timedOut
        /// The server refused or couldn't be reached.
        case unreachable
        /// It arrived, but this player can't play it.
        case unplayable
    }

    public static let maxFeeds = 6
    public static let maxSecondChances = 3

    private var queue: [Attempt] = []
    private var secondChances = 0
    private var tried = Set<Int>()
    private var lastInterruption: Date?
    public private(set) var current: Attempt?

    /// How many different feeds have been tried, counting this one.
    public var feedNumber: Int { max(1, tried.count) }

    /// - Parameter chosen: a feed picked by hand, tried first.
    public init(feeds: [AddonStream], title: String, memory: LiveMemory? = nil, chosen: Int? = nil) {
        var order = Array(feeds.indices)
        func lift(_ index: Int) {
            order.removeAll { $0 == index }
            order.insert(index, at: 0)
        }
        let remembered = memory.flatMap { memory in feeds.firstIndex { $0.url == memory.url } }
        if let remembered { lift(remembered) }
        if let chosen, feeds.indices.contains(chosen) { lift(chosen) }
        for index in order {
            guard queue.count < Self.maxFeeds else { break }
            guard let source = PlaybackSource.resolve(feeds[index], streamingServer: nil, title: title) else { continue }
            var engine = source.preferredEngine
            if index == remembered, let known = memory.flatMap({ PlaybackSource.Engine(rawValue: $0.engine) }) { engine = known }
            queue.append(Attempt(feed: index, source: source, engine: engine))
        }
        advance()
    }

    @discardableResult
    private mutating func advance() -> Attempt? {
        current = queue.isEmpty ? nil : queue.removeFirst()
        if let current { tried.insert(current.feed) }
        return current
    }

    /// The current attempt didn't start. The next thing to try, or nil when everything has been.
    public mutating func failed(_ failure: Failure) -> Attempt? {
        if let current, current.engine == .native, secondChances < Self.maxSecondChances {
            secondChances += 1
            let again = Attempt(feed: current.feed, source: current.source, engine: .mpv)
            if failure == .unplayable { queue.insert(again, at: 0) } else { queue.append(again) }
        }
        return advance()
    }

    /// The channel was playing and stopped. Usually the same feed again; a feed that keeps stopping is left.
    public mutating func interrupted(at now: Date = Date()) -> Attempt? {
        defer { lastInterruption = now }
        if let last = lastInterruption, now.timeIntervalSince(last) < 60 { return advance() }
        return current
    }
}
