import Foundation
import Observation

/// Settings → Storage & Data: message history kept on the iPhone, and what's
/// loaded without asking on mobile data. (Pictures, videos and files aren't
/// kept: they can be any size.) Kept in UserDefaults (this iPhone only).
///
/// The rules (`Policy`), from the network NetworkMonitor reports:
///
/// - **Wi-Fi** (or anything iOS doesn't call expensive): everything loads,
///   two pages of older messages are fetched ahead as you scroll up, and kept
///   pages are checked with the server again after 10 minutes.
/// - **Mobile data**: pictures up to 10 MB load by themselves; bigger ones
///   wait for a tap (a picture in the chat is the whole file: the server
///   can't make smaller previews of encrypted files); video frames and
///   text/PDF previews wait for a tap
///   (unless turned on); one page is fetched ahead (a page of messages is a
///   few tens of KB); kept pages are trusted for a day before they're
///   checked again.
/// - **Low Data Mode** (iOS's, on Wi-Fi or mobile data): only what you open
///   loads; nothing's fetched ahead or checked again.
///
/// Anything already open this run of the app shows whatever the network.
@MainActor
@Observable
final class DataSettings {
    private let defaults = UserDefaults.standard

    /// Keep channels' message history on the iPhone.
    var keepHistory: Bool { didSet { save(keepHistory, "keepHistory") } }
    /// How much the kept history may take (MB).
    var historyLimitMB: Int { didSet { save(historyLimitMB, "historyLimitMB") } }
    /// On mobile data: load video frames and text/PDF previews by themselves.
    var cellularPreviews: Bool { didSet { save(cellularPreviews, "cellularPreviews") } }
    /// On mobile data: fetch older messages ahead while scrolling up.
    var cellularPreload: Bool { didSet { save(cellularPreload, "cellularPreload") } }

    /// How much space kept history takes now (bytes), from refreshCacheUsage.
    var historyBytes: Int64 = 0

    static let historyChoices = [50, 100, 250, 500]
    /// On mobile data, pictures up to this size load by themselves.
    static let cellularPictureLimit: Int64 = 10 << 20

    /// Whether a picture of this size loads by itself under this policy.
    static func autoLoads(_ p: Policy, size: Int64?) -> Bool {
        guard p.pictures else { return false }
        guard let limit = p.pictureLimit else { return true }
        guard let size, size > 0 else { return false } // unknown: ask
        return size <= limit
    }

    /// Something changed that the Go core's told about (ChatStore.applyDataPolicy).
    @ObservationIgnored var onChange: (() -> Void)?

    init() {
        let d = UserDefaults.standard
        keepHistory = d.object(forKey: "keepHistory") as? Bool ?? true
        historyLimitMB = d.object(forKey: "historyLimitMB") as? Int ?? 100
        cellularPreviews = d.object(forKey: "cellularPreviews") as? Bool ?? false
        cellularPreload = d.object(forKey: "cellularPreload") as? Bool ?? true
    }

    private func save(_ value: Any, _ key: String) {
        defaults.set(value, forKey: key)
        onChange?()
    }

    /// What to do on the network the phone's on now.
    struct Policy: Equatable {
        var pictures: Bool
        /// Pictures bigger than this wait for a tap (nil: any size).
        var pictureLimit: Int64? = nil
        var previews: Bool
        var prefetchPages: Int
        /// Check kept pages with the server again after this (s; 0 never).
        var revalidateSecs: Int
    }

    func policy(_ net: NetworkMonitor) -> Policy {
        if net.constrained {
            return Policy(pictures: false, previews: false, prefetchPages: 0, revalidateSecs: 0)
        }
        if net.expensive {
            return Policy(pictures: true, pictureLimit: Self.cellularPictureLimit, previews: cellularPreviews,
                          prefetchPages: cellularPreload ? 1 : 0, revalidateSecs: 24 * 3600)
        }
        return Policy(pictures: true, previews: true, prefetchPages: 2, revalidateSecs: 10 * 60)
    }
}
