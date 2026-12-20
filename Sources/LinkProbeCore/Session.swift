import Foundation

/// What the session needs from the probing engines (Network.framework on the phone, a fake in tests).
/// Callbacks may come from any queue.
public protocol ProbeBackend: AnyObject {
    /// Boots the engines and hands over each set's details the moment that set is ready
    /// (`{"same": {...}}`, then `{"diff": {...}}`), and each WebRTC offer once gathered. Nothing
    /// waits for the slowest piece.
    func prepare(part: @escaping (JSONValue) -> Void, offer: @escaping (ProbeSet, String) -> Void)
    /// The PC's WebRTC answer for `set`.
    func rtcAnswer(set: ProbeSet, sdp: String)
    func peerBlob(_ data: JSONValue)
    func run(id: Int, sets: [ProbeSet], secs: Int, emit: @escaping (ProbeResult) -> Void, done: @escaping () -> Void)
    func measure(method: String, set: ProbeSet?, secs: Int, done: @escaping (LinkMetrics) -> Void)
    /// Measurement v2: one matched-load round. Backends without it run the plain measurement.
    func measure(method: String, set: ProbeSet?, secs: Int, round: Int?, done: @escaping (LinkMetrics) -> Void)
    /// The link to persist for a `choose`; nil plus a reason when the method is unknown.
    func link(method: String, set: ProbeSet?, addr: String?, metrics: LinkMetrics?) -> (StoredLink?, String)
    func stop()
}

public extension ProbeBackend {
    func measure(method: String, set: ProbeSet?, secs: Int, round: Int?, done: @escaping (LinkMetrics) -> Void) {
        measure(method: method, set: set, secs: secs, done: done)
    }
}

public enum SessionPhase: Equatable, Sendable {
    case waitingForPC
    case exchanging          // hello, blobs, clock
    case probing(id: Int, secs: Int)
    case measuring(method: String)
    case choosing
    case finished
}

public enum SessionEvent: Sendable {
    case phase(SessionPhase)
    case result(ProbeResult)
    case metrics(LinkMetrics)
    case chosen(StoredLink)
    case noLink(String)
    case failed(String)
    case log(String)
    /// a profile from the PC was stored (the PC's `profile` message)
    case profileStored(Profile)
    /// the PC replaced the whole list; the count it now holds
    case profilesSynced(Int)
    case profileForgotten(String)
    /// a reconnect session ended (the PC said bye or went away after the profile arrived)
    case reconnectDone
    /// an ultraquick run ended: only which methods connect, nothing chosen or stored (the names)
    case listed([String])
}

/// The text the onboarding shows when neither Wi-Fi nor the internet path works.
public let noWirelessLinkReason = "only Bluetooth and wired will work"

/// One PC connection: answers the PC's messages in order and drives the backend.
public final class ProbeSession {
    private let q = DispatchQueue(label: "com.tetherly.dev.linkprobe.session")
    private let backend: ProbeBackend
    private let store: LinkStore?
    private let profiles: ProfileStore?
    private let subnet: () -> String?
    private let send: (String) -> Void
    private let events: (SessionEvent) -> Void
    /// the details sent so far (one part per set), resent to nothing: kept for a late hello
    private var parts: [JSONValue] = []
    private var partSets = Set<ProbeSet>()
    /// offers gathered before their set's details went out
    private var heldOffers: [(ProbeSet, String)] = []
    private var blobWanted = false
    private var helloDone = false
    private var okMethods = Set<String>()
    private var runsDone = 0
    private var metrics: [String: LinkMetrics] = [:]
    private var ended = false
    private var chose = false
    private var lastChosen: StoredLink?
    /// hello said mode "reconnect": profiles only, no probe engines
    private var reconnectMode = false
    /// the PC's hello said "list" (ultraquick): no choice follows
    private var listMode = false
    private var profileStored = false
    /// any line arrived from the PC
    private var heardAny = false
    /// when the last line from the PC arrived, or a run or measurement of this session ended
    /// (the PC says nothing while the phone's run goes on: that is not silence)
    private var lastHeard = Date()
    /// runs and measurements of this session the backend has not finished (the PC waits quietly)
    private var inFlight = 0

    /// `profiles`: where profiles from the PC go (nil: this session refuses them and says so).
    /// `subnet`: the Wi-Fi subnet the phone is on now, remembered with a profile.
    public init(backend: ProbeBackend, store: LinkStore?, profiles: ProfileStore? = nil, subnet: @escaping () -> String? = { nil },
                send: @escaping (String) -> Void, events: @escaping (SessionEvent) -> Void) {
        self.backend = backend; self.store = store; self.profiles = profiles; self.subnet = subnet
        self.send = send; self.events = events
    }

    public func receive(line: String) { q.async { self.handle(line) } }

    /// Nothing arrived from the PC yet: the PC's held cable status connection (it says nothing).
    public var isStatusOnly: Bool { q.sync { !heardAny && !ended } }

    /// Another connection may take this one's place: it ended, the PC never said hello on it, or
    /// it went quiet (nothing from the PC for `staleAfter` seconds with no run or measurement of
    /// its own in flight).
    func yields(staleAfter: TimeInterval) -> Bool {
        q.sync { ended || !helloDone || (inFlight == 0 && Date().timeIntervalSince(lastHeard) > staleAfter) }
    }

    /// The PC went away. Judges the outcome if no `choose` came.
    public func connectionClosed() {
        q.async {
            guard !self.ended else { return }
            self.ended = true
            // the PC's cable status check: it connects and closes without sending anything
            if !self.heardAny { return }
            if self.reconnectMode {
                if self.profileStored { self.events(.reconnectDone) } else { self.events(.failed("the PC disconnected before sending the profile")) }
                return
            }
            if self.chose { return }
            if self.listMode, self.runsDone > 0 { self.finishList(); return }
            if self.runsDone > 0 && self.okMethods.isEmpty { self.events(.noLink(noWirelessLinkReason)) }
            else { self.events(.failed("the PC disconnected before choosing a link")) }
        }
    }

    private func out(_ m: LinkMessage) { send(m.line) }

    private func handle(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || ended { return }
        heardAny = true
        lastHeard = Date()
        guard let msg = LinkMessage.parse(trimmed) else { out(.error("not a JSON object with \"t\"")); return }
        if !helloDone { guard case .hello = msg else { out(.error("send hello first")); return } }
        switch msg {
        case .hello(let v, let role, _, let mode):
            out(.hello(v: LinkWire.version, role: "phone", profiles: LinkWire.profilesVersion))
            if v != LinkWire.version { out(.error("version \(v) not supported; this phone speaks \(LinkWire.version)")); return }
            if role != "pc" { events(.log("hello from role \(role)")) }
            helloDone = true
            events(.phase(.exchanging))
            if mode == "reconnect" {
                // profiles only: nothing is booted (no listeners, no STUN, no Local Network prompt)
                reconnectMode = true
                events(.log("reconnect session"))
                return
            }
            if mode == "list" { listMode = true; events(.log("ultraquick: listing methods only")) }
            sendBlobWhenReady()
        case .blob(let side, let data):
            if side == "phone" { out(.error("blob side must be pc")); return }
            backend.peerBlob(data)
            events(.log("PC blob received"))
        case .rtc(let set, let sdp):
            if let s = ProbeSet(rawValue: set), !sdp.isEmpty { backend.rtcAnswer(set: s, sdp: sdp) }
        case .clock(let o):
            var obj = o.object ?? [:]
            obj["t"] = "clock"
            obj["phone_ms"] = .number((Date().timeIntervalSince1970 * 1000).rounded())
            out(.clock(.object(obj)))
        case .run(let id, let set, let secs):
            let sets: [ProbeSet] = set == "all" ? ProbeSet.allCases : (ProbeSet(rawValue: set).map { [$0] } ?? ProbeSet.allCases)
            let window = min(max(secs, 5), 600)
            events(.phase(.probing(id: id, secs: window)))
            inFlight += 1
            backend.run(id: id, sets: sets, secs: window, emit: { r in
                self.q.async {
                    if r.ok { self.okMethods.insert(r.method) }
                    self.out(.result(r)); self.events(.result(r))
                }
            }, done: {
                self.q.async { self.inFlight = max(0, self.inFlight - 1); self.lastHeard = Date(); self.runsDone += 1; self.out(.done(id: id)) }
            })
        case .measure(let m, let set, let secs, let round):
            events(.phase(.measuring(method: m)))
            inFlight += 1
            backend.measure(method: m, set: set, secs: min(max(secs, 1), 60), round: round) { mt in
                self.q.async { self.inFlight = max(0, self.inFlight - 1); self.lastHeard = Date(); self.metrics[mt.method] = mt; self.out(.metrics(mt)); self.events(.metrics(mt)) }
            }
        case .choose(let m, let set, let addr):
            events(.phase(.choosing))
            chose = true
            if m.isEmpty || m == "none" {
                out(.ack(of: "choose", method: m, ok: true, detail: noWirelessLinkReason))
                events(.noLink(noWirelessLinkReason)); events(.phase(.finished))
                return
            }
            let (link, why) = backend.link(method: m, set: set, addr: addr, metrics: metrics[m])
            guard let l = link else {
                chose = false
                out(.ack(of: "choose", method: m, ok: false, detail: why)); return
            }
            do {
                try store?.save(l)
                lastChosen = l
                out(.ack(of: "choose", method: m, ok: true, detail: "stored"))
                events(.chosen(l)); events(.phase(.finished))
            } catch {
                chose = false
                out(.ack(of: "choose", method: m, ok: false, detail: "could not store the link: \(error)"))
            }
        case .profile(let w):
            guard let ps = profiles else { out(.profileAck(id: w.id, ok: false, detail: "this phone app does not store profiles")); return }
            do {
                let p = try ps.apply(w, ownLink: lastChosen, subnet: subnet())
                profileStored = true
                out(.profileAck(id: w.id, ok: true, detail: "stored"))
                events(.profileStored(p))
            } catch {
                out(.profileAck(id: w.id, ok: false, detail: "could not store the profile: \(error)"))
            }
        case .profiles(let list, let active):
            guard let ps = profiles else { out(.ack(of: "profiles", method: "", ok: false, detail: "this phone app does not store profiles")); return }
            do {
                let n = try ps.replace(list: list, active: active, subnet: subnet())
                out(.ack(of: "profiles", method: "", ok: true, detail: "\(n) stored"))
                events(.profilesSynced(n))
            } catch {
                out(.ack(of: "profiles", method: "", ok: false, detail: "could not store the profiles: \(error)"))
            }
        case .forgetProfile(let id):
            try? profiles?.forget(id: id)
            out(.ack(of: "forget_profile", method: "", ok: profiles != nil, detail: ""))
            events(.profileForgotten(id))
        case .error(let d): events(.log("PC error: \(d)"))
        case .ack, .done, .result, .metrics, .profileAck: break
        case .unknown(let t, _):
            if t == "bye", reconnectMode, profileStored { ended = true; events(.reconnectDone); return }
            if t == "bye", listMode, runsDone > 0 { ended = true; finishList(); return }
            events(.log("ignored message \(t)"))
        }
    }

    private func finishList() {
        events(.listed(okMethods.sorted()))
        events(.phase(.finished))
    }

    /// Streams the details: each set's part the moment the backend has it, each offer once its
    /// set's part went out (the PC answers an offer only for a set it knows).
    private func sendBlobWhenReady() {
        if blobWanted {
            for p in parts { out(.blob(side: "phone", data: p)) }
            return
        }
        blobWanted = true
        backend.prepare(part: { p in
            self.q.async {
                self.parts.append(p)
                for s in ProbeSet.allCases where p[s.rawValue] != nil { self.partSets.insert(s) }
                guard !self.ended else { return }
                self.out(.blob(side: "phone", data: p))
                let ready = self.heldOffers.filter { self.partSets.contains($0.0) }
                self.heldOffers.removeAll { self.partSets.contains($0.0) }
                for (s, sdp) in ready { self.out(.rtc(set: s.rawValue, sdp: sdp)) }
            }
        }, offer: { set, sdp in
            self.q.async {
                guard !self.ended else { return }
                if self.partSets.contains(set) { self.out(.rtc(set: set.rawValue, sdp: sdp)) } else { self.heldOffers.append((set, sdp)) }
            }
        })
    }
}

/// Listens on 127.0.0.1:`port` and runs one ProbeSession per PC connection. One session is the
/// current one; a new connection takes its place only when the current one yields (closed, no
/// hello on it yet, or quiet for a while) or when the new connection says hello itself (the PC
/// starting again, for example on a new carrier). Otherwise the new connection waits, and takes
/// over when the current one closes or when it says hello.
public final class ProbeHost {
    private typealias Peer = (conn: CoordConnection, session: ProbeSession)

    /// a session silent this long (nothing from the PC, nothing of its own in flight) yields
    static let staleAfter: TimeInterval = 30

    private let server: LineServer
    private let backend: ProbeBackend
    private let store: LinkStore?
    private let profiles: ProfileStore?
    private let subnet: () -> String?
    private let events: (SessionEvent) -> Void
    private let lock = NSLock()
    private var current: Peer?
    /// a connection that came while the current session was busy with the PC (at most one; a
    /// newer one replaces it)
    private var standby: Peer?
    /// A PC session opened (true) or closed (false), and over which channel. Called on the
    /// connection's queue; the connectivity prompt uses it as its "wired" and Bluetooth events.
    public var onPeer: ((CoordKind, Bool) -> Void)?

    public init(port: UInt16 = LinkWire.port, backend: ProbeBackend, store: LinkStore?, profiles: ProfileStore? = nil,
                subnet: @escaping () -> String? = { nil }, events: @escaping (SessionEvent) -> Void) {
        server = LineServer(port: port)
        self.backend = backend; self.store = store; self.profiles = profiles; self.subnet = subnet; self.events = events
    }

    /// Starts listening; returns the bound port.
    @discardableResult public func start() throws -> UInt16 {
        server.onConnect = { [weak self] conn in self?.accept(conn, kind: .cable) }
        let p = try server.start()
        events(.phase(.waitingForPC))
        return p
    }

    public func stop() {
        server.stop()
        lock.lock(); let c = current, w = standby; current = nil; standby = nil; lock.unlock()
        c?.conn.close()
        w?.conn.close()
    }

    /// The cable listener is up (false after iOS reclaimed its socket in the background).
    public var isListening: Bool { server.isListening }

    /// A PC session is open (or waiting), over the cable, Bluetooth or the data link.
    public var hasPeer: Bool { lock.lock(); defer { lock.unlock() }; return current != nil || standby != nil }

    /// Tells the PC's held cable status connection that the phone's network changed (a line the
    /// PC reads as an event). Nothing is sent into a probe or profile session.
    public func notifyStatus(networkUp: Bool) {
        lock.lock(); let c = current; lock.unlock()
        guard let c, c.session.isStatusOnly else { return }
        c.conn.send("{\"t\":\"phone_net\",\"up\":\(networkUp)}\n")
    }

    /// Runs a session on a connection that did not come through the TCP listener (Bluetooth LE,
    /// or a data link channel with `kind` `.datalink`). It replaces the current session only as
    /// the type comment says; else it waits.
    public func attach(_ conn: CoordConnection, kind: CoordKind = .bluetooth) { accept(conn, kind: kind) }

    private func accept(_ conn: CoordConnection, kind: CoordKind) {
        let session = ProbeSession(backend: backend, store: store, profiles: profiles, subnet: subnet,
                                   send: { [weak conn] in conn?.send($0) }, events: events)
        conn.onLine = { [weak self, weak conn] line in
            guard let self, let conn else { return }
            self.route(line, conn: conn, session: session, kind: kind)
        }
        conn.onClose = { [weak self, weak conn] in
            guard let self else { return }
            self.lock.lock()
            let mine = conn != nil && self.current?.conn === conn
            let next = mine ? self.standby : nil
            if mine { self.current = next; self.standby = nil }
            else if conn != nil, self.standby?.conn === conn { self.standby = nil }
            self.lock.unlock()
            self.onPeer?(kind, false)
            if mine { session.connectionClosed() }
            if next != nil { self.events(.log("PC connected (the waiting connection)")) }
        }
        switch takeOver((conn, session), force: false, queue: true) {
        case .now(let old):
            old?.conn.close()
            events(.log("PC connected"))
        case .waiting(let dropped):
            dropped?.conn.close()
            events(.log("PC connection over \(kind.rawValue) waits: another coordination session is active"))
        case .gone:
            break
        }
        onPeer?(kind, true)
        conn.startReading()
    }

    /// A line from the PC: to its session if current. A waiting connection takes over when it
    /// says hello (the PC starts again on it) or when the current session yielded meanwhile;
    /// other lines on it are dropped, since its session must not drive the shared backend.
    private func route(_ line: String, conn: CoordConnection, session: ProbeSession, kind: CoordKind) {
        lock.lock()
        let isCurrent = current?.conn === conn
        let waiting = standby?.conn === conn
        lock.unlock()
        if isCurrent { session.receive(line: line); return }
        guard waiting else { return }
        switch takeOver((conn, session), force: Self.isPCHello(line), queue: false) {
        case .now(let old):
            old?.conn.close()
            events(.log("PC connected over \(kind.rawValue): it takes over the coordination"))
            session.receive(line: line)
        case .waiting:
            events(.log("ignored a line on the waiting \(kind.rawValue) connection: another coordination session is active"))
        case .gone:
            break
        }
    }

    private enum Takeover {
        /// `peer` is current; the session it replaced, if any
        case now(Peer?)
        /// `peer` waits; the waiting connection it replaced, if any
        case waiting(Peer?)
        /// `peer` is neither current nor waiting any more (closed or replaced)
        case gone
    }

    /// Makes `peer` current if the current session yields, or always with `force` (the PC said
    /// hello on it). Otherwise a new connection (`queue`) becomes the waiting one, and a waiting
    /// one stays so.
    private func takeOver(_ peer: Peer, force: Bool, queue: Bool) -> Takeover {
        while true {
            lock.lock(); let cur = current; lock.unlock()
            if let cur, cur.conn === peer.conn { return .now(nil) }
            // judged outside the lock: the session answers on its own queue
            let yields = force || (cur.map { $0.session.yields(staleAfter: Self.staleAfter) } ?? true)
            lock.lock()
            if current?.conn !== cur?.conn { lock.unlock(); continue }   // changed while judging
            if !queue, standby?.conn !== peer.conn { lock.unlock(); return .gone }
            if yields {
                current = peer
                if standby?.conn === peer.conn { standby = nil }
                lock.unlock()
                return .now(cur)
            }
            if !queue { lock.unlock(); return .waiting(nil) }
            let prev = standby
            standby = peer
            lock.unlock()
            return .waiting(prev)
        }
    }

    private static func isPCHello(_ line: String) -> Bool {
        guard case .hello(_, let role, _, _)? = LinkMessage.parse(line.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return role == "pc"
    }
}
