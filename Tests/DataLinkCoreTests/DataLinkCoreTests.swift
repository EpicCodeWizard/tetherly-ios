import Foundation
import Testing
@testable import DataLinkCore

@Suite struct WireTests {
    @Test func preambleRoundTrip() {
        let p = Preamble(kind: .channel, token: [UInt8](repeating: 7, count: 32), session: 0x0102030405060708, channel: 9)
        let b = p.encoded()
        #expect(b.count == Preamble.size)
        #expect(Array(b[0..<4]) == Array("TDL1".utf8))
        #expect(Array(b[37..<45]) == [1, 2, 3, 4, 5, 6, 7, 8])
        #expect(Preamble.parse(b) == p)
    }

    @Test func preambleRejectsBadMagicAndKind() {
        var b = Preamble(kind: .control).encoded()
        b[0] = 0x58
        #expect(Preamble.parse(b) == nil)
        var k = Preamble(kind: .control).encoded()
        k[4] = 5
        #expect(Preamble.parse(k) == nil)
        #expect(Preamble.parse(Array(k.prefix(10))) == nil)
    }

    @Test func frameLayout() {
        let f = Frame(.data, channel: 3, payload: [0xAA, 0xBB])
        #expect(f.encoded() == [9, 0, 0, 0, 3, 0, 0, 0, 2, 0xAA, 0xBB])
    }

    @Test func decoderHandlesSplitsAndSkipsUnknownTypes() throws {
        var bytes = Frame(.ping, payload: [1, 2, 3, 4, 5, 6, 7, 8]).encoded()
        bytes += [200, 0, 0, 0, 0, 0, 0, 0, 1, 0xFF]          // unknown type 200
        bytes += Frame(.close, channel: 5).encoded()
        var d = FrameDecoder()
        var got: [Frame] = []
        for b in bytes { got += try d.push([b]) }
        #expect(got == [Frame(.ping, payload: [1, 2, 3, 4, 5, 6, 7, 8]), Frame(.close, channel: 5)])
        #expect(d.pending == 0)
    }

    @Test func decoderRejectsHugeLength() {
        var d = FrameDecoder()
        #expect(throws: FrameError.self) { try d.push([9, 0, 0, 0, 1, 0x7F, 0, 0, 0]) }
    }

    @Test func helloJSONUsesSnakeCase() throws {
        let f = Frame.json(.hello, Hello(pcID: "pc", transport: "wired", session: 1 << 60))
        let s = String(decoding: f.payload, as: UTF8.self)
        #expect(s.contains("\"pc_id\":\"pc\""))
        #expect(f.decode(Hello.self)?.session == 1 << 60)
    }

    @Test func openRequestUnknownPriorityIsInteractive() {
        let f = Frame(.open, channel: 1, payload: Array(#"{"service":"x","priority":"weird","stream":true}"#.utf8))
        #expect(f.decode(OpenRequest.self) == OpenRequest(service: "x", priority: .interactive, stream: true))
    }

    @Test func speedMbps() {
        #expect(SpeedReport(dir: "up", bytes: 25_000_000, ms: 2000).mbps == 100)
        #expect(SpeedReport(dir: "up", bytes: 5, ms: 0).mbps == 0)
    }
}

@Suite struct MuxTests {
    @Test func controlFirstThenPriorityOrder() {
        var m = Mux(maxFrame: 4)
        m.open(1, priority: .bulk)
        m.open(3, priority: .realtime)
        m.open(5, priority: .interactive)
        m.enqueue(1, [1]); m.enqueue(3, [3]); m.enqueue(5, [5])
        m.pushControl(Frame(.pong))
        #expect(m.next()?.type == .pong)
        #expect(m.next()?.channel == 3)
        #expect(m.next()?.channel == 5)
        #expect(m.next()?.channel == 1)
        #expect(m.next() == nil)
    }

    @Test func frameCapAndRoundRobin() {
        var m = Mux(maxFrame: 4)
        m.open(1, priority: .bulk); m.open(3, priority: .bulk)
        m.enqueue(1, [UInt8](repeating: 1, count: 10))
        m.enqueue(3, [UInt8](repeating: 3, count: 10))
        var fs: [Frame] = []
        for _ in 0..<4 { if let f = m.next() { fs.append(f) } }
        #expect(fs.map { $0.channel } == [1, 3, 1, 3])
        #expect(fs.allSatisfy { $0.payload.count == 4 })
    }

    @Test func creditLimitsSending() {
        var m = Mux(maxFrame: 100, initialWindow: 10)
        m.open(1, priority: .bulk)
        m.enqueue(1, [UInt8](repeating: 0, count: 25))
        #expect(m.next()?.payload.count == 10)
        #expect(m.next() == nil)
        m.grant(1, 7)
        #expect(m.next()?.payload.count == 7)
        #expect(m.next() == nil)
        #expect(m.queued(1) == 8)
    }

    @Test func closeGoesAfterQueuedData() {
        var m = Mux(maxFrame: 100)
        m.open(1, priority: .bulk)
        m.enqueue(1, [1, 2, 3])
        m.finish(1)
        m.enqueue(1, [4])   // after close: ignored
        #expect(m.next() == Frame(.data, channel: 1, payload: [1, 2, 3]))
        #expect(m.next() == Frame(.close, channel: 1))
        #expect(!m.has(1))
    }

    @Test func consumedGrantsInBatches() {
        var m = Mux(maxFrame: 100, initialWindow: 400)
        m.grantThreshold = 100
        m.open(1, priority: .bulk)
        m.consumed(1, 60)
        #expect(m.next() == nil)
        m.consumed(1, 50)
        #expect(m.next() == .credit(1, 110))
    }

    @Test func chunksSpanFrames() {
        var m = Mux(maxFrame: 5)
        m.open(1, priority: .bulk)
        m.enqueue(1, [1, 2, 3]); m.enqueue(1, [4, 5, 6, 7])
        #expect(m.next()?.payload == [1, 2, 3, 4, 5])
        #expect(m.next()?.payload == [6, 7])
    }
}

@Suite struct ControlTests {
    static let specs = ["files": ServiceSpec(name: "files", highBandwidth: false),
                        "camera": ServiceSpec(name: "camera", highBandwidth: true)]

    func session(_ t: TransportKind) -> ControlSession {
        var s = ControlSession(transport: t, phoneID: "phone", lookup: { Self.specs[$0] }, serviceNames: { Self.specs.keys.sorted() })
        _ = s.receive(.json(.hello, Hello(pcID: "pc", transport: t.rawValue, session: 42)))
        return s
    }

    func drain(_ s: inout ControlSession) -> [Frame] {
        var out: [Frame] = []
        while let f = s.next() { out.append(f) }
        return out
    }

    func open(_ s: inout ControlSession, _ ch: UInt32, _ svc: String, _ p: Priority = .bulk, stream: Bool = false) -> [SessionEvent] {
        s.receive(.json(.open, channel: ch, OpenRequest(service: svc, priority: p, stream: stream)))
    }

    @Test func helloAckListsServices() {
        var s = session(.wired)
        #expect(s.session == 42)
        let out = drain(&s)
        #expect(out.count == 1 && out[0].type == .helloAck)
        #expect(out[0].decode(HelloAck.self) == HelloAck(phoneID: "phone", services: ["camera", "files"]))
    }

    @Test func framesBeforeHelloAreIgnoredButPingIsAnswered() {
        var s = ControlSession(transport: .wired, phoneID: "p", lookup: { _ in nil }, serviceNames: { [] })
        #expect(s.receive(.json(.open, channel: 1, OpenRequest(service: "x", priority: .bulk, stream: false))).isEmpty)
        _ = s.receive(.u64(.ping, 77))
        #expect(drain(&s) == [.u64(.pong, 77)])
        #expect(s.state == .awaitingHello)
    }

    @Test func openRefusals() {
        var s = session(.bluetooth)
        _ = drain(&s)
        func code(_ f: Frame?) -> OpenErrorCode? { f?.decode(OpenError.self)?.code }
        #expect(open(&s, 1, "nope").isEmpty)
        #expect(code(s.next()) == .unknown)
        #expect(open(&s, 3, "camera").isEmpty)
        #expect(code(s.next()) == .bandwidth)
        #expect(open(&s, 2, "files").isEmpty)
        #expect(code(s.next()) == .refused)
        #expect(open(&s, 5, "files").count == 1)
        #expect(s.next() == Frame(.openOk, channel: 5))
        #expect(open(&s, 5, "files").isEmpty)
        #expect(code(s.next()) == .busy)
    }

    @Test func cameraIsFineOnWifi() {
        var s = session(.wifi)
        #expect(open(&s, 1, "camera", .realtime, stream: true) == [.opened(channel: 1, service: "camera", priority: .realtime, ownStream: true)])
    }

    @Test func ownStreamRule() {
        #expect(ControlSession.ownStream(transport: .wired, priority: .bulk, requested: true))
        #expect(ControlSession.ownStream(transport: .wifi, priority: .realtime, requested: true))
        #expect(!ControlSession.ownStream(transport: .wired, priority: .interactive, requested: true))
        #expect(!ControlSession.ownStream(transport: .bluetooth, priority: .bulk, requested: true))
        #expect(!ControlSession.ownStream(transport: .wired, priority: .bulk, requested: false))
    }

    @Test func dataCreditAndClose() {
        var s = session(.wired)
        _ = open(&s, 1, "files")
        _ = drain(&s)
        #expect(s.receive(Frame(.data, channel: 1, payload: [1, 2])) == [.data(channel: 1, bytes: [1, 2])])
        #expect(s.receive(Frame(.data, channel: 9, payload: [1])).isEmpty)
        s.send(1, [UInt8](repeating: 0, count: DataLinkWire.initialWindow + 5))
        let sent = drain(&s).reduce(0) { $0 + $1.payload.count }
        #expect(sent == DataLinkWire.initialWindow)
        _ = s.receive(.credit(1, 5))
        #expect(s.next()?.payload.count == 5)
        #expect(s.receive(Frame(.close, channel: 1)) == [.peerClosed(channel: 1)])
        #expect(s.channels.isEmpty)
    }

    @Test func byeBothWays() {
        var a = session(.wired)
        #expect(a.receive(.json(.bye, Bye(reason: "pc quit"))) == [.ended(reason: "pc quit", clean: true)])
        var b = session(.wired)
        _ = drain(&b)
        b.bye("app closed")
        #expect(b.next()?.decode(Bye.self)?.reason == "app closed")
        #expect(b.isEnded)
    }

    @Test func servicesFrameOnlyAfterHelloAndOnlyOnChange() {
        final class Names: @unchecked Sendable { var list = ["files"] }
        let names = Names()
        var s = ControlSession(transport: .wired, phoneID: "p", lookup: { _ in nil }, serviceNames: { names.list })
        names.list = ["files", "clipboard"]
        s.servicesChanged()
        #expect(s.next() == nil, "hello_ack carries the list before the session is up")
        _ = s.receive(.json(.hello, Hello(pcID: "pc", transport: "wired", session: 1)))
        #expect(s.next()?.decode(HelloAck.self)?.services == ["files", "clipboard"])
        s.servicesChanged()
        #expect(s.next() == nil, "nothing new")
        names.list = ["files"]
        s.servicesChanged()
        let f = s.next()
        #expect(f?.type == .services)
        #expect(f?.decode(ServiceList.self) == ServiceList(services: ["files"]))
    }

    @Test func linkFrameIsAnEvent() {
        var s = session(.wifi)
        let f = Frame(.link, payload: Array(#"{"bytes_per_sec":1250000,"measured":true}"#.utf8))
        #expect(s.receive(f) == [.link(LinkFigure(bytesPerSec: 1_250_000, measured: true))])
        #expect(FrameType.services.rawValue == 13 && FrameType.link.rawValue == 14)
    }

    @Test func netFrameOnlyAfterHelloAndOnlyOnChange() {
        var s = ControlSession(transport: .bluetooth, phoneID: "p", lookup: { _ in nil }, serviceNames: { [] })
        let n = PhoneNet(wifi: true, cellular: true, wired: false, bluetooth: true)
        s.announceNet(n)
        #expect(s.next() == nil, "nothing before hello")
        _ = s.receive(.json(.hello, Hello(pcID: "pc", transport: "bluetooth", session: 1)))
        #expect(s.next()?.type == .helloAck)
        s.announceNet(n)
        let f = s.next()
        #expect(f?.type == .net && f?.channel == 0)
        #expect(f?.decode(PhoneNet.self) == n)
        #expect(String(decoding: f?.payload ?? [], as: UTF8.self) == #"{"bluetooth":true,"cellular":true,"wifi":true,"wired":false}"#)
        s.announceNet(n)
        #expect(s.next() == nil, "no news")
        s.announceNet(PhoneNet(wifi: false, cellular: true, wired: false, bluetooth: true))
        #expect(s.next()?.decode(PhoneNet.self)?.wifi == false)
        #expect(FrameType.net.rawValue == 15)
        // a PC never sends it; one arriving is ignored
        #expect(s.receive(.json(.net, n)) == [])
    }

    @Test func netCarriesTheWifiSubnet() {
        let n = PhoneNet(wifi: true, cellular: false, wired: false, bluetooth: true, wifiNet: "192.168.1.0/24")
        let f = Frame.json(.net, n)
        #expect(String(decoding: f.payload, as: UTF8.self).contains(#""wifi_net":"#))
        #expect(f.decode(PhoneNet.self) == n)
        #expect(n != PhoneNet(wifi: true, cellular: false, wired: false, bluetooth: true, wifiNet: "10.0.0.0/24"), "another Wi-Fi is a change")
    }

    @Test func netDecodesMissingFieldsAsFalse() {
        let f = Frame(.net, payload: Array(#"{"wifi":true}"#.utf8))
        #expect(f.decode(PhoneNet.self) == PhoneNet(wifi: true))
    }

    @Test func badHelloEnds() {
        var s = ControlSession(transport: .wired, phoneID: "p", lookup: { _ in nil }, serviceNames: { [] })
        #expect(s.receive(Frame(.hello, payload: Array("{".utf8))) == [.ended(reason: "bad hello", clean: false)])
    }
}

@Suite struct KeepaliveTests {
    @Test func threeMissedPings() {
        var w = KeepaliveWatch(now: 100)
        #expect(!w.expired(106))
        #expect(w.expired(107))
        w.heard(105)
        #expect(!w.expired(111))
        #expect(w.expired(112))
    }
}

// MARK: - hub end to end over an in-memory carrier

final class FakeCarrier: DataCarrier, @unchecked Sendable {
    let kind: TransportKind
    private var q: DispatchQueue!
    private var incoming: [Data] = []
    private var pendingRead: ((Data?) -> Void)?
    private(set) var closed = false
    private var out = Data()

    init(_ kind: TransportKind) { self.kind = kind }

    func start(queue: DispatchQueue) { q = queue }

    func read(_ done: @escaping (Data?) -> Void) {
        if !incoming.isEmpty { done(incoming.removeFirst()) } else if closed { done(nil) } else { pendingRead = done }
    }

    func send(_ data: Data, done: @escaping (Bool) -> Void) {
        if closed { done(false); return }
        out.append(data)
        done(true)
    }

    func close() {
        guard !closed else { return }
        closed = true
        let r = pendingRead; pendingRead = nil
        r?(nil)
    }

    /// PC to phone (call from the test, after `hub.accept`)
    func feed(_ bytes: [UInt8], hub: LinkHub) {
        hub.queue.async {
            let d = Data(bytes)
            if let r = self.pendingRead { self.pendingRead = nil; r(d) } else { self.incoming.append(d) }
        }
    }

    func written(hub: LinkHub) -> Data { hub.queue.sync { out } }
    func isClosed(hub: LinkHub) -> Bool { hub.queue.sync { closed } }
}

/// Polls until `cond` holds (the hub works on its own queue).
func eventually(_ cond: () -> Bool) async -> Bool {
    for _ in 0..<500 {
        if cond() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return cond()
}

func frames(_ d: Data, skip: Int) -> [Frame] {
    var dec = FrameDecoder()
    return (try? dec.push([UInt8](d.dropFirst(skip)))) ?? []
}

@Suite struct HubTests {
    func hub() -> LinkHub {
        let h = LinkHub(phoneID: "phone")
        h.tokenCheck = { $0 == [UInt8](repeating: 9, count: 32) }
        h.register("echo", highBandwidth: false) { ch in
            while let d = try? await ch.receive() { try? await ch.send(d) }
        }
        h.register("camera", highBandwidth: true) { _ in }
        return h
    }

    func control(_ h: LinkHub, _ kind: TransportKind, token: [UInt8] = Preamble.zeroToken, session: UInt64 = 7) async -> FakeCarrier {
        let c = FakeCarrier(kind)
        h.accept(c)
        c.feed(Preamble(kind: .control, token: token).encoded() + Frame.json(.hello, Hello(pcID: "pc", transport: kind.rawValue, session: session)).encoded(), hub: h)
        return c
    }

    @Test func unlinkedFollowsSessionsOnAnyTransport() async {
        let h = hub()
        #expect(h.state.unlinked)
        // a carrier that has not said hello yet: coming up, not unlinked
        let c = FakeCarrier(.bluetooth)
        h.accept(c)
        #expect(await eventually { h.state.connecting == 1 })
        #expect(!h.state.unlinked)
        c.feed(Preamble(kind: .control).encoded() + Frame.json(.hello, Hello(pcID: "pc", transport: "bluetooth", session: 3)).encoded(), hub: h)
        #expect(await eventually { h.state.sessions == 1 && h.state.connecting == 0 })
        #expect(!h.state.unlinked)
        // the session goes: unlinked again
        h.queue.async { c.close() }
        #expect(await eventually { h.state.unlinked })
        // a refused Wi-Fi carrier does not count as coming up
        let w = FakeCarrier(.wifi)
        h.accept(w)
        w.feed(Preamble(kind: .control).encoded(), hub: h)
        #expect(await eventually { w.isClosed(hub: h) || h.state.unlinked })
        #expect(await eventually { h.state.unlinked })
    }

    @Test func helloOpenEcho() async {
        let h = hub()
        let c = await control(h, .wired)
        #expect(await eventually { c.written(hub: h).count > 1 })
        #expect(c.written(hub: h).first == PreambleAnswer.ok.rawValue)
        let ack = frames(c.written(hub: h), skip: 1).first?.decode(HelloAck.self)
        #expect(ack?.services == ["_speed", "camera", "echo"])
        #expect(await eventually { h.state.up == [.wired] && h.state.active == .wired })
        #expect(h.state.allowed == ["camera", "echo"])

        c.feed(Frame.json(.open, channel: 1, OpenRequest(service: "echo", priority: .interactive, stream: false)).encoded()
               + Frame(.data, channel: 1, payload: Array("hi".utf8)).encoded(), hub: h)
        #expect(await eventually { frames(c.written(hub: h), skip: 1).contains { $0.type == .data } })
        let fs = frames(c.written(hub: h), skip: 1)
        #expect(fs.contains(Frame(.openOk, channel: 1)))
        #expect(fs.contains(Frame(.data, channel: 1, payload: Array("hi".utf8))))

        c.feed(Frame.u64(.ping, 5).encoded(), hub: h)
        #expect(await eventually { frames(c.written(hub: h), skip: 1).contains(.u64(.pong, 5)) })

        c.feed(Frame.json(.bye, Bye(reason: "done")).encoded(), hub: h)
        #expect(await eventually { c.isClosed(hub: h) && h.state.up.isEmpty })
    }

    @Test func bluetoothGatesHighBandwidth() async {
        let h = hub()
        _ = await control(h, .bluetooth)
        #expect(await eventually { h.state.active == .bluetooth })
        #expect(h.state.allowed == ["echo"])
    }

    @Test func wifiNeedsToken() async {
        let h = hub()
        let bad = await control(h, .wifi)
        #expect(await eventually { bad.isClosed(hub: h) })
        #expect(bad.written(hub: h) == Data([PreambleAnswer.badToken.rawValue]))
        let good = await control(h, .wifi, token: [UInt8](repeating: 9, count: 32), session: 8)
        #expect(await eventually { h.state.up == [.wifi] })
        // a second wifi session (another probe method) lives next to the first
        _ = await control(h, .wifi, token: [UInt8](repeating: 9, count: 32), session: 9)
        #expect(await eventually { h.state.sessions == 2 })
        #expect(!good.isClosed(hub: h))
    }

    @Test func ownStreamChannel() async {
        let h = hub()
        let c = await control(h, .wired, session: 11)
        c.feed(Frame.json(.open, channel: 3, OpenRequest(service: "echo", priority: .bulk, stream: true)).encoded(), hub: h)
        #expect(await eventually { frames(c.written(hub: h), skip: 1).contains(Frame(.openOk, channel: 3)) })

        let unknown = FakeCarrier(.wired)
        h.accept(unknown)
        unknown.feed(Preamble(kind: .channel, session: 99, channel: 3).encoded(), hub: h)
        #expect(await eventually { unknown.written(hub: h) == Data([PreambleAnswer.unknownSession.rawValue]) })

        let s = FakeCarrier(.wired)
        h.accept(s)
        s.feed(Preamble(kind: .channel, session: 11, channel: 3).encoded() + Array("raw".utf8), hub: h)
        #expect(await eventually { s.written(hub: h) == Data([0]) + Data("raw".utf8) })

        let again = FakeCarrier(.wired)
        h.accept(again)
        again.feed(Preamble(kind: .channel, session: 11, channel: 3).encoded(), hub: h)
        #expect(await eventually { again.written(hub: h) == Data([PreambleAnswer.busy.rawValue]) })
    }

    @Test func sessionLossMovesChannels() async {
        let h = LinkHub(phoneID: "p")
        final class Box: @unchecked Sendable {
            private var e: Error?
            private let lock = NSLock()
            func set(_ x: Error) { lock.lock(); e = x; lock.unlock() }
            var error: Error? { lock.lock(); defer { lock.unlock() }; return e }
        }
        let box = Box()
        h.register("files", highBandwidth: false) { ch in
            do { _ = try await ch.receive() } catch { box.set(error) }
        }
        let c = await control(h, .wired)
        c.feed(Frame.json(.open, channel: 1, OpenRequest(service: "files", priority: .bulk, stream: false)).encoded(), hub: h)
        #expect(await eventually { frames(c.written(hub: h), skip: 1).contains(Frame(.openOk, channel: 1)) })
        h.queue.async { c.close() }
        #expect(await eventually { box.error as? DataLinkError == .moved })
        #expect(await eventually { h.state.up.isEmpty })
    }

    @Test func phoneNetGoesToEveryUpSessionAndEndsLostWifi() async {
        let h = hub()
        let bt = await control(h, .bluetooth, session: 21)
        let wifi = await control(h, .wifi, token: [UInt8](repeating: 9, count: 32), session: 22)
        #expect(await eventually { h.state.sessions == 2 })
        let both = PhoneNet(wifi: true, cellular: true, wired: false, bluetooth: true)
        h.setNet(both)
        let nets: (FakeCarrier) -> [PhoneNet] = { c in frames(c.written(hub: h), skip: 1).filter { $0.type == .net }.compactMap { $0.decode(PhoneNet.self) } }
        #expect(await eventually { nets(bt) == [both] && nets(wifi) == [both] })
        h.setNet(both)
        // a session that comes up later hears the current state right after hello_ack
        let wired = await control(h, .wired, session: 23)
        #expect(await eventually { nets(wired) == [both] })
        #expect(nets(bt) == [both], "the same report is not sent twice")
        // Wi-Fi off: the PC hears it over what still works, and the wifi session ends at once
        let off = PhoneNet(wifi: false, cellular: true, wired: false, bluetooth: true)
        h.setNet(off)
        #expect(await eventually { nets(bt) == [both, off] && nets(wired) == [both, off] })
        #expect(await eventually { wifi.isClosed(hub: h) && h.state.up == [.bluetooth, .wired] })
        #expect(nets(wifi) == [both])
        #expect(h.phoneNet == off)
    }

    @Test func registerAfterHelloSendsServices() async {
        let h = hub()
        let c = await control(h, .wired)
        #expect(await eventually { h.state.up == [.wired] })
        h.register("late", highBandwidth: false) { _ in }
        #expect(await eventually { frames(c.written(hub: h), skip: 1).contains { $0.type == .services } })
        let list = frames(c.written(hub: h), skip: 1).last { $0.type == .services }?.decode(ServiceList.self)
        #expect(list?.services == ["_speed", "camera", "echo", "late"])
        h.unregister("late")
        #expect(await eventually {
            frames(c.written(hub: h), skip: 1).last { $0.type == .services }?.decode(ServiceList.self)?.services == ["_speed", "camera", "echo"]
        })
    }

    @Test func channelSeesLinkFigure() async {
        let h = LinkHub(phoneID: "p")
        final class Seen: @unchecked Sendable {
            private let lock = NSLock()
            private var v: [LinkSpeed] = []
            var ch: DataChannel?
            func add(_ l: LinkSpeed) { lock.lock(); v.append(l); lock.unlock() }
            var all: [LinkSpeed] { lock.lock(); defer { lock.unlock() }; return v }
        }
        let seen = Seen()
        h.register("files", highBandwidth: false) { ch in
            ch.onLink = { seen.add($0) }
            seen.ch = ch
            seen.add(ch.link)
            _ = try? await ch.receive()
        }
        let c2 = await control(h, .bluetooth, session: 8)
        c2.feed(Frame.json(.open, channel: 1, OpenRequest(service: "files", priority: .bulk, stream: false)).encoded(), hub: h)
        #expect(await eventually { seen.all.count == 1 })
        #expect(seen.all[0] == LinkSpeed.classDefault(.bluetooth))
        #expect(seen.ch?.linkClass == .low)
        c2.feed(Frame.json(.link, LinkFigure(bytesPerSec: 30_000, measured: true)).encoded(), hub: h)
        #expect(await eventually { seen.all.count == 2 })
        #expect(seen.all[1] == LinkSpeed(bytesPerSecond: 30_000, bandwidthClass: .low, measured: true))
        #expect(seen.ch?.linkBytesPerSecond == 30_000)
        // the same figure again is no change
        c2.feed(Frame.json(.link, LinkFigure(bytesPerSec: 30_000, measured: true)).encoded(), hub: h)
        c2.feed(Frame.u64(.ping, 1).encoded(), hub: h)
        #expect(await eventually { frames(c2.written(hub: h), skip: 1).contains(.u64(.pong, 1)) })
        #expect(seen.all.count == 2)
    }

    @Test func speedTestReportsUp() async {
        let h = LinkHub(phoneID: "p")
        let c = await control(h, .wired)
        c.feed(Frame.json(.open, channel: 1, OpenRequest(service: "_speed", priority: .bulk, stream: false)).encoded()
               + Frame(.data, channel: 1, payload: [UInt8](repeating: 0, count: 1000)).encoded(), hub: h)
        #expect(await eventually { frames(c.written(hub: h), skip: 1).contains { $0.type == .data } }, "phone sends after its report")
        let fs = frames(c.written(hub: h), skip: 1)
        let r = fs.first { $0.type == .speed }?.decode(SpeedReport.self)
        #expect(r?.dir == "up" && r?.bytes == 1000 && (r?.ms ?? 0) >= 1900)
        c.feed(Frame.json(.speed, channel: 1, SpeedReport(dir: "down", bytes: 1_000_000, ms: 1000)).encoded(), hub: h)
        #expect(await eventually { h.state.speeds[.wired] != nil })
    }
}

@Suite struct PinnedDetailTests {
    @Test func creditPerDeliveryByDefault() {
        var m = Mux(maxFrame: 100)
        m.open(1, priority: .bulk)
        m.consumed(1, 3)
        #expect(m.next() == .credit(1, 3))
    }

    @Test func ownStreamCloseSendsNoFrame() {
        var s = ControlSession(transport: .wired, phoneID: "p", lookup: { ServiceSpec(name: $0, highBandwidth: false) }, serviceNames: { [] })
        _ = s.receive(.json(.hello, Hello(pcID: "pc", transport: "wired", session: 1)))
        _ = s.receive(.json(.open, channel: 1, OpenRequest(service: "x", priority: .bulk, stream: true)))
        while s.next() != nil {}
        s.close(1)
        #expect(s.next() == nil)
        #expect(s.channels.isEmpty)
    }
}

@Suite struct PairBluetoothTests {
    @Test func requestFromThePCDecodesAndReachesTheApp() {
        var s = ControlSession(transport: .wired, phoneID: "p", lookup: { _ in nil }, serviceNames: { [] })
        _ = s.receive(.json(.hello, Hello(pcID: "pc", transport: "wired", session: 1)))
        while s.next() != nil {}
        // the PC's bytes (serde): snake_case keys, no code when it only asks to reconnect
        let pair = Frame(.pairBluetooth, payload: Array(#"{"seq":7,"pair":true,"token":"0123456789abcdef0123456789abcdef","pc_name":"DESK"}"#.utf8))
        #expect(s.receive(pair) == [.pairBluetooth(PairBluetoothRequest(seq: 7, pair: true, token: "0123456789abcdef0123456789abcdef", pcName: "DESK"))])
        let plain = Frame(.pairBluetooth, payload: Array(#"{"seq":8,"pair":false}"#.utf8))
        #expect(s.receive(plain) == [.pairBluetooth(PairBluetoothRequest(seq: 8))])
        #expect(Frame(.pairBluetooth).encoded()[0] == 16)
    }

    @Test func answersGoOutAsFrame17() {
        var s = ControlSession(transport: .wifi, phoneID: "p", lookup: { _ in nil }, serviceNames: { [] })
        s.pairBluetoothState(PairBluetoothState(seq: 1, state: .connecting))
        #expect(s.next() == nil)   // not before hello
        _ = s.receive(.json(.hello, Hello(pcID: "pc", transport: "wifi", session: 1)))
        while s.next() != nil {}
        s.pairBluetoothState(PairBluetoothState(seq: 3, state: .bluetoothOffPrompted))
        let f = s.next()
        #expect(f?.type == .pairBluetoothState)
        #expect(f.map { String(decoding: $0.payload, as: UTF8.self) } == #"{"seq":3,"state":"bluetooth_off_prompted"}"#)
        s.pairBluetoothState(PairBluetoothState(seq: 3, state: .failed, reason: "no"))
        #expect(s.next()?.decode(PairBluetoothState.self) == PairBluetoothState(seq: 3, state: .failed, reason: "no"))
    }
}
