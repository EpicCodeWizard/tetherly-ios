// The phone half of the data layer. The PC picks the active transport;
// the phone serves every transport that is up: wired on 127.0.0.1:47140 (usbmux), wifi on the
// Wi-Fi interface at 47140 (one session per probe method the PC brings up), and Bluetooth on the
// data characteristics of the link service. Features register a service and get a channel per
// PC open. Registering at any time works: live sessions get a `services` frame at once.
// The phone's own Wi-Fi (with its subnet), cellular, wired and Bluetooth state goes to the PC
// (frame `net`) on every change, from the path monitor and the Bluetooth power state: the PC runs
// the workflow of what changed. The `_probe` service carries the link probe's coordination, so the
// PC can probe with only Wi-Fi up (ProbeChannel.swift).

import Foundation
import Network
import Observation
import CryptoKit
import LinkProbe
import DataLinkCore
#if canImport(UIKit)
import UIKit
#endif

// Only the feature-facing names: DataLinkCore's wire types (Frame, Hello, FrameDecoder,
// SessionEvent) would clash with ClipboardCore's and LinkProbeCore's in a feature that imports both.
public typealias DataChannel = DataLinkCore.DataChannel
public typealias TransportKind = DataLinkCore.TransportKind
public typealias Priority = DataLinkCore.Priority
public typealias BandwidthClass = DataLinkCore.BandwidthClass
public typealias DataLinkError = DataLinkCore.DataLinkError
public typealias LinkSpeed = DataLinkCore.LinkSpeed
public typealias PairBluetoothRequest = DataLinkCore.PairBluetoothRequest
public typealias PairBluetoothState = DataLinkCore.PairBluetoothState
public typealias AssistivePointerGate = DataLinkCore.AssistivePointerGate

@Observable
public final class DataLink: @unchecked Sendable {
    public static let shared = DataLink()

    // Published for the UI, changed on the main thread only.
    /// transports with a control session past hello
    public private(set) var upTransports: Set<TransportKind> = []
    /// the phone's estimate of the PC's pick (same rule; the PC decides)
    public private(set) var activeTransport: TransportKind?
    /// The last link the PC used (the last `activeTransport` that was not nil), kept across
    /// launches: Bluetooth means nothing else reached the PC when the link went down.
    public private(set) var lastTransport: TransportKind? = UserDefaults.standard.string(forKey: DataLink.lastKey).flatMap(TransportKind.init(rawValue:))
    private static let lastKey = "tetherly.link.last"
    /// registered services the PC can open now (high-bandwidth ones drop out on Bluetooth)
    public private(set) var allowedServices: Set<String> = []
    /// last speed test, Mbit/s (slower direction), per transport
    public private(set) var speeds: [TransportKind: Double] = [:]
    public private(set) var sessionCount = 0
    /// The full-screen connect prompt shows: no PC session on any transport (wired, Wi-Fi,
    /// Bluetooth) and none coming up for a while, with the app continuously active for a while
    /// and no Bluetooth pairing under way (`ConnectPromptGate`). False the moment any session is
    /// up or the app leaves the active state (app switcher, a system sheet, the background).
    public private(set) var showConnectPrompt = false
    @ObservationIgnored private var promptGate = ConnectPromptGate()
    @ObservationIgnored private var promptCheck: DispatchWorkItem?
    /// recent log lines
    public private(set) var log: [String] = []

    @ObservationIgnored let hub: LinkHub
    @ObservationIgnored private let listeners: Listeners
    @ObservationIgnored private let netWatch: NetWatch
    #if canImport(CoreBluetooth)
    @ObservationIgnored private let bleBridge: BLEBridge
    #endif
    @ObservationIgnored private var started = false
    @ObservationIgnored private var backgrounded = false

    private init() {
        let hub = LinkHub(phoneID: DataLink.phoneID())
        self.hub = hub
        listeners = Listeners(queue: hub.queue) { conn, kind in hub.accept(NWCarrier(conn, kind: kind)) }
        let netWatch = NetWatch(hub: hub)
        self.netWatch = netWatch
        #if canImport(CoreBluetooth)
        bleBridge = BLEBridge(hub: hub)
        bleBridge.onPower = { on in netWatch.bluetooth(on) }
        bleBridge.onState = { [weak self] state, central in
            netWatch.ble(state, central: central)
            // a PC connected over Bluetooth with no session yet: pairing or the bring-up runs
            DispatchQueue.main.async { self?.blePeer(central) }
        }
        #endif
        hub.tokenCheck = { DataLink.isProfileToken($0) }
        hub.onState = { [weak self] s in DispatchQueue.main.async { self?.apply(s) } }
        hub.log = { [weak self] line in
            DispatchQueue.main.async { self?.appendLog(line) }
            // the cable's sessions also go to the PC's connectivity.log
            if line.hasPrefix(TransportKind.wired.rawValue) { DataLink.toPC(line) }
        }
        listeners.log = { [weak self] line in
            DispatchQueue.main.async { self?.appendLog(line) }
            DataLink.toPC(line)
        }
    }

    /// A line for the PC's connectivity.log (over the Bluetooth link, held while it is down).
    public static func toPC(_ line: String) {
        #if canImport(CoreBluetooth)
        BLEDataPipe.pcLog("datalink: " + line)
        #endif
    }

    /// Logs a lifecycle event to the device log, this link's log and the PC's connectivity.log
    /// (queued while the link is down).
    public static func lifecycle(_ line: String) {
        let l = "app: " + line
        NSLog("Tetherly %@", l)
        DispatchQueue.main.async { shared.appendLog(l) }
        toPC(l)
    }

    /// `f` runs (on the Bluetooth queue) when the PC refuses the link for security: the bond is gone.
    public static func onBondLost(_ f: @escaping () -> Void) {
        #if canImport(CoreBluetooth)
        BLEDataPipe.onBondLost(f)
        #endif
    }

    /// The PC's Bluetooth requests: `f` runs on the main queue with the request and the
    /// function that answers it (any thread, as often as the state changes).
    public func onPairBluetooth(_ f: @escaping @MainActor @Sendable (PairBluetoothRequest, @escaping @Sendable (PairBluetoothState) -> Void) -> Void) {
        hub.queue.async {
            self.hub.onPairBluetooth = { req, reply in
                DispatchQueue.main.async { MainActor.assumeIsolated { f(req, reply) } }
            }
        }
    }

    /// What the Bluetooth link knows of the PC; `done` runs on the main queue.
    public static func bluetoothInfo(_ done: @escaping @MainActor @Sendable (_ refused: Bool, _ hasPC: Bool, _ connected: Bool) -> Void) {
        #if canImport(CoreBluetooth)
        BLEDataPipe.info { i in DispatchQueue.main.async { MainActor.assumeIsolated { done(i.refused, i.hasPC, i.connected) } } }
        #else
        DispatchQueue.main.async { MainActor.assumeIsolated { done(false, false, false) } }
        #endif
    }

    /// The PC asked for the Bluetooth link: the data side is on and connects now, past an
    /// earlier refusal.
    @MainActor
    public func reconnectBluetooth() {
        enableBluetooth()
        #if canImport(CoreBluetooth)
        BLEDataPipe.reconnect()
        #endif
    }

    // MARK: services

    /// `handler` runs for every channel the PC opens to `service`. `highBandwidth` services are
    /// refused with `bandwidth` on Bluetooth. Safe from any thread; registering again replaces.
    public func register(_ service: String, highBandwidth: Bool, handler: @escaping @Sendable (DataChannel) async -> Void) {
        hub.register(service, highBandwidth: highBandwidth, handler: handler)
    }

    public func unregister(_ service: String) { hub.unregister(service) }

    // MARK: lifecycle

    /// Binds both listeners and turns on the Bluetooth data side (unless the probe's transport
    /// setting is "wired only"). Call once at launch.
    @MainActor
    public func start() {
        guard !started else { return }
        started = true
        register(ProbeChannel.service, highBandwidth: false) { ch in await ProbeChannel.serve(ch) }
        listeners.start()
        netWatch.start()
        apply(hub.state)
        #if canImport(CoreBluetooth)
        if LinkProbe.shared.transport == .auto { BLEDataPipe.enable(bleBridge) }
        #endif
        #if canImport(UIKit)
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            DataLink.lifecycle("terminating")
            self?.hub.shutdown(reason: "app closed")
        }
        // iOS kills a background app under memory pressure with no other notice
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { _ in
            DataLink.lifecycle("memory warning")
        }
        #endif
    }

    /// Setup from the PC's code: the Bluetooth data side runs whatever the probe's transport
    /// setting says, so the PC can bond and connect at once.
    @MainActor
    public func enableBluetooth() {
        guard started else { return }
        #if canImport(CoreBluetooth)
        BLEDataPipe.enable(bleBridge)
        BLEDataPipe.refresh()
        #endif
    }

    /// Setup paired with this PC (its CoreBluetooth id): the Bluetooth link connects to it and
    /// keeps the connection up from now on.
    public func rememberPC(_ id: UUID) {
        #if canImport(CoreBluetooth)
        BLEDataPipe.rememberPC(id)
        #endif
    }

    /// Re-pair to Windows: everything this iPhone kept about the PC goes, without the PC. The
    /// Bluetooth link's stored PC id, the probe's saved link and the PC's profiles (and so every
    /// token a Wi-Fi session is checked against), and the last link used. Nothing reaches the
    /// old PC again until setup pairs one. The system's Bluetooth bond stays (Settings removes it).
    @MainActor
    public func forgetPC() {
        LinkProbe.shared.forgetLink()
        LinkProbe.shared.forgetProfiles()
        lastTransport = nil
        UserDefaults.standard.removeObject(forKey: Self.lastKey)
        #if canImport(CoreBluetooth)
        BLEDataPipe.forgetPC()
        #endif
    }

    /// Keeps the listeners (data link, probe) alive for a short trip away (Settings during setup),
    /// up to iOS's limit; at its end the PC hears that they stop before iOS suspends the app.
    @ObservationIgnored private var keepAlive: UIBackgroundTaskIdentifier = .invalid
    /// The listeners stopped while away (no keep-alive, or it ran out): iOS may have suspended
    /// the app, so the probe's engines start fresh on the return.
    @ObservationIgnored private var suspended = false

    @MainActor
    public func appEnteredBackground() {
        backgrounded = true
        guard keepAlive == .invalid else {
            Self.lifecycle("background (background task already held)")
            return
        }
        keepAlive = UIApplication.shared.beginBackgroundTask(withName: "com.tetherly.dev.datalink") { [weak self] in
            MainActor.assumeIsolated { self?.endKeepAlive(expired: true) }
        }
        // no time granted: the listeners stop now
        if keepAlive == .invalid { suspended = true }
        let left = UIApplication.shared.backgroundTimeRemaining
        let up = upTransports.map(\.rawValue).sorted().joined(separator: "+")
        Self.lifecycle("background: \(keepAlive == .invalid ? "no background task granted" : "background task started"), time left \(left > 1e6 ? "unlimited" : String(format: "%.0f s", left)), links \(up.isEmpty ? "none" : up)")
        netWatch.app(foreground: false, listening: keepAlive != .invalid)
    }

    @MainActor
    private func endKeepAlive(expired: Bool) {
        if expired {
            let left = UIApplication.shared.backgroundTimeRemaining
            Self.lifecycle("background task expired (time left \(left > 1e6 ? "unlimited" : String(format: "%.1f s", left))): listeners stop")
            suspended = true
            netWatch.app(foreground: false, listening: false)
        }
        guard keepAlive != .invalid else { return }
        let t = keepAlive
        keepAlive = .invalid
        // the report goes out on the hub queue first, then the task ends
        DispatchQueue.main.asyncAfter(deadline: .now() + (expired ? 0.3 : 0)) { UIApplication.shared.endBackgroundTask(t) }
    }

    /// Every scene phase change (and the first phase at launch), for the connect prompt: it hides
    /// at once on leaving the active state and waits again from the return.
    @MainActor
    public func scenePhase(active: Bool, background: Bool) {
        // the first phase at launch: the PC hears the app is in front and listening
        if active && !backgrounded { netWatch.app(foreground: true, listening: true) }
        promptGate.scene(active: active, background: background, at: Self.now())
        updatePrompt()
    }

    /// iOS reclaims listening sockets of a suspended app without telling the listener, so after a
    /// trip to the background both are bound again (live sessions are separate sockets and stay).
    @MainActor
    public func appBecameActive() {
        guard started else { return }
        if backgrounded || suspended { Self.lifecycle("foreground\(suspended ? " (listeners had stopped in the background)" : "")") }
        endKeepAlive(expired: false)
        // engines whose sockets iOS reclaimed answer nothing: a fresh probe host first
        if suspended {
            suspended = false
            LinkProbe.shared.restartAfterSuspension()
        }
        // a listener that is down for any reason comes back with the app in front; the PC hears
        // it listens again right behind the rebind (same queue), and probes at once
        defer { netWatch.app(foreground: true, listening: true) }
        guard backgrounded else { listeners.ensure(); return }
        backgrounded = false
        listeners.rebind()
        #if canImport(CoreBluetooth)
        BLEDataPipe.refresh()
        #endif
    }

    /// Setup completed: the cable's listener must be up from now on (it normally is since launch;
    /// this binds again one that is down).
    @MainActor
    public func ensureListening() {
        guard started else { return }
        listeners.ensure()
    }

    /// Sends `bye` on every session and stops listening.
    @MainActor
    public func stop(reason: String = "stopped") {
        guard started else { return }
        started = false
        hub.shutdown(reason: reason)
        listeners.stop()
        netWatch.stop()
        #if canImport(CoreBluetooth)
        BLEDataPipe.disable()
        #endif
    }

    // MARK: state

    private func apply(_ s: HubState) {
        if upTransports != s.up { upTransports = s.up }
        if activeTransport != s.active { activeTransport = s.active }
        if let a = s.active, lastTransport != a {
            lastTransport = a
            UserDefaults.standard.set(a.rawValue, forKey: Self.lastKey)
        }
        if allowedServices != s.allowed { allowedServices = s.allowed }
        if speeds != s.speeds { speeds = s.speeds }
        if sessionCount != s.sessions { sessionCount = s.sessions }
        promptGate.link(unlinked: s.unlinked, at: Self.now())
        if !s.unlinked { promptGate.pairing(false, at: Self.now()) }
        updatePrompt()
    }

    private func blePeer(_ central: Bool) {
        promptGate.pairing(central && hub.state.unlinked, at: Self.now())
        updatePrompt()
    }

    /// Applies the gate now and checks again when it can next change by itself.
    private func updatePrompt() {
        let now = Self.now()
        let show = promptGate.shows(at: now)
        if showConnectPrompt != show { showConnectPrompt = show }
        promptCheck?.cancel()
        promptCheck = nil
        if let t = promptGate.nextCheck(at: now) {
            let w = DispatchWorkItem { [weak self] in self?.updatePrompt() }
            promptCheck = w
            DispatchQueue.main.asyncAfter(deadline: .now() + (t - now) + 0.05, execute: w)
        }
    }

    /// monotonic seconds
    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func appendLog(_ line: String) {
        log.append(line)
        if log.count > 300 { log.removeFirst(100) }
    }

    // MARK: identity and tokens

    private static func phoneID() -> String {
        let key = "datalink.phoneID"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: key)
        return id
    }

    /// The preamble's 32 bytes are SHA-256 of a stored profile's PC token string (the probe's
    /// tokens are hex strings of varying length).
    static func tokenDigest(_ token: String) -> [UInt8] { Array(SHA256.hash(data: Data(token.utf8))) }

    private static func isProfileToken(_ got: [UInt8]) -> Bool {
        var tokens = Set<String>()
        for p in ProfileStore.appDefault().profiles {
            if let t = p.link?.peerToken, !t.isEmpty { tokens.insert(t) }
            if let t = p.pcLink?["pc_token"]?.string, !t.isEmpty { tokens.insert(t) }
        }
        if let t = LinkStore.appDefault().load()?.peerToken, !t.isEmpty { tokens.insert(t) }
        tokens.formUnion(LiveProbeTokens.all)
        return tokens.contains { equal(tokenDigest($0), got) }
    }

    /// constant time, so the wait does not tell how many bytes matched
    private static func equal(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var d: UInt8 = 0
        for i in 0..<a.count { d |= a[i] ^ b[i] }
        return d == 0
    }
}

/// The phone's own interfaces for frame `net`: the path monitor's interface types (Wi-Fi,
/// cellular, wired Ethernet) and the Bluetooth power state. Event driven; everything runs on the
/// hub queue. Nothing is reported before the first path update.
final class NetWatch: @unchecked Sendable {
    private let hub: LinkHub
    private var monitor: NWPathMonitor?
    private var fromPath: PhoneNet?
    private var bluetoothOn = false
    private var bleState: String?
    private var bleCentral: Bool?
    private var bleSeq: UInt64 = 0
    private var foreground: Bool?
    private var listening: Bool?
    /// bumped per path update: a slow identity lookup of an older path is dropped
    private var pathGen = 0

    init(hub: LinkHub) { self.hub = hub }

    /// The app's state for the PC: in front or not, and whether its listeners are live.
    func app(foreground: Bool, listening: Bool) {
        hub.queue.async {
            self.foreground = foreground
            self.listening = listening
            self.push()
        }
    }

    func start() {
        hub.queue.async {
            guard self.monitor == nil else { return }
            let m = NWPathMonitor()
            m.pathUpdateHandler = { [weak self] p in
                // every interface there, whatever the default route: a Wi-Fi without internet
                // still carries the same-network methods
                let has: (NWInterface.InterfaceType) -> Bool = { t in p.availableInterfaces.contains { $0.type == t } }
                // the subnet tells one Wi-Fi from another (a move between two changes no flag)
                let wifi = has(.wifi)
                var n = PhoneNet(wifi: wifi, cellular: has(.cellular), wired: has(.wiredEthernet), wifiNet: wifi ? currentWifiSubnet() : nil)
                guard let self else { return }
                self.pathGen += 1
                let gen = self.pathGen
                guard wifi else {
                    self.fromPath = n
                    self.push()
                    return
                }
                // two Wi-Fi networks often number their LANs alike: the network's public address
                // tells them apart (a STUN answer over Wi-Fi, usually tens of ms, 1.5 s at most)
                wifiPublicIPv4 { ip in
                    self.hub.queue.async {
                        guard gen == self.pathGen else { return }
                        n.wifiId = ip
                        self.fromPath = n
                        self.push()
                    }
                }
            }
            m.start(queue: self.hub.queue)
            self.monitor = m
        }
    }

    func stop() {
        hub.queue.async {
            self.monitor?.cancel()
            self.monitor = nil
        }
    }

    func bluetooth(_ on: Bool) {
        hub.queue.async {
            self.bluetoothOn = on
            self.push()
        }
    }

    /// Every Bluetooth change, even one that leaves on/off as it was: the counter makes it news.
    func ble(_ state: String, central: Bool) {
        hub.queue.async {
            self.bleState = state
            self.bleCentral = central
            self.bleSeq &+= 1
            self.push()
        }
    }

    private func push() {
        guard var n = fromPath else { return }
        n.bluetooth = bluetoothOn
        n.ble = bleState
        n.bleCentral = bleCentral
        n.bleSeq = bleState == nil ? nil : bleSeq
        n.foreground = foreground
        n.listening = listening
        hub.setNet(n)
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

/// The two TCP listeners on port 47140, each bound again on any error for as long as the app runs
/// (0.5, 1, 2 s, then every 5 s). Every state change goes to the PC's connectivity.log. Everything
/// runs on the hub queue.
final class Listeners {
    private let q: DispatchQueue
    private let accept: (NWConnection, TransportKind) -> Void
    var log: ((String) -> Void)?

    private var current: [TransportKind: NWListener] = [:]
    private var ready: Set<TransportKind> = []
    /// a newer bind supersedes a pending one
    private var generation: [TransportKind: Int] = [:]
    /// failures in a row since the last ready, for the backoff
    private var failures: [TransportKind: Int] = [:]
    /// a scheduled rebind per kind (one at a time)
    private var retryPending: Set<TransportKind> = []
    private var running = false
    private var path: NWPathMonitor?

    init(queue: DispatchQueue, accept: @escaping (NWConnection, TransportKind) -> Void) {
        q = queue
        self.accept = accept
    }

    func start() {
        q.async { [weak self] in
            guard let self = self, !self.running else { return }
            self.running = true
            self.bind(.wired)
            self.bind(.wifi)
            // Wi-Fi coming back (or changing network) is the event that brings a lost wifi listener back
            let m = NWPathMonitor(requiredInterfaceType: .wifi)
            m.pathUpdateHandler = { [weak self] p in
                guard let self = self, self.running, p.status == .satisfied, !self.ready.contains(.wifi) else { return }
                self.replace(.wifi)
            }
            m.start(queue: self.q)
            self.path = m
        }
    }

    func rebind() {
        q.async {
            guard self.running else { return }
            self.failures = [:]
            self.log?("listeners: binding again after the background")
            self.replace(.wired)
            self.replace(.wifi)
        }
    }

    /// Binds again whatever is not ready (the cable's listener always; Wi-Fi's when it is not
    /// waiting for a network, which its path monitor handles).
    func ensure() {
        q.async {
            guard self.running else { return }
            if !self.ready.contains(.wired) {
                self.log?("wired listener not ready: binding again")
                self.replace(.wired)
            }
        }
    }

    /// The background retry after a failure: 0.5, 1, 2 s, then every 5 s while the app runs.
    private func retryLater(_ kind: TransportKind) {
        guard running, !retryPending.contains(kind) else { return }
        let n = failures[kind, default: 0]
        failures[kind] = n + 1
        let steps: [Double] = [0.5, 1, 2]
        let delay = steps[safe: n] ?? 5
        retryPending.insert(kind)
        log?("\(kind.rawValue) listener: binding again in \(delay) s")
        q.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.retryPending.remove(kind)
            guard self.running, !self.ready.contains(kind) else { return }
            self.replace(kind)
        }
    }

    func stop() {
        q.async {
            self.running = false
            self.path?.cancel(); self.path = nil
            for (k, l) in self.current { l.cancel(); self.generation[k, default: 0] += 1 }
            self.current = [:]
            self.ready = []
        }
    }

    /// Cancels the old listener and binds once it has let go of the port.
    private func replace(_ kind: TransportKind) {
        let g = generation[kind, default: 0] + 1
        generation[kind] = g
        ready.remove(kind)
        guard let old = current.removeValue(forKey: kind) else { bind(kind); return }
        var done = false
        let go = { [weak self] in
            guard let self = self, !done else { return }
            done = true
            if self.running && self.generation[kind] == g { self.bind(kind) }
        }
        old.stateUpdateHandler = { st in
            switch st {
            case .cancelled, .failed: go()
            default: break
            }
        }
        old.cancel()
        // a cancel that never reports must not leave the port unbound
        q.asyncAfter(deadline: .now() + 0.5, execute: go)
    }

    private func bind(_ kind: TransportKind) {
        guard let port = NWEndpoint.Port(rawValue: DataLinkWire.port) else { return }
        let params = NWParameters.tcp
        // the loopback and the Wi-Fi listener share the port number
        params.allowLocalEndpointReuse = true
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options { tcp.noDelay = true }
        let listener: NWListener
        do {
            switch kind {
            case .wired:
                params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
                listener = try NWListener(using: params)
            case .wifi:
                params.requiredInterfaceType = .wifi
                listener = try NWListener(using: params, on: port)
            case .bluetooth:
                return
            }
        } catch {
            log?("\(kind.rawValue) listener on \(DataLinkWire.port) not created: \(error)")
            if kind == .wired { retryLater(kind) }
            return
        }
        listener.newConnectionHandler = { [weak self] c in
            guard let self = self else { c.cancel(); return }
            self.accept(c, Listeners.isLoopback(c.endpoint) ? .wired : kind)
        }
        listener.stateUpdateHandler = { [weak self, weak listener] st in
            guard let self = self, let l = listener, self.current[kind] === l else { return }
            switch st {
            case .ready:
                self.ready.insert(kind)
                self.failures[kind] = 0
                self.log?("\(kind.rawValue) listener ready on \(kind == .wired ? "127.0.0.1:" : "port ")\(l.port?.rawValue ?? DataLinkWire.port)")
            case .failed(let e):
                self.log?("\(kind.rawValue) listener failed: \(e)")
                self.ready.remove(kind)
                self.current[kind] = nil
                l.cancel()
                self.retryLater(kind)
            case .waiting(let e):
                self.log?("\(kind.rawValue) listener waiting: \(e)")
                self.ready.remove(kind)
                // Wi-Fi's path monitor binds it again when a network is back; loopback never
                // waits for a network, so the cable's listener is bound again on the retry
                if kind == .wired {
                    self.current[kind] = nil
                    l.cancel()
                    self.retryLater(kind)
                }
            default:
                break
            }
        }
        current[kind] = listener
        listener.start(queue: q)
    }

    /// usbmux arrives on loopback; never treat it as Wi-Fi (it carries no token)
    private static func isLoopback(_ e: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = e else { return false }
        switch host {
        case .ipv4(let a): return a.isLoopback
        case .ipv6(let a): return a.isLoopback
        default: return false
        }
    }
}
