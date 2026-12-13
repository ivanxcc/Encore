import Foundation

/// What the connection to the sources can carry, and what a source needs.
///
/// A debrid host serves a file over one connection, and that connection, not the home's line, is what
/// limits a stream: a 4K remux averages 60–90 Mbit/s and peaks well above, more than one connection to
/// many hosts sustains. Encore learns the speed it actually gets while playing, and prefers sources
/// whose bitrate fits under it with room for the peaks.
public struct Bandwidth: Hashable, Sendable {
    /// Measured download speed, in bits per second.
    public var bitsPerSecond: Double
    /// The film's or episode's length, to turn a file's size into its bitrate.
    public var runtime: TimeInterval?

    public init(bitsPerSecond: Double, runtime: TimeInterval?) {
        self.bitsPerSecond = bitsPerSecond
        self.runtime = runtime
    }

    /// A source fits when its average bitrate leaves this share of the speed for its peaks.
    public static let headroom = 0.75

    /// A file's average bitrate (bits per second), from its size and the runtime; nil when either is unknown.
    public static func bitrate(of traits: StreamTraits, runtime: TimeInterval?) -> Double? {
        guard let size = traits.sizeBytes, size > 0, let runtime, runtime > 600 else { return nil }
        return Double(size) * 8 / runtime
    }

    /// Whether a source's bitrate fits under this speed (unknown sizes fit: there's nothing to go on).
    public func fits(_ traits: StreamTraits) -> Bool {
        guard let rate = Self.bitrate(of: traits, runtime: runtime) else { return true }
        return rate <= bitsPerSecond * Self.headroom
    }

    /// "148 min", "2h 28min", "1 h 5 m", "90" -> seconds.
    public static func runtime(from text: String?) -> TimeInterval? {
        guard let text = text?.lowercased(), !text.isEmpty else { return nil }
        var minutes = 0.0
        let scanner = Scanner(string: text)
        var found = false
        while !scanner.isAtEnd {
            if let number = scanner.scanDouble() {
                let unit = scanner.scanCharacters(from: .letters) ?? ""
                if unit.hasPrefix("h") { minutes += number * 60 } else { minutes += number }
                found = true
            } else {
                _ = scanner.scanCharacter()
            }
        }
        return found && minutes > 0 ? minutes * 60 : nil
    }

    /// When the playing source can't keep up: the best other source that fits this speed, no lower than
    /// 1080p unless nothing sharper fits, and ready to stream now. Candidates are best first.
    public func smoother(than current: RankedStream, in candidates: [RankedStream]) -> RankedStream? {
        let currentRate = Self.bitrate(of: current.traits, runtime: runtime)
        let options = candidates.filter { candidate in
            guard candidate.id != current.id, !candidate.traits.isCam, !candidate.traits.isUncached,
                  candidate.stream.url != nil else { return false }
            guard let rate = Self.bitrate(of: candidate.traits, runtime: runtime) else { return false }
            // Lighter than what's struggling, and within what the connection gave.
            if let currentRate, rate >= currentRate * 0.85 { return false }
            return rate <= bitsPerSecond * Self.headroom
        }
        let sharp = options.filter { $0.traits.resolution >= .hd1080 }
        return (sharp.first ?? options.first { $0.traits.resolution >= .hd720 })
    }
}
