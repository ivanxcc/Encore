import Foundation

/// One film or episode played in the app, as the owner of the Encore Cloud sees it on the Admin page: what
/// Encore Web reports to its server, for the apps. Every report carries the whole play so far.
public struct PlayReport: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var episode: String?
    public var type: String
    public var metaId: String
    public var profile: String?
    /// "4K", "1080p"
    public var quality: String?
    /// The add-on the source came from. Never its address: that can hold account keys.
    public var source: String?
    /// "direct", or "downloaded" for a file on the device.
    public var mode: String?
    /// From pressing play to the first frame.
    public var startMs = 0
    /// Seconds of actual playing: not paused, not skipped over.
    public var watched: TimeInterval = 0
    public var stalls = 0
    /// Sources that failed.
    public var errors = 0
    public var problem: String?
    public var ended = false

    public init(id: String = UUID().uuidString, title: String, episode: String? = nil, type: String, metaId: String, profile: String? = nil) {
        self.id = id; self.title = title; self.episode = episode
        self.type = type; self.metaId = metaId; self.profile = profile
    }
}

/// Keeps a play's report up to date and says when it's worth sending. Time is passed in, so it can be tested.
public struct PlayTracker: Sendable {
    public static let interval: TimeInterval = 60

    public private(set) var report: PlayReport
    private let requestedAt: Date
    private var lastTick: (at: Date, position: TimeInterval)?
    private var lastSent: Date?

    public init(_ report: PlayReport, requestedAt: Date) {
        self.report = report
        self.requestedAt = requestedAt
    }

    /// Nothing is reported until a picture has been on screen, or everything failed.
    public var hasStarted: Bool { report.startMs > 0 }

    /// The first frame of a source. A later one (a failed source, a smoother one) keeps the first start time.
    public mutating func started(quality: String?, source: String?, mode: String, at now: Date) -> PlayReport {
        if report.startMs == 0 { report.startMs = max(1, Int(now.timeIntervalSince(requestedAt) * 1000)) }
        report.quality = quality; report.source = source; report.mode = mode
        lastTick = nil
        lastSent = now
        return report
    }

    /// The player's position, about once a second. Returns a report to send when one is due.
    public mutating func progressed(to position: TimeInterval, at now: Date) -> PlayReport? {
        guard hasStarted else { return nil }
        if let last = lastTick {
            let elapsed = now.timeIntervalSince(last.at)
            // Real playing moves on, and takes real time. A long gap is a pause or a device asleep.
            if position > last.position, elapsed > 0, elapsed < 10 { report.watched += elapsed }
        }
        if lastTick?.position != position { lastTick = (now, position) } else { lastTick?.at = now }
        guard let sent = lastSent, now.timeIntervalSince(sent) >= Self.interval else { return nil }
        lastSent = now
        return report
    }

    public mutating func stalled() { report.stalls += 1 }
    public mutating func sourceFailed() { report.errors += 1 }

    /// It was left, it finished, or nothing could be played. nil when there is nothing worth telling.
    public mutating func ended(problem: String? = nil) -> PlayReport? {
        guard !report.ended, hasStarted || problem != nil else { return nil }
        report.ended = true
        report.problem = problem
        return report
    }
}
