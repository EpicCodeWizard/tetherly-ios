// The phone half of the data layer (app/docs/datalink.md). The PC picks the active transport;
// the phone serves every transport that is up: wired on 127.0.0.1:47140 (usbmux), wifi on the
// Wi-Fi interface at 47140 (one session per probe method the PC brings up), and Bluetooth on the
// data characteristics of the link service. Features register a service and get a channel per
// PC open. Registering at any time works: live sessions get a `services` frame at once.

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
// SessionEvent) would clash with ClipBridgeKit's and LinkProbeCore's in a feature that imports both.
public typealias DataChannel = DataLinkCore.DataChannel
public typealias TransportKind = DataLinkCore.TransportKind
public typealias Priority = DataLinkCore.Priority
public typealias BandwidthClass = DataLinkCore.BandwidthClass
public typealias DataLinkError = DataLinkCore.DataLinkError
public typealias LinkSpeed = DataLinkCore.LinkSpeed

@Observable
public final class DataLink: @unchecked Sendable {
    public static let shared = DataLink()

    // Published for the UI, changed on the main thread only.
    /// transports with a control session past hello
    public private(set) var upTransports: Set<TransportKind> = []
    /// the phone's estimate of the PC's pick (same rule; the PC decides)
    public private(set) var activeTransport: TransportKind?
    /// registered services the PC can open now (high-bandwidth ones drop out on Bluetooth)
    public private(set) var allowedServices: Set<String> = []
    /// last speed test, Mbit/s (slower direction), per transport
    public private(set) var speeds: [TransportKind: Double] = [:]
    public private(set) var sessionCount = 0
    /// recent log lines
    public private(set) var log: [String] = []

    @ObservationIgnored let hub: LinkHub
    @ObservationIgnored private let listeners: Listeners
    #if canImport(CoreBluetooth)
    @ObservationIgnored private let bleBridge: BLEBridge
    #endif
    @ObservationIgnored private var started = false
    @ObservationIgnored private var backgrounded = false

    private init() {
        let hub = LinkHub(phoneID: DataLink.phoneID())
        self.hub = hub
        listeners = Listeners(queue: hub.queue) { conn, kind in hub.accept(NWCarrier(conn, kind: kind)) }
        #if canImport(CoreBluetooth)
        bleBridge = BLEBridge(hub: hub)
        #endif
        hub.tokenCheck = { DataLink.isProfileToken($0) }
        hub.onState = { [weak self] s in DispatchQueue.main.async { self?.apply(s) } }
        hub.log = { [weak self] line in DispatchQueue.main.async { self?.appendLog(line) } }
        listeners.log = hub.log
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
        listeners.start()
        #if canImport(CoreBluetooth)
        if LinkProbe.shared.transport == .auto { BLEDataPipe.enable(bleBridge) }
        #endif
        #if canImport(UIKit)
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            self?.hub.shutdown(reason: "app closed")
        }
        #endif
    }

    @MainActor
    public func appEnteredBackground() { backgrounded = true }

    /// iOS reclaims listening sockets of a suspended app without telling the listener, so after a
    /// trip to the background both are bound again (live sessions are separate sockets and stay).
    @MainActor
    public func appBecameActive() {
        guard started, backgrounded else { return }
        backgrounded = false
        listeners.rebind()
        #if canImport(CoreBluetooth)
        BLEDataPipe.refresh()
        #endif
    }

    /// Sends `bye` on every session and stops listening.
    @MainActor
    public func stop(reason: String = "stopped") {
        guard started else { return }
        started = false
        hub.shutdown(reason: reason)
        listeners.stop()
        #if canImport(CoreBluetooth)
        BLEDataPipe.disable()
        #endif
    }

    // MARK: state

    private func apply(_ s: HubState) {
        if upTransports != s.up { upTransports = s.up }
        if activeTransport != s.active { activeTransport = s.active }
        if allowedServices != s.allowed { allowedServices = s.allowed }
        if speeds != s.speeds { speeds = s.speeds }
        if sessionCount != s.sessions { sessionCount = s.sessions }
    }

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

/// The two TCP listeners on port 47140. Everything runs on the hub queue.
final class Listeners {
    private let q: DispatchQueue
    private let accept: (NWConnection, TransportKind) -> Void
    var log: ((String) -> Void)?

    private var current: [TransportKind: NWListener] = [:]
    private var ready: Set<TransportKind> = []
    /// a newer bind supersedes a pending one
    private var generation: [TransportKind: Int] = [:]
    /// one immediate rebind after a failure; later ones wait for an event (activation, Wi-Fi path)
    private var retried: Set<TransportKind> = []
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
            self.retried = []
            self.replace(.wired)
            self.replace(.wifi)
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
                self.retried.remove(kind)
            case .failed(let e):
                self.log?("\(kind.rawValue) listener failed: \(e)")
                self.ready.remove(kind)
                self.current[kind] = nil
                l.cancel()
                if self.running && !self.retried.contains(kind) {
                    self.retried.insert(kind)
                    self.replace(kind)
                }
            case .waiting:
                // e.g. no Wi-Fi: the path monitor binds again when it comes back
                self.ready.remove(kind)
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
