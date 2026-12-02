import Foundation
import Network
import Observation

/// What the phone's network is doing, from iOS's NWPathMonitor.
///
/// A phone changes networks all the time: Wi-Fi to mobile data leaving the
/// house, Wi-Fi Assist flipping between them, no signal in a lift. Every
/// connection made on the old network quietly stops working, and nothing
/// says so until a timeout notices. This tells the Go core the moment the
/// way out changes (core/netwatch.go): it drops its stale connections,
/// checks the server connection, and has a call rebuild itself if its sound
/// was going out over the network that's gone. ChatStore reconnects at once
/// instead of waiting out its back-off, and anything that failed to load
/// while there was no network tries again (`generation`).
@MainActor
@Observable
final class NetworkMonitor {
    enum Interface: String {
        case wifi, cellular, wired, other, none
    }

    /// There's a way out at all.
    private(set) var online = true
    /// The interface it's going through.
    private(set) var interface: Interface = .other
    /// Mobile data or a metered hotspot (iOS's "expensive").
    private(set) var expensive = false
    /// Low Data Mode is on.
    private(set) var constrained = false
    /// Bumped whenever the network comes back or switches: things that
    /// failed to load try again when it changes.
    private(set) var generation = 0

    /// The way out changed: what it is now, and whether it just came back
    /// after there being none. Not called for path updates that change
    /// nothing that matters (main thread).
    @ObservationIgnored var onChange: ((Interface, _ cameBack: Bool) -> Void)?
    /// The first reading, at launch (what loads by itself depends on it).
    @ObservationIgnored var onReady: (() -> Void)?

    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var signature = ""
    @ObservationIgnored private var started = false
    @ObservationIgnored private var settle: Task<Void, Never>?

    func start() {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self] path in
            let snap = Snapshot(path)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.update(snap) }
            }
        }
        monitor.start(queue: DispatchQueue(label: "chriscord.network", qos: .utility))
    }

    /// Returns once there's a network again (straight away if there is).
    func waitUntilOnline() async {
        while !online && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    /// What matters about one path update, read on the monitor's queue.
    private struct Snapshot {
        var online: Bool
        var interface: Interface
        var expensive: Bool
        var constrained: Bool
        /// Changes when the interface in use, or the set available, or
        /// whether it's metered or in Low Data Mode, does.
        var signature: String

        init(_ path: NWPath) {
            online = path.status == .satisfied
            if !online {
                interface = .none
            } else if path.usesInterfaceType(.wifi) {
                interface = .wifi
            } else if path.usesInterfaceType(.cellular) {
                interface = .cellular
            } else if path.usesInterfaceType(.wiredEthernet) {
                interface = .wired
            } else {
                interface = .other
            }
            expensive = path.isExpensive
            constrained = path.isConstrained
            let names = path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
            // (Mobile data and Low Data Mode count too: they change what
            // loads by itself — DataSettings.)
            signature = "\(online)|\(interface.rawValue)|\(names)|\(expensive)|\(constrained)"
        }
    }

    private func update(_ s: Snapshot) {
        expensive = s.expensive
        constrained = s.constrained
        let first = signature.isEmpty
        guard s.signature != signature else { return }
        signature = s.signature
        if first {
            // How things are at launch: nothing changed yet.
            online = s.online
            interface = s.interface
            onReady?()
            return
        }
        // A switch often comes as a burst of updates (Wi-Fi gone, nothing,
        // mobile data up): act on where it settles.
        settle?.cancel()
        settle = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, let self else { return }
            let cameBack = !self.online && s.online
            self.online = s.online
            self.interface = s.interface
            if s.online { self.generation += 1 }
            print("network: \(s.interface.rawValue)\(s.expensive ? " (expensive)" : "")\(s.constrained ? " (low data)" : "")")
            self.onChange?(s.interface, cameBack)
        }
    }
}
