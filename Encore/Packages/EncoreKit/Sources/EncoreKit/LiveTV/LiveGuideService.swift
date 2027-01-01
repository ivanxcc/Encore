import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Compression)
import Compression
#endif

/// Downloads the program guide (a public XMLTV file for US channels) and keeps the last one on disk.
/// The request says nothing about the household: everyone gets the same file, matched up on the device.
public enum LiveGuideService {
    static let source = URL(string: "https://epgshare01.online/epgshare01/epg_ripper_US2.xml.gz")!
    /// How much is kept: what's on, and the next day.
    static let hours: TimeInterval = 26 * 3600

    /// In Caches, and not through `JSONFile`: it's large, and can always be fetched again.
    private static var file: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent("live-guide.json")
    }

    public static func cached() -> LiveGuide? {
        guard let file, let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(LiveGuide.self, from: data)
    }

    /// nil when it couldn't be fetched or read.
    public static func fetch(for channels: [LiveChannel]) async -> LiveGuide? {
        #if canImport(Compression)
        var request = URLRequest(url: source, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 40)
        request.setValue("Encore", forHTTPHeaderField: "User-Agent")
        guard let (download, response) = try? await URLSession.shared.download(for: request) else { return nil }
        defer { try? FileManager.default.removeItem(at: download) }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let packed = try? Data(contentsOf: download, options: .mappedIfSafe) else { return nil }
        let now = Date()
        let reader = XMLTVReader(channels: channels, from: now.addingTimeInterval(-3600), to: now.addingTimeInterval(hours))
        guard unpack(packed, into: reader) else { return nil }
        let programs = reader.finish()
        guard !programs.isEmpty else { return nil }
        let guide = LiveGuide(fetchedAt: now, programs: programs, channels: channels.count)
        if let file, let data = try? JSONEncoder().encode(guide) { try? data.write(to: file, options: .atomic) }
        return guide
        #else
        return nil
        #endif
    }

    #if canImport(Compression)
    /// Unpacks a piece at a time: the whole guide is far bigger than an Apple TV app should hold at once.
    private static func unpack(_ packed: Data, into reader: XMLTVReader) -> Bool {
        guard let start = gzipBody(packed.prefix(4096)), packed.count > start + 8 else { return false }
        let end = packed.count - 8   // a checksum and a length follow
        var at = start
        do {
            let filter = try InputFilter<Data>(.decompress, using: .zlib) { length in
                guard at < end else { return nil }
                let piece = packed.subdata(in: at..<min(at + length, end))
                at += piece.count
                return piece
            }
            while let piece = try filter.readData(ofLength: 1 << 18), !piece.isEmpty {
                if Task.isCancelled { return false }
                reader.read(piece)
            }
            return true
        } catch {
            return false
        }
    }
    #endif

    /// Where the compressed data starts in a gzip file.
    static func gzipBody(_ data: Data) -> Int? {
        let bytes = Array(data)
        guard bytes.count > 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8 else { return nil }
        let flags = bytes[3]
        var at = 10
        if flags & 4 != 0 { at += 2 + Int(bytes[10]) + Int(bytes[11]) << 8 }
        for flag in [UInt8(8), 16] where flags & flag != 0 {   // a file name, a comment
            while at < bytes.count, bytes[at] != 0 { at += 1 }
            at += 1
        }
        if flags & 2 != 0 { at += 2 }
        return at < bytes.count ? at : nil
    }
}
