import Foundation

/// A profile's favorites and recently watched channels.
public struct LiveTVState: Codable, Hashable, Sendable {
    public var favorites: [LiveChannel]
    public var recents: [LiveChannel]
    public static let maxRecents = 12

    public init(favorites: [LiveChannel] = [], recents: [LiveChannel] = []) {
        self.favorites = favorites; self.recents = recents
    }

    public func isFavorite(_ id: String) -> Bool { favorites.contains { $0.id == id } }

    public mutating func toggleFavorite(_ channel: LiveChannel) {
        if isFavorite(channel.id) { favorites.removeAll { $0.id == channel.id } } else { favorites.append(channel) }
    }

    public mutating func watched(_ channel: LiveChannel) {
        recents.removeAll { $0.id == channel.id }
        recents.insert(channel, at: 0)
        recents = Array(recents.prefix(Self.maxRecents))
    }
}

/// Live TV's files in a household: each profile's channels, the last line-up (so the page opens full),
/// and the feed that worked last on each channel.
public struct LiveTVStore: Sendable {
    private let scope: HouseholdScope
    static let maxRemembered = 150

    public init(scope: HouseholdScope) { self.scope = scope }

    private func stateFile(_ profile: UUID) -> JSONFile<LiveTVState> { scope.file("live-\(profile.uuidString).json") }
    private var lineupFile: JSONFile<LiveLineup> { scope.file("live-lineup.json") }
    private var memoryFile: JSONFile<[String: LiveMemory]> { scope.file("live-feeds.json") }

    public func state(for profile: UUID) -> LiveTVState { stateFile(profile).load() ?? LiveTVState() }
    public func save(_ state: LiveTVState, for profile: UUID) { try? stateFile(profile).save(state) }

    public func lineup() -> LiveLineup? { lineupFile.load() }
    public func save(_ lineup: LiveLineup) { try? lineupFile.save(lineup) }

    public func memory() -> [String: LiveMemory] { memoryFile.load() ?? [:] }
    public func save(_ memory: [String: LiveMemory]) {
        let newest = memory.sorted { $0.value.at > $1.value.at }.prefix(Self.maxRemembered)
        try? memoryFile.save(Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) }))
    }
}
