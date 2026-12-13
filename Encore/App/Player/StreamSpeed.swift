import Foundation
import EncoreKit

/// The speed sources have actually been arriving at, remembered between plays, so the next title starts
/// on a source the connection can carry (see `Bandwidth`). One number per device: the debrid host
/// serving the files is what sets it, and that rarely changes.
enum StreamSpeed {
    private static let key = "encore.streamSpeed"
    private static let staleAfter: TimeInterval = 14 * 86_400

    /// The remembered speed (bits/s), if there is a recent one.
    static var current: Double? {
        guard let saved = UserDefaults.standard.dictionary(forKey: key),
              let bits = saved["bits"] as? Double, let at = saved["at"] as? Double,
              Date().timeIntervalSince1970 - at < staleAfter, bits > 0 else { return nil }
        return bits
    }

    /// Folds a play's measurement in. A slow evening lowers it gradually, a fast one raises it gradually,
    /// so one odd play doesn't swing what's chosen next.
    static func record(_ bits: Double) {
        guard bits > 1_000_000 else { return }
        let blended = current.map { $0 * 0.5 + bits * 0.5 } ?? bits
        UserDefaults.standard.set(["bits": blended, "at": Date().timeIntervalSince1970], forKey: key)
    }

    /// What to rank sources against for a title of this length (nil while nothing's been measured).
    static func bandwidth(runtime: TimeInterval?) -> Bandwidth? {
        current.map { Bandwidth(bitsPerSecond: $0, runtime: runtime) }
    }
}
