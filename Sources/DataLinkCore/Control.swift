import Foundation

public struct ServiceSpec: Equatable, Sendable {
    public var name: String
    public var highBandwidth: Bool
    public init(name: String, highBandwidth: Bool) { self.name = name; self.highBandwidth = highBandwidth }
}

/// What the phone does with the PC's frames (sans-IO; `LinkHub` carries the bytes).
public enum SessionEvent: Equatable, Sendable {
    case up(Hello)
    /// open_ok was queued; `ownStream`: the data comes on a separate stream the PC opens next
    case opened(channel: UInt32, service: String, priority: Priority, ownStream: Bool)
    case peerClosed(channel: UInt32)
    case data(channel: UInt32, bytes: [UInt8])
    case speed(channel: UInt32, report: SpeedReport)
    /// the PC's speed figure for this transport (frame `link`)
    case link(LinkFigure)
    /// the PC asks for the Bluetooth link (frame `pair_bt`)
    case pairBluetooth(PairBluetoothRequest)
    case ended(reason: String, clean: Bool)
}

/// The phone's side of one control carrier: hello, keepalive answers, opens, closes, data and
/// credit. The PC picks the session id and the channel ids; the phone only answers.
public struct ControlSession {
    public enum State: Equatable, Sendable {
        case awaitingHello
        case up(session: UInt64)
        case ended
    }

    public struct Channel: Equatable, Sendable {
        public var service: String
        public var priority: Priority
        public var ownStream: Bool
    }

    public let transport: TransportKind
    public let phoneID: String
    public private(set) var state: State = .awaitingHello
    public private(set) var channels: [UInt32: Channel] = [:]
    public private(set) var mux: Mux
    private let lookup: (String) -> ServiceSpec?
    private let serviceNames: () -> [String]
    /// what the PC was last told (`hello_ack` or `services`)
    private var announced: [String]?
    /// the last `net` this session sent
    private var netSent: PhoneNet?

    public init(transport: TransportKind, phoneID: String, lookup: @escaping (String) -> ServiceSpec?, serviceNames: @escaping () -> [String]) {
        self.transport = transport
        self.phoneID = phoneID
        self.lookup = lookup
        self.serviceNames = serviceNames
        mux = Mux(maxFrame: transport.maxFrame)
    }

    public var session: UInt64? {
        if case .up(let s) = state { return s }
        return nil
    }

    public var isEnded: Bool { state == .ended }

    public mutating func receive(_ f: Frame) -> [SessionEvent] {
        if state == .ended { return [] }
        // answered in every state: the PC may ping before its hello lands
        if f.type == .ping { mux.pushControl(Frame(.pong, channel: f.channel, payload: f.payload)); return [] }
        if f.type == .bye {
            state = .ended
            return [.ended(reason: f.decode(Bye.self)?.reason ?? "bye", clean: true)]
        }
        guard case .up = state else {
            guard f.type == .hello else { return [] }
            guard let h = f.decode(Hello.self) else { return end("bad hello") }
            state = .up(session: h.session)
            let names = serviceNames()
            announced = names
            mux.pushControl(.json(.helloAck, HelloAck(phoneID: phoneID, services: names)))
            return [.up(h)]
        }
        switch f.type {
        case .open:
            return open(f)
        case .data:
            guard mux.has(f.channel), !f.payload.isEmpty else { return [] }
            return [.data(channel: f.channel, bytes: f.payload)]
        case .credit:
            guard f.payload.count == 4 else { return [] }
            mux.grant(f.channel, Int(f.payload.readBE(at: 0) as UInt32))
            return []
        case .close:
            guard channels.removeValue(forKey: f.channel) != nil else { return [] }
            mux.drop(f.channel)
            return [.peerClosed(channel: f.channel)]
        case .speed:
            guard let r = f.decode(SpeedReport.self) else { return [] }
            return [.speed(channel: f.channel, report: r)]
        case .link:
            guard let l = f.decode(LinkFigure.self) else { return [] }
            return [.link(l)]
        case .pairBluetooth:
            guard let r = f.decode(PairBluetoothRequest.self) else { return [] }
            return [.pairBluetooth(r)]
        case .hello, .helloAck, .pong, .openOk, .openErr, .ping, .bye, .services, .net, .pairBluetoothState:
            // a second hello or PC-only answers: nothing to do
            return []
        }
    }

    private mutating func open(_ f: Frame) -> [SessionEvent] {
        let ch = f.channel
        func refuse(_ code: OpenErrorCode, _ msg: String) -> [SessionEvent] {
            mux.pushControl(.json(.openErr, channel: ch, OpenError(code: code, msg: msg)))
            return []
        }
        guard let req = f.decode(OpenRequest.self) else { return refuse(.refused, "bad open") }
        guard ch & 1 == 1 else { return refuse(.refused, "channel ids from the PC are odd") }
        guard channels[ch] == nil else { return refuse(.busy, "channel \(ch) is open") }
        guard let spec = lookup(req.service) else { return refuse(.unknown, "no service \(req.service)") }
        if spec.highBandwidth && transport.bandwidthClass == .low {
            return refuse(.bandwidth, "\(req.service) needs wired or Wi-Fi")
        }
        let own = Self.ownStream(transport: transport, priority: req.priority, requested: req.stream)
        channels[ch] = Channel(service: req.service, priority: req.priority, ownStream: own)
        if !own { mux.open(ch, priority: req.priority) }
        mux.pushControl(Frame(.openOk, channel: ch))
        return [.opened(channel: ch, service: req.service, priority: req.priority, ownStream: own)]
    }

    /// Same rule on both ends: a separate stream only when asked, possible, and realtime or bulk.
    public static func ownStream(transport: TransportKind, priority: Priority, requested: Bool) -> Bool {
        requested && transport.extraStreams && priority != .interactive
    }

    /// The registered services changed: tell the PC with `services` once the session is up (before
    /// that, `hello_ack` carries the list). Nothing when the list is what the PC already has.
    public mutating func servicesChanged() {
        guard case .up = state else { return }
        let names = serviceNames()
        guard names != announced else { return }
        announced = names
        mux.pushControl(.json(.services, ServiceList(services: names)))
    }

    /// The phone's own interfaces: tell the PC with `net` once the session is up, and again on
    /// every change. Nothing when the PC already has this.
    public mutating func announceNet(_ n: PhoneNet) {
        guard case .up = state, n != netSent else { return }
        netSent = n
        mux.pushControl(.json(.net, n))
    }

    /// The answer to a Bluetooth request (frame `pair_bt_state`).
    public mutating func pairBluetoothState(_ s: PairBluetoothState) {
        guard case .up = state else { return }
        mux.pushControl(.json(.pairBluetoothState, s))
    }

    /// Data for a multiplexed channel.
    public mutating func send(_ ch: UInt32, _ bytes: [UInt8]) {
        guard channels[ch]?.ownStream == false else { return }
        mux.enqueue(ch, bytes)
    }

    /// The phone closes a channel: `close` after its queued data when multiplexed; an own-stream
    /// channel closes by closing its stream (the caller does that), so no frame.
    public mutating func close(_ ch: UInt32) {
        guard let c = channels.removeValue(forKey: ch) else { return }
        if !c.ownStream { mux.finish(ch) }
    }

    public mutating func consumed(_ ch: UInt32, _ n: Int) { mux.consumed(ch, n) }

    public mutating func speed(_ ch: UInt32, _ r: SpeedReport) {
        guard channels[ch] != nil else { return }
        mux.pushControl(.json(.speed, channel: ch, r))
    }

    /// Clean shutdown: `bye` is the last frame; the caller closes the carrier once it is out.
    public mutating func bye(_ reason: String) {
        guard state != .ended else { return }
        mux.pushControl(.json(.bye, Bye(reason: reason)))
        state = .ended
    }

    public mutating func next() -> Frame? { mux.next() }

    private mutating func end(_ why: String) -> [SessionEvent] {
        state = .ended
        return [.ended(reason: why, clean: false)]
    }
}

/// The phone's keepalive check. The PC pings every 2 s on every up transport; three pings that
/// never came mean the transport is gone. Any received byte counts, since a ping can sit behind
/// bulk data on a slow carrier. Times are monotonic seconds.
public struct KeepaliveWatch: Sendable {
    public let timeout: TimeInterval
    public private(set) var lastHeard: TimeInterval

    public init(now: TimeInterval, interval: TimeInterval = DataLinkWire.keepaliveInterval, missed: Int = DataLinkWire.missedPings) {
        // half an interval of slack for jitter on the third ping
        timeout = interval * Double(missed) + interval / 2
        lastHeard = now
    }

    public mutating func heard(_ now: TimeInterval) { lastHeard = max(lastHeard, now) }
    public var deadline: TimeInterval { lastHeard + timeout }
    public func expired(_ now: TimeInterval) -> Bool { now >= deadline }
}
