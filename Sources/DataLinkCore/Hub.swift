import Foundation
import Dispatch

/// One reliable ordered duplex byte stream: a TCP connection (wired, wifi) or the BLE data
/// characteristic pair. The hub calls `start` once, then every callback must arrive on that queue.
public protocol DataCarrier: AnyObject {
    var kind: TransportKind { get }
    func start(queue: DispatchQueue)
    /// One read at a time; nil once the carrier is closed. Not calling it again is the back pressure.
    func read(_ done: @escaping (Data?) -> Void)
    /// `done(false)`: the carrier broke
    func send(_ data: Data, done: @escaping (Bool) -> Void)
    func close()
    /// The most bytes per send: what the carrier moves in well under the PC's 3 s check, so a
    /// pong never waits behind a long batch.
    var maxBatch: Int { get }
}

public extension DataCarrier {
    var maxBatch: Int { 64 * 1024 }
}

public enum DataLinkError: Error, Equatable, Sendable {
    /// the channel was closed (by this side, or the PC closed it)
    case closed
    /// the transport under the channel went away; the PC reopens through the layer
    case moved
    /// a second `receive` while one is waiting
    case concurrentReceive
}

/// What the UI shows. `active` is the phone's estimate of the PC's pick (same rule, the PC decides).
public struct HubState: Equatable, Sendable {
    public var up: Set<TransportKind> = []
    public var active: TransportKind?
    public var allowed: Set<String> = []
    /// slower direction of the last speed test, Mbit/s, per transport kind (the best session of it)
    public var speeds: [TransportKind: Double] = [:]
    public var sessions = 0
    /// carriers accepted whose control session is not up yet (preamble, hello)
    public var connecting = 0
    /// No PC session on any transport and none coming up: the phone is not connected to a PC.
    public var unlinked: Bool { sessions == 0 && connecting == 0 }
    public init() {}
}

/// The phone's data layer without the platform: accepts carriers, checks preambles, runs one
/// control session per carrier (several per transport are fine, e.g. one per Wi-Fi method) and
/// hands opened channels to the registered services. All state lives on `queue`.
public final class LinkHub: @unchecked Sendable {
    public typealias Handler = @Sendable (DataChannel) async -> Void

    public static let speedService = "_speed"

    struct Registration {
        var spec: ServiceSpec
        var handler: Handler
    }

    public let queue = DispatchQueue(label: "com.tetherly.dev.datalink.hub")
    public let phoneID: String
    /// wifi preambles only: is this the PC token of a stored profile
    public var tokenCheck: ([UInt8]) -> Bool = { _ in false }
    /// on `queue`, whenever `state` changes
    public var onState: ((HubState) -> Void)?
    public var log: ((String) -> Void)?
    /// The PC's Bluetooth request, on `queue`, with the function that answers it (safe from
    /// any thread; each call is one `pair_bt_state` frame to the PC).
    public var onPairBluetooth: ((PairBluetoothRequest, @escaping @Sendable (PairBluetoothState) -> Void) -> Void)?

    private let lock = NSLock()
    private var services: [String: Registration] = [:]
    private var runners: [ObjectIdentifier: SessionRunner] = [:]
    private var lastState = HubState()
    /// carriers between `accept` and their control session up (or gone), on `queue`
    private var pending = Set<ObjectIdentifier>()
    /// the phone's own interfaces (on `queue`); nil until the platform reported them
    private var net: PhoneNet?
    /// a stray connection that never sends its preamble is dropped after this
    static let preambleTimeout: TimeInterval = 10

    public init(phoneID: String) {
        self.phoneID = phoneID
        // not high bandwidth: the PC speed tests Bluetooth too, and ranks it by the result
        register(LinkHub.speedService, highBandwidth: false) { ch in await SpeedTest.run(ch) }
    }

    // MARK: services

    /// `handler` runs once per channel the PC opens to `service`. Registering again replaces it.
    /// Any time is fine: live sessions get a `services` frame, so the PC can open it at once.
    public func register(_ service: String, highBandwidth: Bool, handler: @escaping Handler) {
        lock.lock()
        services[service] = Registration(spec: ServiceSpec(name: service, highBandwidth: highBandwidth), handler: handler)
        lock.unlock()
        queue.async { self.servicesChanged() }
    }

    public func unregister(_ service: String) {
        guard service != LinkHub.speedService else { return }
        lock.lock(); services[service] = nil; lock.unlock()
        queue.async { self.servicesChanged() }
    }

    private func servicesChanged() {
        for r in runners.values where r.isUp { r.announceServices() }
        publish()
    }

    func registration(_ name: String) -> Registration? {
        lock.lock(); defer { lock.unlock() }
        return services[name]
    }

    func serviceNames() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return services.keys.sorted()
    }

    // MARK: carriers

    /// A new connection or BLE subscription. Safe from any thread.
    public func accept(_ c: DataCarrier) {
        queue.async {
            c.start(queue: self.queue)
            self.pending.insert(ObjectIdentifier(c))
            self.publish()
            var done = false
            let timeout = DispatchWorkItem { if !done { done = true; c.close(); self.settled(c) } }
            self.queue.asyncAfter(deadline: .now() + LinkHub.preambleTimeout, execute: timeout)
            // whatever happened to it (an answer that could not be sent), it is not coming up now
            self.queue.asyncAfter(deadline: .now() + 2 * LinkHub.preambleTimeout) { self.settled(c) }
            self.readPreamble(c, Data()) { p, rest in
                if done { return }
                done = true
                timeout.cancel()
                guard let p = p else { c.close(); self.settled(c); return }
                self.route(c, p, rest)
                // a control carrier settles when its session is up or ends; any other now
                if p.kind != .control || c.kind == .wifi && !self.tokenCheck(p.token) { self.settled(c) }
            }
        }
    }

    /// `c` is no longer coming up (its session is up, or it failed). On `queue`.
    private func settled(_ c: DataCarrier) {
        if pending.remove(ObjectIdentifier(c)) != nil { publish() }
    }

    private func readPreamble(_ c: DataCarrier, _ buf: Data, _ then: @escaping (Preamble?, Data) -> Void) {
        c.read { d in
            guard let d = d else { then(nil, Data()); return }
            var b = buf
            b.append(d)
            if b.count < Preamble.size { self.readPreamble(c, b, then); return }
            let head = [UInt8](b.prefix(Preamble.size))
            then(Preamble.parse(head), Data(b.dropFirst(Preamble.size)))
        }
    }

    private func answer(_ c: DataCarrier, _ a: PreambleAnswer, then: (() -> Void)? = nil) {
        c.send(Data([a.rawValue])) { ok in
            if ok, let t = then { t() } else { c.close() }
        }
        if a != .ok { log?("\(c.kind.rawValue): preamble refused (\(a))") }
    }

    private func route(_ c: DataCarrier, _ p: Preamble, _ rest: Data) {
        // usbmux and the bonded BLE link are already private; only Wi-Fi proves the PC by token
        if c.kind == .wifi && !tokenCheck(p.token) { answer(c, .badToken); return }
        switch p.kind {
        case .control:
            answer(c, .ok) {
                let r = SessionRunner(hub: self, carrier: c)
                self.runners[ObjectIdentifier(r)] = r
                r.start(rest)
            }
        case .channel:
            guard let r = runners.values.first(where: { $0.session.session == p.session && !$0.gone }),
                  let ch = r.channels[p.channel], ch.ownStream else {
                answer(c, .unknownSession); return
            }
            guard !ch.hasStream else { answer(c, .busy); return }
            ch.reserveStream()
            answer(c, .ok) { ch.attach(c, rest) }
        }
    }

    // MARK: the phone's own interfaces

    /// The platform's view of this phone's Wi-Fi, cellular, wired and Bluetooth state, whole,
    /// whenever any part changes. Every up session tells the PC (frame `net`), which re-checks
    /// its links; sessions on an interface that went away end now, so the PC moves at once
    /// instead of after three pings. Safe from any thread.
    public func setNet(_ n: PhoneNet) {
        queue.async {
            let old = self.net
            guard n != old else { return }
            self.net = n
            self.log?("phone network: wifi \(n.wifi) \(n.wifiNet ?? "-"), cellular \(n.cellular), wired \(n.wired), bluetooth \(n.bluetooth)")
            let dead: (TransportKind) -> Bool = { k in
                (k == .wifi && old?.wifi == true && !n.wifi) || (k == .bluetooth && old?.bluetooth == true && !n.bluetooth)
            }
            // the PC hears it first on what still works, then the dead ones go
            for r in self.runners.values where r.isUp && !dead(r.carrier.kind) { r.announceNet(n) }
            for r in self.runners.values where dead(r.carrier.kind) { r.end("\(r.carrier.kind.rawValue) went away on the phone", clean: false) }
        }
    }

    /// What `setNet` last set.
    public var phoneNet: PhoneNet? { queue.sync { net } }

    // MARK: runners

    func runnerUp(_ r: SessionRunner, _ h: Hello) {
        // the PC restarted this session on a new carrier: the old one is dead
        for o in runners.values where o !== r && o.session.session == h.session { o.end("replaced", clean: true) }
        log?("\(r.carrier.kind.rawValue): session \(h.session) up (pc \(h.pcID))")
        pending.remove(ObjectIdentifier(r.carrier))
        // a new session learns the phone's interfaces at once
        if let n = net { r.announceNet(n) }
        publish()
    }

    func runnerEnded(_ r: SessionRunner, _ why: String) {
        runners[ObjectIdentifier(r)] = nil
        pending.remove(ObjectIdentifier(r.carrier))
        log?("\(r.carrier.kind.rawValue): session ended (\(why))")
        publish()
    }

    /// A Bluetooth request on `r`. The answers go back on the session that asked, else on
    /// any other session not on Bluetooth (the Bluetooth link coming up is news the PC has).
    func pairBluetooth(_ r: SessionRunner, _ req: PairBluetoothRequest) {
        log?("\(r.carrier.kind.rawValue): the PC asks for Bluetooth (pair \(req.pair))")
        let asked = ObjectIdentifier(r)
        let reply: @Sendable (PairBluetoothState) -> Void = { [weak self] s in
            guard let self else { return }
            self.queue.async {
                let live: (SessionRunner) -> Bool = { $0.isUp && !$0.gone }
                let to = self.runners[asked].flatMap { live($0) ? $0 : nil }
                    ?? self.runners.values.first { live($0) && $0.carrier.kind != .bluetooth }
                to?.pairBluetoothState(s)
            }
        }
        guard let f = onPairBluetooth else {
            reply(PairBluetoothState(seq: req.seq, state: .failed, reason: "Update Tetherly on the iPhone"))
            return
        }
        f(req, reply)
    }

    func open(_ r: SessionRunner, _ ch: DataChannel) {
        guard let reg = registration(ch.service) else { r.closeChannel(ch.id); return }
        let h = reg.handler
        Task { await h(ch) }
    }

    /// Sends `bye` on every session and closes them. Safe from any thread.
    public func shutdown(reason: String) {
        queue.async { for r in self.runners.values { r.bye(reason) } }
    }

    // MARK: state

    public var state: HubState { queue.sync { lastState } }

    func publish() {
        var s = HubState()
        var bestSpeed: [TransportKind: Double] = [:]
        var activeRunner: (kind: TransportKind, score: Double)?
        for r in runners.values where r.isUp {
            let k = r.carrier.kind
            s.up.insert(k)
            s.sessions += 1
            if let m = r.mbps { bestSpeed[k] = max(bestSpeed[k] ?? 0, m) }
            guard k.bandwidthClass == .high else { continue }
            // the PC's list: the cable and wifi by speed (an untested cable first, unmeasured
            // wifi below measured), Bluetooth last
            let score = r.mbps ?? (k == .wired ? Double.infinity : 0)
            if activeRunner == nil || score > activeRunner!.score || (score == activeRunner!.score && k < activeRunner!.kind) {
                activeRunner = (k, score)
            }
        }
        s.speeds = bestSpeed
        s.connecting = pending.count
        s.active = activeRunner?.kind ?? (s.up.contains(.bluetooth) ? .bluetooth : nil)
        lock.lock()
        let regs = services.values.map(\.spec)
        lock.unlock()
        let gated = s.active?.bandwidthClass == .low
        s.allowed = Set(regs.filter { !$0.name.hasPrefix("_") && !(gated && $0.highBandwidth) }.map(\.name))
        guard s != lastState else { return }
        lastState = s
        onState?(s)
    }
}

/// One control carrier and its session.
final class SessionRunner {
    unowned let hub: LinkHub
    let carrier: DataCarrier
    var session: ControlSession
    var channels: [UInt32: DataChannel] = [:]
    private var decoder = FrameDecoder()
    private var watch: KeepaliveWatch
    private var timer: DispatchSourceTimer?
    private var sending = false
    private(set) var gone = false
    private(set) var isUp = false
    /// speed test: what the phone received (up) and what the PC reported receiving (down)
    var upMbps: Double?
    var downMbps: Double?
    var mbps: Double? {
        guard let u = upMbps, let d = downMbps else { return nil }
        return min(u, d)
    }
    /// the PC's figure for this transport (frame `link`)
    var linkFigure: LinkFigure?
    private var lastLink: LinkSpeed?

    /// What channels on this session see: the PC's figure, else this side's own speed test, else
    /// the class default.
    var linkSpeed: LinkSpeed {
        let k = carrier.kind
        if let f = linkFigure { return LinkSpeed(bytesPerSecond: Double(f.bytesPerSec), bandwidthClass: k.bandwidthClass, measured: f.measured) }
        if let m = mbps, m > 0 { return LinkSpeed(bytesPerSecond: m * 125_000, bandwidthClass: k.bandwidthClass, measured: true) }
        return LinkSpeed.classDefault(k)
    }

    /// Tells open channels when the figure moved.
    func linkMaybeChanged() {
        let l = linkSpeed
        guard l != lastLink else { return }
        lastLink = l
        for ch in channels.values { ch.linkChanged(l) }
    }

    func announceServices() {
        guard !gone else { return }
        session.servicesChanged()
        pump()
    }

    func announceNet(_ n: PhoneNet) {
        guard !gone else { return }
        session.announceNet(n)
        pump()
    }

    func pairBluetoothState(_ s: PairBluetoothState) {
        guard !gone else { return }
        session.pairBluetoothState(s)
        pump()
    }

    /// bytes queued per multiplexed channel before `send` waits
    static let highWater = 256 * 1024
    /// one carrier write; keeps a TCP send in flight without buffering a whole window in memory
    static let batchBytes = 64 * 1024

    init(hub: LinkHub, carrier: DataCarrier) {
        self.hub = hub
        self.carrier = carrier
        let h = hub
        session = ControlSession(transport: carrier.kind, phoneID: hub.phoneID,
                                 lookup: { h.registration($0)?.spec }, serviceNames: { h.serviceNames() })
        watch = KeepaliveWatch(now: SessionRunner.now())
    }

    static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    func start(_ leftover: Data) {
        armTimer()
        if !leftover.isEmpty { feed(leftover) }
        readLoop()
    }

    private func readLoop() {
        guard !gone else { return }
        carrier.read { [weak self] d in
            guard let self = self, !self.gone else { return }
            guard let d = d else { self.end("carrier closed", clean: false); return }
            self.watch.heard(SessionRunner.now())
            self.feed(d)
            self.readLoop()
        }
    }

    /// One-shot timer re-armed to the current deadline: no wakeups while frames keep arriving
    /// beyond one per timeout.
    private func armTimer() {
        let t = DispatchSource.makeTimerSource(queue: hub.queue)
        t.setEventHandler { [weak self] in
            guard let self = self, !self.gone else { return }
            if self.watch.expired(SessionRunner.now()) { self.end("keepalive: no ping for \(Int(self.watch.timeout)) s", clean: false); return }
            self.schedule()
        }
        timer = t
        schedule()
        t.resume()
    }

    private func schedule() {
        let wait = max(0.05, watch.deadline - SessionRunner.now())
        timer?.schedule(deadline: .now() + wait, leeway: .milliseconds(250))
    }

    private func feed(_ d: Data) {
        let frames: [Frame]
        do { frames = try decoder.push(d) } catch { end("bad frame: \(error)", clean: false); return }
        for f in frames {
            for e in session.receive(f) { handle(e) }
            if gone { return }
        }
        pump()
    }

    private func handle(_ e: SessionEvent) {
        switch e {
        case .up(let h):
            isUp = true
            hub.runnerUp(self, h)
        case .opened(let id, let service, let priority, let own):
            let ch = DataChannel(id: id, service: service, priority: priority, transport: carrier.kind, ownStream: own, runner: self, link: linkSpeed)
            channels[id] = ch
            hub.open(self, ch)
        case .peerClosed(let id):
            channels.removeValue(forKey: id)?.end(nil)
        case .data(let id, let bytes):
            channels[id]?.deliver(Data(bytes))
        case .speed(_, let r):
            if r.dir == "down" { downMbps = r.mbps; hub.publish(); linkMaybeChanged() }
        case .link(let l):
            linkFigure = l
            linkMaybeChanged()
        case .pairBluetooth(let req):
            hub.pairBluetooth(self, req)
        case .ended(let why, let clean):
            end(why, clean: clean)
        }
    }

    func pump() {
        guard !sending, !gone else { return }
        var batch: [UInt8] = []
        let limit = min(SessionRunner.batchBytes, carrier.maxBatch)
        while batch.count < limit, let f = session.next() { f.encode(into: &batch) }
        if batch.isEmpty {
            wakeSenders()
            // our bye is out: nothing more to say on this carrier
            if session.isEnded { end("bye sent", clean: true) }
            return
        }
        sending = true
        carrier.send(Data(batch)) { [weak self] ok in
            guard let self = self else { return }
            self.sending = false
            if !ok { self.end("send failed", clean: false); return }
            self.wakeSenders()
            self.pump()
        }
    }

    private func wakeSenders() {
        for ch in channels.values where !ch.ownStream && session.mux.queued(ch.id) <= SessionRunner.highWater { ch.wakeSenders() }
    }

    // calls from channels (on the hub queue)

    func enqueue(_ id: UInt32, _ d: Data) {
        session.send(id, [UInt8](d))
        pump()
    }

    func queued(_ id: UInt32) -> Int { session.mux.queued(id) }

    func consumed(_ id: UInt32, _ n: Int) {
        session.consumed(id, n)
        if session.mux.hasControl { pump() }
    }

    func closeChannel(_ id: UInt32) {
        channels[id] = nil
        session.close(id)
        pump()
    }

    func reportSpeed(_ id: UInt32, _ r: SpeedReport) {
        upMbps = r.mbps
        session.speed(id, r)
        pump()
        hub.publish()
        linkMaybeChanged()
    }

    func bye(_ reason: String) {
        guard !gone else { return }
        session.bye(reason)
        pump()
    }

    func end(_ why: String, clean: Bool) {
        guard !gone else { return }
        gone = true
        timer?.cancel(); timer = nil
        carrier.close()
        let chs = channels.values
        channels = [:]
        for ch in chs { ch.end(DataLinkError.moved) }
        hub.runnerEnded(self, why)
    }
}

/// A channel the PC opened to a registered service. Multiplexed channels ride in `data` frames on
/// the control carrier with credit flow control; own-stream channels get a carrier of their own.
public final class DataChannel: @unchecked Sendable {
    public let id: UInt32
    public let service: String
    public let priority: Priority
    public let transport: TransportKind
    /// carried on a separate stream rather than multiplexed
    public let ownStream: Bool

    private weak var runner: SessionRunner?
    private let queue: DispatchQueue
    private let linkLock = NSLock()
    private var _link: LinkSpeed
    private var _onLink: (@Sendable (LinkSpeed) -> Void)?
    private var inbox: [Data] = []
    private var readWaiter: CheckedContinuation<Data?, Error>?
    private var sendWaiters: [CheckedContinuation<Void, Error>] = []
    private var ended = false
    private var endError: Error?
    private var stream: DataCarrier?
    private var streamReserved = false
    private var streamReading = false
    /// own-stream sends made before the PC's stream arrived
    private var pendingSends: [(Data, CheckedContinuation<Void, Error>)] = []

    init(id: UInt32, service: String, priority: Priority, transport: TransportKind, ownStream: Bool, runner: SessionRunner, link: LinkSpeed) {
        self.id = id; self.service = service; self.priority = priority; self.transport = transport
        self.ownStream = ownStream; self.runner = runner; queue = runner.hub.queue
        _link = link
    }

    // MARK: public

    /// The speed and class of the transport under this channel, current at the call.
    public var link: LinkSpeed { linkLock.lock(); defer { linkLock.unlock() }; return _link }
    public var linkBytesPerSecond: Double { link.bytesPerSecond }
    public var linkClass: BandwidthClass { link.bandwidthClass }

    /// Called (on the link's queue) when the transport's speed is re-measured while the channel is
    /// open. A move ends the channel instead (`moved`); the PC's reopened channel has the new figure.
    public var onLink: (@Sendable (LinkSpeed) -> Void)? {
        get { linkLock.lock(); defer { linkLock.unlock() }; return _onLink }
        set { linkLock.lock(); _onLink = newValue; linkLock.unlock() }
    }

    /// The next bytes from the PC; nil once the channel closed cleanly. Throws `moved` when the
    /// transport went away.
    public func receive() async throws -> Data? {
        try await withCheckedThrowingContinuation { c in queue.async { self.takeOrWait(c) } }
    }

    /// Returns once the bytes are queued (multiplexed, under the high-water mark) or handed to
    /// the stream; that is the back pressure.
    public func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in queue.async { self.sendOn(data, c) } }
    }

    /// Every received chunk until the channel closes.
    public var incoming: AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream(unfolding: { try await self.receive() })
    }

    public func close() {
        queue.async { self.closeLocal() }
    }

    // MARK: on the hub queue

    var hasStream: Bool { stream != nil || streamReserved }

    func reserveStream() { streamReserved = true }

    private func takeOrWait(_ c: CheckedContinuation<Data?, Error>) {
        if !inbox.isEmpty {
            let d = inbox.removeFirst()
            if !ownStream { runner?.consumed(id, d.count) }
            c.resume(returning: d)
            return
        }
        if ended {
            if let e = endError { c.resume(throwing: e) } else { c.resume(returning: nil) }
            return
        }
        guard readWaiter == nil else { c.resume(throwing: DataLinkError.concurrentReceive); return }
        readWaiter = c
        pullStream()
    }

    func deliver(_ d: Data) {
        if let w = readWaiter {
            readWaiter = nil
            if !ownStream { runner?.consumed(id, d.count) }
            w.resume(returning: d)
        } else {
            inbox.append(d)
        }
    }

    /// Own streams read only while a receive waits, so TCP pushes back on the PC.
    private func pullStream() {
        guard let s = stream, !streamReading, readWaiter != nil, !ended else { return }
        streamReading = true
        s.read { [weak self] d in
            guard let self = self else { return }
            self.streamReading = false
            if let d = d { self.deliver(d) } else { self.streamClosed() }
        }
    }

    func attach(_ s: DataCarrier, _ leftover: Data) {
        guard !ended else { s.close(); return }
        stream = s
        streamReserved = false
        if !leftover.isEmpty { deliver(leftover) }
        let sends = pendingSends
        pendingSends = []
        for (d, c) in sends { streamSend(d, c) }
        pullStream()
    }

    private func streamClosed() {
        // the PC closed the stream: that is the channel's close
        runner?.closeChannel(id)
        end(nil)
    }

    private func sendOn(_ d: Data, _ c: CheckedContinuation<Void, Error>) {
        if ended { c.resume(throwing: endError ?? DataLinkError.closed); return }
        if ownStream {
            if stream == nil { pendingSends.append((d, c)) } else { streamSend(d, c) }
            return
        }
        guard let r = runner else { c.resume(throwing: DataLinkError.moved); return }
        r.enqueue(id, d)
        if r.queued(id) > SessionRunner.highWater { sendWaiters.append(c) } else { c.resume() }
    }

    private func streamSend(_ d: Data, _ c: CheckedContinuation<Void, Error>) {
        stream?.send(d) { ok in ok ? c.resume() : c.resume(throwing: DataLinkError.moved) }
    }

    func wakeSenders() {
        let w = sendWaiters
        sendWaiters = []
        w.forEach { $0.resume() }
    }

    func reportSpeed(_ r: SpeedReport) {
        queue.async { self.runner?.reportSpeed(self.id, r) }
    }

    func linkChanged(_ l: LinkSpeed) {
        linkLock.lock()
        let changed = _link != l
        _link = l
        let f = ended || !changed ? nil : _onLink
        linkLock.unlock()
        f?(l)
    }

    private func closeLocal() {
        guard !ended else { return }
        runner?.closeChannel(id)
        end(DataLinkError.closed)
    }

    /// nil: closed cleanly by the PC (receive returns nil); else the error waiters get.
    func end(_ error: Error?) {
        guard !ended else { return }
        ended = true
        endError = error
        stream?.close()
        stream = nil
        if let w = readWaiter {
            readWaiter = nil
            if let e = error { w.resume(throwing: e) } else { w.resume(returning: nil) }
        }
        let sends = sendWaiters + pendingSends.map(\.1)
        sendWaiters = []; pendingSends = []
        sends.forEach { $0.resume(throwing: error ?? DataLinkError.closed) }
    }
}

/// The built-in `_speed` service: count 2500 ms from the first byte and report it ("up"), discard
/// whatever still arrives, then send for 2.5 s or until the PC closes; the PC reports that half
/// ("down") in its own `speed` frame. 5 s in all, on any transport (Bluetooth included).
enum SpeedTest {
    static let window: TimeInterval = 2.5
    static let block = Data(count: 64 * 1024)

    final class Meter: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes: UInt64 = 0
        private var first: TimeInterval?
        private var done = false
        private var waiter: CheckedContinuation<TimeInterval?, Never>?

        func add(_ n: Int) {
            lock.lock()
            bytes += UInt64(n)
            if first == nil { first = SessionRunner.now() }
            let w = waiter; waiter = nil
            let f = first
            lock.unlock()
            w?.resume(returning: f)
        }

        func finish() {
            lock.lock(); done = true
            let w = waiter; waiter = nil
            lock.unlock()
            w?.resume(returning: nil)
        }

        /// when the first byte came; nil if the channel ended before any
        func firstByte() async -> TimeInterval? {
            await withCheckedContinuation { c in
                lock.lock()
                if let f = first { lock.unlock(); c.resume(returning: f); return }
                if done { lock.unlock(); c.resume(returning: nil); return }
                waiter = c
                lock.unlock()
            }
        }

        var total: UInt64 { lock.lock(); defer { lock.unlock() }; return bytes }
    }

    static func run(_ ch: DataChannel) async {
        let meter = Meter()
        // keeps draining (discarded after the report) so the PC's last bytes never block the stream
        Task {
            while let d = try? await ch.receive() { meter.add(d.count) }
            meter.finish()
        }
        guard let first = await meter.firstByte() else { return }
        let left = first + window - SessionRunner.now()
        if left > 0 { try? await Task.sleep(nanoseconds: UInt64(left * 1e9)) }
        let ms = UInt64(((SessionRunner.now() - first) * 1000).rounded())
        ch.reportSpeed(SpeedReport(dir: "up", bytes: meter.total, ms: ms))
        let stop = SessionRunner.now() + window
        while SessionRunner.now() < stop {
            do { try await ch.send(block) } catch { return }
        }
    }
}
