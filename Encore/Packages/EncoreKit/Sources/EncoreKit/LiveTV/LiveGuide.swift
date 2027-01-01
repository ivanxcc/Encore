import Foundation

/// One program in the guide.
public struct LiveProgram: Codable, Hashable, Sendable {
    public var title: String
    public var summary: String?
    public var start: Date
    public var end: Date
    public var image: URL?
    public var isLive: Bool

    public init(title: String, summary: String? = nil, start: Date, end: Date, image: URL? = nil, isLive: Bool = false) {
        self.title = title; self.summary = summary; self.start = start; self.end = end
        self.image = image; self.isLive = isLive
    }

    public func isOn(at now: Date) -> Bool { start <= now && now < end }

    /// How far through it is, 0 to 1.
    public func progress(at now: Date) -> Double {
        let length = end.timeIntervalSince(start)
        return length > 0 ? min(1, max(0, now.timeIntervalSince(start) / length)) : 0
    }
}

/// What's on each channel, by channel id, in time order.
public struct LiveGuide: Codable, Sendable {
    public var fetchedAt: Date
    public var programs: [String: [LiveProgram]]
    /// The channels it was made for, so a different line-up fetches its own.
    public var channels: Int

    public init(fetchedAt: Date = .distantPast, programs: [String: [LiveProgram]] = [:], channels: Int = 0) {
        self.fetchedAt = fetchedAt; self.programs = programs; self.channels = channels
    }

    public func program(on channel: String, at now: Date) -> LiveProgram? {
        programs[channel]?.first { $0.isOn(at: now) }
    }

    public func next(on channel: String, after now: Date) -> LiveProgram? {
        programs[channel]?.first { $0.start > now }
    }

    /// A row of the guide: the programs between two times with every gap filled in (`program` nil), so the
    /// row has no holes.
    public func row(_ channel: String, from: Date, to: Date) -> [LiveSlot] {
        var slots: [LiveSlot] = [], at = from
        for program in programs[channel] ?? [] where program.end > from && program.start < to {
            let start = max(program.start, at), end = min(program.end, to)
            guard end > start else { continue }
            if start > at { slots.append(LiveSlot(start: at, end: start, program: nil)) }
            slots.append(LiveSlot(start: start, end: end, program: program))
            at = end
        }
        if at < to { slots.append(LiveSlot(start: at, end: to, program: nil)) }
        return slots
    }
}

public struct LiveSlot: Hashable, Sendable {
    public var start: Date
    public var end: Date
    public var program: LiveProgram?
}

// MARK: - Which guide channel is which

public enum GuideMatch {
    /// ABC, CBS, NBC, Fox, PBS and The CW are different in every city, and the free feeds under those names
    /// are mostly local stations' own streams. The network's schedule would describe something else.
    static let broadcast: Set<String> = ["abc", "cbs", "nbc", "fox", "pbs", "cw"]

    public static func isBroadcastNetwork(_ name: String) -> Bool { broadcast.contains(key(name)) }

    /// The channels most people look for, in the order the guide lists them.
    private static let popular: [String: Int] = {
        let names = ["ESPN", "CNN", "Fox News", "MSNBC", "TNT", "TBS", "USA", "ESPN 2", "FS1", "NFL Network", "NFL RedZone", "NBA TV",
                     "MLB Network", "NHL Network", "HBO", "AMC", "FX", "HGTV", "Food Network", "Discovery Channel", "History", "A&E",
                     "Bravo", "TLC", "Comedy Central", "MTV", "Paramount Network", "Syfy", "Disney Channel", "Nickelodeon",
                     "Cartoon Network", "Hallmark Channel", "Lifetime", "National Geographic", "Animal Planet", "BET", "CNBC",
                     "The Weather Channel", "Showtime", "Starz"]
        return Dictionary(names.enumerated().map { (key($0.element), $0.offset) }, uniquingKeysWith: { a, _ in a })
    }()

    /// Well-known channels first, then the add-on's order, then the networks whose own programs aren't here.
    public static func ordered(_ channels: [LiveChannel]) -> [LiveChannel] {
        func place(_ name: String) -> Int { isBroadcastNetwork(name) ? 2000 : popular[key(name)] ?? 1000 }
        return channels.enumerated().map { (place($0.element.name), $0.offset, $0.element) }
            .sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map { $0.2 }
    }

    private static let filler: Set<String> = ["hd", "sd", "us", "channel", "network", "television", "tv", "the",
                                              "east", "eastern", "feed", "stream", "streaming"]
    /// Names a guide writes differently from everyone else.
    private static let aliases = [
        "mtvmusic": "mtv", "mtv2music": "mtv2", "msnow": "msnbc", "disneyjunior": "disneyjr", "cspan1": "cspan",
        "homeandgarden": "hgtv", "turnerclassicmovies": "tcm", "lmn": "lifetimemovie", "lifetimemovies": "lifetimemovie",
        "bbcworldnews": "bbcnews", "sny": "sportsnetnewyork", "awe": "aweawealthofentertainment", "estrellatv": "estrella",
        "paramountandwithshowtime": "showtime", "telemundosatellite": "telemundo",
    ]

    /// "The Weather Channel HD" and "Weather Channel" are both "weather".
    static func key(_ name: String) -> String {
        var text = name.lowercased()
        while let open = text.firstIndex(of: "("), let close = text[open...].firstIndex(of: ")") {
            text.removeSubrange(open...close)
        }
        text = text.replacingOccurrences(of: "&", with: " and ").replacingOccurrences(of: "+", with: " and ")
        let words = text.split { !($0.isLetter || $0.isNumber) }.map(String.init)
        let telling = words.filter { !filler.contains($0) }
        let key = (telling.isEmpty ? words : telling).joined()
        return aliases[key] ?? key
    }

    /// Lower is better: the national, eastern feed before a Pacific or alternate one, then the plainest name.
    static func rank(_ name: String) -> Int {
        let lower = name.lowercased()
        return name.count + (["pacific", "west", "alternate"].contains { lower.contains($0) } ? 1000 : 0)
    }
}

// MARK: - XMLTV

/// Reads an XMLTV guide a piece at a time, keeping only the wanted channels and hours. These files unpack
/// to around 80 MB, so nothing but the unfinished end of the last piece is held on to.
public final class XMLTVReader {
    private let from: Date
    private let to: Date
    private var wanted: [String: [String]] = [:]      // name key -> our channel ids
    private var best: [String: (id: String, rank: Int)] = [:]   // name key -> guide channel
    private var targets: [String: [String]]?          // guide channel -> our channel ids
    private var pending: [UInt8] = []
    private var found: [String: [LiveProgram]] = [:]

    public init(channels: [LiveChannel], from: Date, to: Date) {
        self.from = from; self.to = to
        for channel in channels where !GuideMatch.isBroadcastNetwork(channel.name) {
            wanted[GuideMatch.key(channel.name), default: []].append(channel.id)
        }
    }

    public func read(_ bytes: some Sequence<UInt8>) {
        pending.append(contentsOf: bytes)
        let used = pending.withUnsafeBufferPointer { scan($0) }
        pending.removeFirst(used)
    }

    /// The programs by our channel ids, in order, each starting no earlier than the last one ended.
    public func finish() -> [String: [LiveProgram]] {
        found.mapValues { programs in
            var tidy: [LiveProgram] = []
            for program in programs.sorted(by: { $0.start < $1.start }) {
                if let last = tidy.last, program.start < last.end { continue }
                tidy.append(program)
            }
            return tidy
        }
    }

    private static let channelOpen = Array("<channel ".utf8), channelClose = Array("</channel>".utf8)
    private static let programOpen = Array("<programme ".utf8), programClose = Array("</programme>".utf8)

    /// Handles every whole element; returns how many bytes are finished with.
    private func scan(_ buffer: UnsafeBufferPointer<UInt8>) -> Int {
        var at = 0
        while let open = Self.find(UInt8(ascii: "<"), in: buffer, from: at) {
            let isChannel = Self.matches(Self.channelOpen, in: buffer, at: open)
            let isProgram = !isChannel && Self.matches(Self.programOpen, in: buffer, at: open)
            guard isChannel || isProgram else {
                // Possibly the start of one that's cut off here: keep it for the next piece.
                if buffer.count - open < Self.programOpen.count { return open }
                at = open + 1
                continue
            }
            guard let close = Self.find(isChannel ? Self.channelClose : Self.programClose, in: buffer, from: open) else { return open }
            let element = UnsafeBufferPointer(rebasing: buffer[open..<close])
            if isChannel { channel(String(decoding: element, as: UTF8.self)) } else { program(element) }
            at = close
        }
        return buffer.count
    }

    private func channel(_ xml: String) {
        guard let id = Self.attribute("id", in: xml) else { return }
        for name in Self.texts("display-name", in: xml).prefix(3) {
            let key = GuideMatch.key(name), rank = GuideMatch.rank(name)
            guard wanted[key] != nil else { continue }
            if let current = best[key], current.rank <= rank { continue }
            best[key] = (id, rank)
        }
    }

    private func program(_ element: UnsafeBufferPointer<UInt8>) {
        // Channels all come first in the file.
        if targets == nil {
            targets = best.reduce(into: [:]) { $0[$1.value.id, default: []] += wanted[$1.key] ?? [] }
        }
        guard let headEnd = Self.find(UInt8(ascii: ">"), in: element, from: 0) else { return }
        let head = String(decoding: UnsafeBufferPointer(rebasing: element[0..<headEnd]), as: UTF8.self)
        guard let id = Self.attribute("channel", in: head), let ours = targets?[id],
              let start = Self.attribute("start", in: head).flatMap(Self.date),
              let end = Self.attribute("stop", in: head).flatMap(Self.date),
              end > from, start < to, end > start else { return }
        let xml = String(decoding: UnsafeBufferPointer(rebasing: element[headEnd...]), as: UTF8.self)
        guard var title = Self.texts("title", in: xml).first, !title.isEmpty else { return }
        var isLive = xml.contains("<live")
        if title.hasPrefix("Live: ") { title.removeFirst(6); isLive = true }
        if title.uppercased() == "SIGN OFF" { title = "Off Air" }
        let image = xml.range(of: "<icon ").flatMap { Self.attribute("src", in: String(xml[$0.lowerBound...].prefix(400))) }
        let program = LiveProgram(title: title, summary: Self.texts("desc", in: xml).first, start: start, end: end,
                                  image: image.flatMap(URL.init(string:)), isLive: isLive)
        for channel in ours { found[channel, default: []].append(program) }
    }

    // MARK: Pieces

    private static func find(_ byte: UInt8, in buffer: UnsafeBufferPointer<UInt8>, from: Int) -> Int? {
        guard from < buffer.count, let base = buffer.baseAddress,
              let hit = memchr(base + from, Int32(byte), buffer.count - from) else { return nil }
        return UnsafeRawPointer(hit) - UnsafeRawPointer(base)
    }

    /// The end of `pattern` (which starts with "<"), if it's in there.
    private static func find(_ pattern: [UInt8], in buffer: UnsafeBufferPointer<UInt8>, from: Int) -> Int? {
        var at = from
        while let open = find(pattern[0], in: buffer, from: at) {
            if matches(pattern, in: buffer, at: open) { return open + pattern.count }
            at = open + 1
        }
        return nil
    }

    private static func matches(_ pattern: [UInt8], in buffer: UnsafeBufferPointer<UInt8>, at: Int) -> Bool {
        guard at + pattern.count <= buffer.count else { return false }
        for index in pattern.indices where buffer[at + index] != pattern[index] { return false }
        return true
    }

    static func attribute(_ name: String, in xml: String) -> String? {
        guard let open = xml.range(of: " \(name)=\"") else { return nil }
        guard let close = xml[open.upperBound...].firstIndex(of: "\"") else { return nil }
        return unescape(String(xml[open.upperBound..<close]))
    }

    static func texts(_ tag: String, in xml: String) -> [String] {
        var all: [String] = [], rest = xml[...]
        while let open = rest.range(of: "<\(tag)"), let start = rest[open.upperBound...].firstIndex(of: ">"),
              let close = rest[start...].range(of: "</\(tag)>") {
            all.append(unescape(String(rest[rest.index(after: start)..<close.lowerBound])).trimmingCharacters(in: .whitespacesAndNewlines))
            rest = rest[close.upperBound...]
        }
        return all
    }

    static func unescape(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = text
        for (entity, plain) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&#39;", "'"), ("&amp;", "&")] {
            out = out.replacingOccurrences(of: entity, with: plain)
        }
        return out
    }

    /// "20261231200000 -0500". Worked out by hand: a date formatter is far too slow for a whole guide.
    static func date(_ raw: String) -> Date? {
        let digits = raw.utf8.prefix(14).compactMap { $0 >= 48 && $0 <= 57 ? Int($0) - 48 : nil }
        guard digits.count >= 12 else { return nil }
        func number(_ range: Range<Int>) -> Int { range.reduce(0) { $0 * 10 + ($1 < digits.count ? digits[$1] : 0) } }
        let year = number(0..<4), month = number(4..<6), day = number(6..<8)
        guard (1...12).contains(month), (1...31).contains(day) else { return nil }
        // Days since 1970 in the Gregorian calendar.
        let y = month <= 2 ? year - 1 : year
        let era = y / 400, yearOfEra = y - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let days = era * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719_468
        var seconds = days * 86_400 + number(8..<10) * 3600 + number(10..<12) * 60 + number(12..<14)
        if let sign = raw.lastIndex(where: { $0 == "+" || $0 == "-" }) {
            let zone = raw[raw.index(after: sign)...].compactMap(\.wholeNumberValue)
            if zone.count == 4 {
                let offset = (zone[0] * 10 + zone[1]) * 3600 + (zone[2] * 10 + zone[3]) * 60
                seconds -= raw[sign] == "+" ? offset : -offset
            }
        }
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }
}
