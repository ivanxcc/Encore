import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// What this device is called on the owner's Admin page: its kind, never its owner-given name.
enum DeviceName {
    @MainActor static var kind: String {
        #if os(tvOS)
        "Apple TV"
        #elseif os(macOS)
        "Mac"
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #endif
    }

    /// "Apple TV; 0.2.0 (35)"
    @MainActor static var client: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        return "\(kind); \(version) (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }
}
