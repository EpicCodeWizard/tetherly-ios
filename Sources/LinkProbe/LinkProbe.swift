// Public API of the P2P link probe for the onboarding. Nothing runs until `start` or `reconnect`
// is called: no listener, no Bonjour, no Local Network prompt, no Bluetooth connection.
// app/docs/setup-architecture.md (iOS section and "Connection profiles and reconnect") describes
// the flow, the prompts and the UI states.

import Foundation
import Observation
@_exported import LinkProbeCore

/// How the phone offers the coordination channel to the PC. The PC chooses what it uses; this is
/// the phone's opt-out: "Wired only" never connects to the PC over Bluetooth.
public enum LinkTransport: String, Sendable {
    /// the cable (usbmux) and Bluetooth LE, whichever the PC reaches first
    case auto
    /// the cable only; no Bluetooth link
    case wiredOnly
}

/// Result of `revalidateBestProfile`.
public struct ProfileRevalidation: Equatable, Sendable {
    /// the profile whose link answered (or the last one tried)
    public var profile: Profile?
    public var result: Revalidation
    /// names of the profiles tried, in order
    public var tried: [String]
}

@MainActor
@Observable
public final class LinkProbe {
    public static let shared = LinkProbe()

    public enum Outcome: Equatable, Sendable {
        /// not started, or cancelled
        case idle
        /// listening for the PC on the cable or Bluetooth, exchanging, probing or measuring (see `progress`)
        case running
        /// the PC chose this method; the link is stored (`storedLink`)
        case chosen(method: String, metrics: LinkMetrics?)
        /// no wireless method worked: "only Bluetooth and wired will work"
        case networkUnavailable(String)
        /// an ultraquick run: these methods connect; nothing was measured, chosen or stored
        case listed([String])
        /// a reconnect delivered this profile (name); `reconnectCheck` holds the phone's own test of its link
        case reconnected(profile: String)
        /// the probe could not start (for example port 47130 already in use)
        case failed(String)
    }

    public struct Progress: Equatable, Sendable {
        public var phase: SessionPhase = .waitingForPC
        public var startedAt: Date? = nil
        /// seconds of the current run window (from the PC's run message), 0 outside a run
        public var runSecs: Int = 0
        public var runStartedAt: Date? = nil
        /// methods that carried traffic so far ("udp", "tcp", "webrtc (diff)" ...)
        public var working: [String] = []
        public var resultCount: Int = 0
        public var lastResult: ProbeResult? = nil
        public var lastMetrics: LinkMetrics? = nil
        /// one human line for a status label
        public var message: String = ""
    }

    public private(set) var outcome: Outcome = .idle
    public private(set) var progress = Progress()
    /// recent probe log lines (also in OSLog, subsystem com.epiccodewizard.tetherly, category linkprobe)
    public private(set) var log: [String] = []
    /// the phone's own test of the profile a reconnect just delivered (nil until it finished)
    public private(set) var reconnectCheck: Revalidation?
    /// bumped whenever the stored profiles change, so a view that reads `profiles` refreshes
    public private(set) var profilesVersion = 0

    @ObservationIgnored private var host: ProbeHost?
    @ObservationIgnored private var backend: PhoneBackend?
    @ObservationIgnored private var onProgress: ((Progress) -> Void)?
    @ObservationIgnored private let store = LinkStore.appDefault()
    @ObservationIgnored private let profileStore = ProfileStore.appDefault()
    @ObservationIgnored private var reconnectMode = false
    /// Set by `ensureListening`: whenever a run ends, the light listener comes back.
    @ObservationIgnored private var keepListening = false
    @ObservationIgnored private var graceID = UUID()
    /// bumped by every PC session that says hello: a shutdown planned after one run must not end
    /// the next run, which may already be going on the same host
    @ObservationIgnored private var sessionGen = 0
    @ObservationIgnored private var ble: AnyObject?
    /// Answers the PC's check of a saved link while the light listener runs.
    @ObservationIgnored private let responder = LinkResponder()

    public init() {}

    public var isRunning: Bool { outcome == .running }

    /// The link chosen in an earlier probe, if any.
    public var storedLink: StoredLink? { store.load() }

    // MARK: - profiles

    /// Every profile the PC has sent, in the order stored.
    public var profiles: [Profile] { _ = profilesVersion; return profileStore.profiles }

    /// The profile the PC marked active (the last one it sent or one used successfully).
    public var activeProfile: Profile? { _ = profilesVersion; return profileStore.active }

    /// Removes the stored profiles on this phone only; the PC sends them again on the next reconnect.
    public func forgetProfiles() { profileStore.clear(); profilesVersion += 1 }

    // MARK: - transport setting

    private static let transportKey = "linkprobe.transport"

    /// Where this phone offers the coordination channel. Default `.auto`; takes effect the next
    /// time `start` or `reconnect` runs.
    public var transport: LinkTransport {
        get { UserDefaults.standard.string(forKey: Self.transportKey).flatMap(LinkTransport.init(rawValue:)) ?? .auto }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: Self.transportKey) }
    }

    // MARK: - start and reconnect

    /// Starts listening on 127.0.0.1:47130 for the PC (over the USB cable) and, unless
    /// `transport` is `.wiredOnly`, connects to the PC's Bluetooth link service; boots both probe
    /// engines, which triggers the Local Network prompt on first use. `progress` is called on the
    /// main thread on every change. Returns false if already running or the port is taken.
    @discardableResult
    public func start(progress: ((Progress) -> Void)? = nil) -> Bool {
        reconnectMode = false
        guard begin(progress: progress) else { return false }
        // boot right away: Local Network permission and STUN run while the PC side gets going
        backend?.prepare(part: { _ in }, offer: { _, _ in })
        notify()
        return true
    }

    /// The phone half of Reconnect. Listens like `start` (cable and Bluetooth) but boots no probe
    /// engine: the PC sends the profile list and the active profile (new token included), the
    /// phone stores them, then tests the profile's link itself (`reconnectCheck`). If the PC's own
    /// test fails it connects again for a full probe on the same listener and `outcome` follows
    /// that probe. The listener closes 3 minutes after the last PC session. Returns false if
    /// already running or the port is taken.
    @discardableResult
    public func reconnect(progress: ((Progress) -> Void)? = nil) -> Bool {
        reconnectMode = true
        reconnectCheck = nil
        guard begin(progress: progress) else { return false }
        self.progress.message = "Waiting for the PC (cable or Bluetooth)"
        notify()
        return true
    }

    /// The light listener for the connectivity prompts: listens on 127.0.0.1:47130 for the PC
    /// over the cable and connects to the PC's Bluetooth link service (unless `.wiredOnly`), with no probe
    /// engine booted and no network traffic of its own; a PC session that starts a probe boots
    /// the engines then, as with `reconnect`. Call when the app comes to the foreground. Kept
    /// until `cancel`; a run started by `start` or `reconnect` takes the port over and the light
    /// listener comes back when that run ends. Does nothing if something already listens.
    /// `fresh` (coming back to the foreground): restart the listener unless a PC is attached,
    /// since iOS may have reclaimed its socket while suspended.
    public func ensureListening(fresh: Bool = false) {
        keepListening = true
        if let h = host {
            // a user-started run still waiting for the PC (.running) keeps its live listener
            if h.hasPeer || (h.isListening && (!fresh || outcome == .running)) { return }
            shutdown()
            if outcome == .running { outcome = .idle }
        }
        reconnectMode = true
        guard begin(progress: nil) else { return }
        outcome = .idle
        progress.message = "Waiting for the PC (cable or Bluetooth)"
        startResponder()
    }

    /// The app is back after iOS suspended it: the probe engines' sockets are gone, so the host
    /// and its engines start fresh (a session that spanned the suspension is stale: the PC
    /// cancelled it and starts a new one right away).
    public func restartAfterSuspension() {
        guard host != nil else { ensureListening(); return }
        shutdown()
        if outcome == .running { outcome = .idle }
        ensureListening()
    }

    /// Runs a PC coordination session on a data link channel (service `_probe`): the probe then
    /// works with only Wi-Fi between the PC and the phone, since 127.0.0.1:47130 is reachable over
    /// the cable only. Starts the light listener first if nothing listens. False when no host
    /// could start (the channel is then closed by the caller).
    public func attachDataLink(_ conn: CoordConnection) -> Bool {
        if host == nil { ensureListening() }
        guard let h = host else { return false }
        h.attach(conn, kind: .datalink)
        return true
    }

    /// Sends the phone's network state on the PC's held cable status connection, if one is open.
    public func notifyPC(networkUp: Bool) {
        host?.notifyStatus(networkUp: networkUp)
    }

    /// The saved links the PC dials, answered while nothing else holds their ports.
    private func startResponder() {
        var links = profileStore.profiles.compactMap(\.link)
        if let l = store.load() { links.append(l) }
        responder.logLine = { [weak self] line in self?.post(.log(line)) }
        responder.onAnswered = { ConnectivityMonitor.shared.pcReachedPhone() }
        responder.start(links: links)
    }

    private func resumeListening() {
        guard keepListening else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { self.ensureListening() } }
    }

    private func begin(progress: ((Progress) -> Void)?) -> Bool {
        // running with no host left (a shutdown ended it): nothing holds the port, start over
        if outcome == .running && host != nil { onProgress = progress ?? onProgress; return false }
        // the light listener holds the port: a real run replaces it
        if host != nil { shutdown() }
        onProgress = progress
        self.progress = Progress(startedAt: Date(), message: "Waiting for the PC on the cable")
        log = []
        let backend = PhoneBackend { [weak self] line in self?.post(.log(line)) }
        let responder = self.responder
        backend.onBoot = { responder.stop() }
        let host = ProbeHost(backend: backend, store: store, profiles: profileStore, subnet: { currentWifiSubnet() }) { [weak self] e in self?.post(e) }
        host.onPeer = { kind, open in ConnectivityMonitor.shared.peer(kind, open: open) }
        do {
            try host.start()
        } catch {
            backend.stop()
            outcome = .failed("could not listen on 127.0.0.1:\(LinkWire.port): \(error)")
            return false
        }
        self.backend = backend; self.host = host
        outcome = .running
        startBluetooth(host)
        return true
    }

    private func startBluetooth(_ host: ProbeHost) {
        #if canImport(CoreBluetooth)
        guard transport == .auto else { ble = nil; return }
        let p = BLELink.shared
        p.logLine = { [weak self] line in self?.post(.log(line)) }
        p.onConnection = { [weak host] c in host?.attach(c) }
        p.start()
        ble = p
        #endif
    }

    /// Stops listening and probing. The stored link and profiles are kept.
    public func cancel() {
        shutdown()
        outcome = .idle
        progress.message = "Cancelled"
        notify()
        resumeListening()
    }

    /// Deletes the stored link.
    public func forgetLink() { store.clear() }

    // MARK: - revalidation without the cable

    /// Checks the stored link without the cable (a PING over the stored method and address).
    public func revalidate() async -> Revalidation {
        guard let l = store.load() else { return .noStoredLink }
        return await revalidateLink(l)
    }

    /// Revalidates; if that fails, starts the full probe again (the PC must be connected).
    /// Returns the revalidation result; watch `outcome` for the re-probe.
    public func revalidateOrReprobe(progress: ((Progress) -> Void)? = nil) async -> Revalidation {
        let r = await revalidate()
        if case .ok = r { return r }
        start(progress: progress)
        return r
    }

    /// No cable and no PC: tries the stored profiles' links until one answers. Order: profiles
    /// whose network is the one the phone is on now (the Wi-Fi subnet it was stored or used on),
    /// most recently used first, then the others by recent use. On cellular, same-network links
    /// are skipped (no shared Wi-Fi). The answering profile counts as used and becomes active.
    public func revalidateBestProfile() async -> ProfileRevalidation {
        let path: PathInfo = await withCheckedContinuation { c in DispatchQueue.global().async { c.resume(returning: currentPathInfo()) } }
        let order = ProfileOrder.candidates(profileStore.profiles, subnet: path.wifiSubnet, onCellular: path.onCellular)
        var last: Revalidation = .noStoredLink
        var tried: [String] = []
        for p in order {
            guard let link = p.link else { continue }
            tried.append(p.name)
            let r = await revalidateLink(link)
            last = r
            if case .ok = r {
                try? profileStore.markUsed(id: p.id, subnet: path.wifiSubnet)
                profilesVersion += 1
                return ProfileRevalidation(profile: profileStore.profile(id: p.id), result: r, tried: tried)
            }
        }
        return ProfileRevalidation(profile: nil, result: last, tried: tried)
    }

    // MARK: - events

    nonisolated private func post(_ e: SessionEvent) {
        DispatchQueue.main.async { MainActor.assumeIsolated { self.handle(e) } }
    }

    private func handle(_ e: SessionEvent) {
        guard host != nil else { return }
        switch e {
        case .phase(let p):
            progress.phase = p
            if p == .exchanging { sessionGen += 1 }
            if case .reconnected = outcome { outcome = .running; graceID = UUID() }   // a probe follows the reconnect
            switch p {
            case .waitingForPC: progress.message = "Waiting for the PC on the cable"
            case .exchanging: progress.message = "Connected to the PC"
            case .probing(_, let secs):
                progress.runSecs = secs; progress.runStartedAt = Date()
                progress.message = "Trying every way to reach the PC"
            case .measuring(let m): progress.runSecs = 0; progress.message = "Measuring \(m)"
            case .choosing: progress.message = "Choosing the best link"
            case .finished: break
            }
        case .result(let r):
            progress.resultCount += 1
            progress.lastResult = r
            let name = r.set == .diff && SameNetEngine.methods.contains(r.method) ? "\(r.method) (diff)" : r.method
            if r.ok && !progress.working.contains(name) { progress.working.append(name) }
        case .metrics(let m):
            progress.lastMetrics = m
        case .chosen(let l):
            outcome = .chosen(method: l.method, metrics: l.metrics)
            progress.message = "Using \(l.method)"
            // the PC sends the profile right after the choice: keep the listener a moment
            deferShutdown(seconds: 8)
        case .noLink(let why):
            outcome = .networkUnavailable(why)
            progress.message = "No wireless link: \(why)"
            deferShutdown(seconds: 8)
        case .listed(let names):
            outcome = .listed(names)
            progress.message = names.isEmpty ? "No method connects" : "\(names.count) methods connect"
            deferShutdown(seconds: 8)
        case .profileStored(let p):
            profilesVersion += 1
            if reconnectMode {
                outcome = .reconnected(profile: p.name)
                progress.message = "Profile \(p.name) received"
                checkReconnectedProfile(p)
                scheduleGrace()
            }
        case .profilesSynced(let n):
            profilesVersion += 1
            appendLog("PC sent \(n) profiles")
        case .profileForgotten(let id):
            profilesVersion += 1
            appendLog("PC forgot profile \(id)")
        case .reconnectDone:
            progress.phase = .finished
            scheduleGrace()
        case .failed(let why):
            // the PC went away (cable out, PC app closed): keep listening for it to come back
            progress.phase = .waitingForPC
            progress.message = "\(why). Waiting for the PC to reconnect"
            appendLog(why)
        case .log(let line):
            appendLog(line)
            return
        }
        notify()
    }

    /// The phone's half of the link test: a PING from the phone over the profile's stored link
    /// (the PC runs its own test over the cable or Bluetooth in the meantime).
    private func checkReconnectedProfile(_ p: Profile) {
        guard let link = p.link else { reconnectCheck = .noStoredLink; return }
        Task { @MainActor in
            let r = await revalidateLink(link)
            self.reconnectCheck = r
            if case .ok = r { try? self.profileStore.markUsed(id: p.id, subnet: currentWifiSubnet()); self.profilesVersion += 1 }
            self.notify()
        }
    }

    private func scheduleGrace() {
        let id = UUID()
        graceID = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 180) { [weak self] in
            MainActor.assumeIsolated {
                guard let self = self, self.graceID == id, case .reconnected = self.outcome else { return }
                self.shutdown()
                self.notify()
                self.resumeListening()
            }
        }
    }

    private func deferShutdown(seconds: Double) {
        let h = host, gen = sessionGen
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            MainActor.assumeIsolated {
                // a new PC session since (the PC probing again right away) keeps the host
                guard let self = self, self.host === h, self.sessionGen == gen else { return }
                self.shutdown()
                self.resumeListening()
            }
        }
    }

    private func appendLog(_ line: String) {
        log.append(line)
        if log.count > 400 { log.removeFirst(100) }
    }

    private func notify() { onProgress?(progress) }

    private func shutdown() {
        responder.stop()
        #if canImport(CoreBluetooth)
        (ble as? BLELink)?.stop()
        #endif
        ble = nil
        host?.stop(); host = nil
        backend?.stop(); backend = nil
    }
}
