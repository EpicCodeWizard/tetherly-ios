// The phone half of the connectivity prompts (app/docs/setup-architecture.md, "Connectivity
// watcher and prompts"). iOS shows only the hard prompt; the soft ones are the desktop's.
// Event driven: app becoming active, NWPathMonitor path updates, the Bluetooth state, and PC
// coordination sessions opening or closing, the battery state. No timer re-tests anything.
// Cable and Bluetooth changes apply at once; only a path change (or the app opening) re-pings
// the saved links, all at the same time, and the first answer wins.

import Foundation
import Network
import Observation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(CoreBluetooth)
import CoreBluetooth
#endif

@MainActor
@Observable
public final class ConnectivityMonitor {
    public static let shared = ConnectivityMonitor()

    /// Show the unskippable "Pair over Bluetooth or plug in the cable".
    public private(set) var hard = false
    public private(set) var facts = PhoneConnectivityFacts()

    @ObservationIgnored private var started = false
    @ObservationIgnored private var path: NWPathMonitor?
    @ObservationIgnored private var pathSatisfied = true
    /// The interfaces of the current path; a change of them ends `pcConfirmed`.
    @ObservationIgnored private var pathSignature = ""
    /// The PC reached this phone over a saved link (the responder answered its PING) on the
    /// current path. Links the PC dials cannot be tested from the phone, so this is their proof.
    @ObservationIgnored private var pcConfirmed = false
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private let profileStore = ProfileStore.appDefault()
    #if canImport(CoreBluetooth)
    @ObservationIgnored private var bt: BluetoothState?
    #endif

    public init() {}

    /// Subscribes to the events. Call once at launch; the first evaluation follows.
    public func start() {
        guard !started else { return }
        started = true
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] p in
            // a usable network for the wireless link: Wi-Fi or cellular (not the USB cable)
            let ok = p.status == .satisfied && (p.usesInterfaceType(.wifi) || p.usesInterfaceType(.cellular))
            let sig = p.availableInterfaces.map(\.name).sorted().joined(separator: ",")
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.pathChanged(ok, signature: sig) } }
        }
        m.start(queue: DispatchQueue(label: "connectivity.path"))
        path = m
        #if canImport(UIKit)
        UIDevice.current.isBatteryMonitoringEnabled = true
        facts.charging = Self.isCharging()
        NotificationCenter.default.addObserver(forName: UIDevice.batteryStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.facts.charging = Self.isCharging()
                self?.refresh()
            }
        }
        #endif
        LinkProbe.shared.ensureListening()
        #if canImport(CoreBluetooth)
        bt = BluetoothState { [weak self] on in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.bluetoothChanged(on) } }
        }
        #endif
        schedule()
    }

    /// The app came to the foreground ("every time the app is opened").
    public func appBecameActive() {
        // the PC can only reach the phone while something listens: keep the light listener up
        LinkProbe.shared.ensureListening(fresh: true)
        schedule()
    }

    #if canImport(UIKit)
    private static func isCharging() -> Bool {
        let s = UIDevice.current.batteryState
        return s == .charging || s == .full
    }
    #endif

    /// A PC coordination session opened or closed (from `ProbeHost.onPeer`).
    nonisolated public func peer(_ kind: CoordKind, open: Bool) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let now = Date()
                switch kind {
                case .cable:
                    self.facts.cableOpen = open
                    self.facts.cableLastSeen = now
                    // a new PC connection learns the phone's network state right away
                    if open { LinkProbe.shared.notifyPC(networkUp: self.pathSatisfied) }
                case .bluetooth:
                    self.facts.bluetoothSubscribed = open
                    self.facts.bluetoothLastSeen = now
                case .datalink:
                    // the data link's own probe channel: no fact of the cable or Bluetooth prompt
                    return
                }
                self.refresh()
            }
        }
    }

    private func pathChanged(_ satisfied: Bool, signature: String) {
        if !satisfied || signature != pathSignature { pcConfirmed = false }
        pathSignature = signature
        pathSatisfied = satisfied
        // the PC learns of it over the held cable connection at once (it has no event of its own)
        LinkProbe.shared.notifyPC(networkUp: satisfied)
        schedule()
    }

    private func bluetoothChanged(_ on: Bool?) {
        facts.bluetoothPoweredOn = on
        refresh()
    }

    /// Applies the facts as they are now (no waiting, no network).
    private func refresh() {
        hard = PhoneConnectivity.hard(facts, now: Date())
    }

    /// The network changed (or the app opened): re-ping the saved links. A newer change cancels it.
    private func schedule() {
        refresh()
        pending?.cancel()
        guard pathSatisfied else {
            facts.wifiLink = false
            refresh()
            return
        }
        pending = Task { @MainActor in
            let ok = await self.anyProfileLinkAnswers()
            guard !Task.isCancelled else { return }
            self.facts.wifiLink = ok || self.pcConfirmed
            self.refresh()
        }
    }

    /// The PC just reached this phone over a saved link: the wireless link works (an event).
    nonisolated public func pcReachedPhone() {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard self.pathSatisfied else { return }
                self.pcConfirmed = true
                self.facts.wifiLink = true
                self.refresh()
            }
        }
    }


    /// One pass over the stored profile links (current network first); no side effects.
    private func anyProfileLinkAnswers() async -> Bool {
        let info: PathInfo = await withCheckedContinuation { c in DispatchQueue.global().async { c.resume(returning: currentPathInfo()) } }
        let links = ProfileOrder.candidates(profileStore.profiles, subnet: info.wifiSubnet, onCellular: info.onCellular).compactMap(\.link)
        return await withTaskGroup(of: Bool.self) { g in
            for link in links {
                g.addTask {
                    if case .ok = await revalidateLink(link) { return true }
                    return false
                }
            }
            for await ok in g where ok {
                g.cancelAll()
                return true
            }
            return false
        }
    }
}

#if canImport(CoreBluetooth)
/// Only the radio state; scans nothing, advertises nothing.
private final class BluetoothState: NSObject, CBCentralManagerDelegate {
    private var manager: CBCentralManager?
    private let changed: (Bool?) -> Void

    init(changed: @escaping (Bool?) -> Void) {
        self.changed = changed
        super.init()
        manager = CBCentralManager(delegate: self, queue: DispatchQueue(label: "connectivity.bt"), options: [CBCentralManagerOptionShowPowerAlertKey: false])
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn: changed(true)
        case .poweredOff, .unauthorized, .unsupported: changed(false)
        default: changed(nil)
        }
    }
}
#endif
