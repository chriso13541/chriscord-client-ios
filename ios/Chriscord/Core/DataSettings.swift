import Foundation
import Observation

/// Settings → Storage & Data: what's kept on the iPhone, and what's loaded
/// without asking on mobile data. Kept in UserDefaults (this iPhone only).
///
/// The rules (`Policy`), from the network NetworkMonitor reports:
///
/// - **Wi-Fi** (or anything iOS doesn't call expensive): everything loads,
///   two pages of older messages are fetched ahead as you scroll up, and kept
///   pages are checked with the server again after 10 minutes.
/// - **Mobile data**: pictures load (unless turned off); video frames and
///   text/PDF previews wait for a tap (unless turned on); one page is fetched
///   ahead (a page of messages is a few tens of KB); kept pages are trusted
///   for a day before they're checked again.
/// - **Low Data Mode** (iOS's, on Wi-Fi or mobile data): only what you open
///   loads; nothing's fetched ahead or checked again.
///
/// Anything already on the iPhone shows whatever the network.
@MainActor
@Observable
final class DataSettings {
    private let defaults = UserDefaults.standard

    /// Keep channels' message history on the iPhone.
    var keepHistory: Bool { didSet { save(keepHistory, "keepHistory") } }
    /// How much the kept history may take (MB).
    var historyLimitMB: Int { didSet { save(historyLimitMB, "historyLimitMB") } }
    /// How much kept attachments may take (MB).
    var mediaLimitMB: Int { didSet { save(mediaLimitMB, "mediaLimitMB") } }
    /// On mobile data: load pictures by themselves.
    var cellularPictures: Bool { didSet { save(cellularPictures, "cellularPictures") } }
    /// On mobile data: load video frames and text/PDF previews by themselves.
    var cellularPreviews: Bool { didSet { save(cellularPreviews, "cellularPreviews") } }
    /// On mobile data: fetch older messages ahead while scrolling up.
    var cellularPreload: Bool { didSet { save(cellularPreload, "cellularPreload") } }

    /// How much space each takes now (bytes), from `refreshUsage`.
    var historyBytes: Int64 = 0
    var mediaBytes: Int64 = 0

    static let historyChoices = [50, 100, 250, 500]
    static let mediaChoices = [256, 512, 1024, 2048, 5120]

    /// Something changed that the Go core's told about (ChatStore.applyDataPolicy).
    @ObservationIgnored var onChange: (() -> Void)?

    init() {
        let d = UserDefaults.standard
        keepHistory = d.object(forKey: "keepHistory") as? Bool ?? true
        historyLimitMB = d.object(forKey: "historyLimitMB") as? Int ?? 100
        mediaLimitMB = d.object(forKey: "mediaLimitMB") as? Int ?? 1024
        cellularPictures = d.object(forKey: "cellularPictures") as? Bool ?? true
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
            return Policy(pictures: cellularPictures, previews: cellularPreviews,
                          prefetchPages: cellularPreload ? 1 : 0, revalidateSecs: 24 * 3600)
        }
        return Policy(pictures: true, previews: true, prefetchPages: 2, revalidateSecs: 10 * 60)
    }
}
