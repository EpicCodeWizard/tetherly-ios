import Foundation
import Testing
@testable import LinkProbeCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@Suite struct WireEncodingTests {
    @Test func helloLineIsExact() {
        #expect(LinkMessage.hello(v: 1, role: "phone").line == "{\"role\":\"phone\",\"t\":\"hello\",\"v\":1}\n")
    }

    @Test func portsStayClearOfFilesSpeedTest() {
        #expect(LinkWire.port == 47130)
        #expect(LinkWire.diffPorts == ["udp": 47131, "tcp": 47132, "quic": 47133])
        // FilesFeature: SpeedTest 47100-47104, ReliableUDP 47105, beacon 47110, HolePunch signal 47120
        let files: Set<UInt16> = [47100, 47101, 47102, 47103, 47104, 47105, 47110, 47120]
        #expect(files.isDisjoint(with: Set(LinkWire.diffPorts.values).union([LinkWire.port])))
    }

    @Test func parsesPCMessages() {
        #expect(LinkMessage.parse("{\"t\":\"hello\",\"v\":2,\"role\":\"pc\"}") == .hello(v: 1, role: "pc"))
        #expect(LinkMessage.parse("{\"t\":\"run\",\"id\":3,\"set\":\"all\",\"secs\":60}") == .run(id: 3, set: "all", secs: 60))
        #expect(LinkMessage.parse("{\"t\":\"measure\",\"method\":\"udp\",\"secs\":5}") == .measure(method: "udp", set: nil, secs: 5))
        #expect(LinkMessage.parse("{\"t\":\"measure\",\"method\":\"webrtc\",\"set\":\"diff\",\"secs\":5}")
                == .measure(method: "webrtc", set: .diff, secs: 5))
        #expect(LinkMessage.parse("{\"t\":\"choose\",\"method\":\"tcp\",\"addr\":\"192.168.1.20:47001\"}")
                == .choose(method: "tcp", set: nil, addr: "192.168.1.20:47001"))
        #expect(LinkMessage.parse("not json") == nil)
        #expect(LinkMessage.parse("{\"x\":1}") == nil)
        if case .unknown(let t, _)? = LinkMessage.parse("{\"t\":\"later\",\"x\":1}") { #expect(t == "later") } else { Issue.record("unknown") }
    }

    @Test func resultAndDoneLines() {
        let r = ProbeResult(method: "udp", set: .same, dir: "out", ok: true, detail: "192.168.1.20:47002 <- udp4", iface: "en0 wifi")
        #expect(LinkMessage.result(r).line ==
                "{\"detail\":\"192.168.1.20:47002 <- udp4\",\"dir\":\"out\",\"if\":\"en0 wifi\",\"method\":\"udp\",\"ok\":true,\"set\":\"same\",\"status\":\"OK\",\"t\":\"result\"}\n")
        #expect(LinkMessage.done(id: 7).line == "{\"id\":7,\"t\":\"done\"}\n")
        #expect(LinkMessage.parse(LinkMessage.result(r).line) == .result(r))
    }

    @Test func blobDataKeepsTypes() {
        let text = "{\"t\":\"blob\",\"side\":\"pc\",\"data\":{\"same\":{\"t\":\"info\",\"from\":\"win\",\"ports\":{\"tcp\":47001},\"ips4\":[{\"a\":\"192.168.1.20\",\"mask\":\"255.255.255.0\"}],\"ok\":true,\"x\":null,\"f\":1.5}}}"
        guard case .blob(let side, let data)? = LinkMessage.parse(text) else { Issue.record("blob"); return }
        #expect(side == "pc")
        #expect(data["same"]?["ports"]?["tcp"]?.int == 47001)
        #expect(data["same"]?["ok"]?.bool == true)
        #expect(data["same"]?["x"] == .null)
        let any = data["same"]?.foundationObject() as? [String: Any]
        #expect((any?["ports"] as? [String: Int])?["tcp"] == 47001)
        #expect(((any?["ips4"] as? [[String: Any]])?.first?["a"] as? String) == "192.168.1.20")
        #expect(JSONValue.fromFoundation(["n": 3, "b": false, "s": "x"] as [String: Any]) == ["n": 3, "b": false, "s": "x"])
        // the phone's blob goes out as an object, not base64
        let out = LinkMessage.blob(side: "phone", data: ["same": ["t": "info"]]).line
        #expect(out == "{\"data\":{\"same\":{\"t\":\"info\"}},\"side\":\"phone\",\"t\":\"blob\"}\n")
    }

    @Test func metricsLine() {
        var m = LinkMetrics(method: "tcp", set: .same, ok: true, detail: "", reliable: true, secs: 5)
        m.sent = 10; m.sentBytes = 12000
        finishMetrics(&m, rtts: [2, 4, 3, 5], loadMs: 1000,
                      report: .report(method: "tcp", received: 9, reordered: 1, duplicated: 0, bytes: 10800, stallMaxMs: 12.5))
        #expect(m.received == 9 && m.lossPct == 10 && m.peerStallMaxMs == 12.5)
        #expect(m.rttP50Ms == 3 && m.rttP99Ms == 5)
        #expect(abs((m.throughputMbps ?? 0) - 0.0864) < 1e-9)
        let j = m.json
        #expect(j["t"]?.string == "metrics" && j["out"]?["received"]?.int == 9 && j["rtt"]?["p50_ms"]?.double == 3)
        #expect(j["in"]?["received"] == .null)
    }
}

@Suite struct FramingTests {
    @Test func lineBufferSplitsAcrossChunks() {
        var b = LineBuffer()
        #expect(b.push(Array("{\"a\":1}\r\n{\"b\"".utf8)) == ["{\"a\":1}"])
        #expect(b.push(Array(":2}\n\n".utf8)) == ["{\"b\":2}", ""])
        #expect(b.push(Array("tail".utf8)).isEmpty)
    }

    @Test func measureFramesRoundTrip() {
        let frames: [MeasureFrame] = [
            .echo(method: "udp", seq: 4, sendMs: 12.5), .echoReply(method: "udp", seq: 4, sendMs: 12.5),
            .summary(method: "quic", sent: 100, bytes: 120000),
            .report(method: "tcp6ll", received: 99, reordered: 2, duplicated: 1, bytes: 118800, stallMaxMs: 40),
        ]
        for f in frames { #expect(MeasureFrame.parse(f.text) == f) }
        let d = MeasureFrame.data(method: "udp-host", seq: 9, sendMs: 1.0, pad: 1200)
        #expect(d.text.utf8.count == 1200)
        #expect(MeasureFrame.parse(d.text) == d)
        #expect(MeasureFrame.isFrame("P2PM|x|1|2|") && !MeasureFrame.isFrame("P2P1|udp|win|PING|n|m"))
    }

    @Test func statsHelpers() {
        #expect(percentile([], 50) == nil)
        #expect(percentile([5, 1, 3, 2, 4], 50) == 3)
        #expect(percentile(Array(1...100).map(Double.init), 99) == 99)
        #expect(jitter([1, 3, 2]) == 1.5)
        var t = SeqTracker()
        for (s, at) in [(0, 0.0), (2, 10), (1, 15), (2, 100), (3, 101)] { t.add(seq: s, bytes: 100, atMs: at) }
        #expect(t.received == 4 && t.reordered == 1 && t.duplicated == 1 && t.bytes == 400 && t.maxGapMs == 85)
        #expect(cidrSubnet("192.168.1.37", "255.255.255.0") == "192.168.1.0/24")
        #expect(cidrSubnet("10.12.213.16", "255.255.252.0") == "10.12.212.0/22")
        #expect(cidrSubnet("x", "255.0.0.0") == "")
    }

    @Test func storedLinkPersists() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lp-\(UUID().uuidString)/link.json")
        let store = LinkStore(url: url)
        #expect(store.load() == nil)
        let l = sampleLink(method: "udp")
        try store.save(l)
        #expect(store.load() == l)
        store.clear()
        #expect(store.load() == nil)
    }
}

func sampleLink(method: String) -> StoredLink {
    StoredLink(method: method, set: .same, addr: "192.168.1.20:47002", peerAddresses: ["192.168.1.20"], peerPorts: ["udp": 47002],
               phonePorts: ["udp": 47002], pin: "ab", phoneToken: "p", peerToken: "w", peerHost: "PC",
               interface: "en0 wifi",
               network: NetworkIdentity(ssid: nil, ssidNote: "n", interfaceType: "wifi", interfaceName: "en0",
                                        localAddress: "192.168.1.37", subnet: "192.168.1.0/24"),
               chosenAt: Date(timeIntervalSince1970: 1_790_000_000))
}

// MARK: - loopback test of the coordination protocol

final class FakeBackend: ProbeBackend {
    var peer: JSONValue?
    var stopped = false
    func prepare(part: @escaping (JSONValue) -> Void, offer: @escaping (ProbeSet, String) -> Void) {
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            part(["same": ["t": "info", "from": "ios", "token": "aa"]])
            part(["diff": ["t": "info", "from": "ios", "token": "bb"]])
        }
    }
    func rtcAnswer(set: ProbeSet, sdp: String) {}
    func peerBlob(_ data: JSONValue) { peer = data }
    func run(id: Int, sets: [ProbeSet], secs: Int, emit: @escaping (ProbeResult) -> Void, done: @escaping () -> Void) {
        DispatchQueue.global().async {
            emit(ProbeResult(method: "udp", set: .same, dir: "out", ok: true, detail: "ok", iface: "en0 wifi"))
            emit(ProbeResult(method: "udp-srflx", set: .diff, dir: "out", ok: false, detail: "no PONG", iface: ""))
            done()
        }
    }
    func measure(method: String, set: ProbeSet?, secs: Int, done: @escaping (LinkMetrics) -> Void) {
        var m = LinkMetrics(method: method, set: set ?? .same, ok: true, detail: "", reliable: false, secs: Double(secs))
        m.sent = 100
        finishMetrics(&m, rtts: [3, 4], loadMs: 1000, report: .report(method: method, received: 98, reordered: 0, duplicated: 0, bytes: 1000, stallMaxMs: 0))
        done(m)
    }
    func link(method: String, set: ProbeSet?, addr: String?, metrics: LinkMetrics?) -> (StoredLink?, String) {
        guard method == "udp" else { return (nil, "method \(method) did not work") }
        var l = sampleLink(method: method); l.addr = addr ?? l.addr; l.metrics = metrics
        return (l, "")
    }
    func stop() { stopped = true }
}

/// A tiny blocking client standing in for the PC side over loopback.
final class TestClient {
    let fd: Int32
    var lb = LineBuffer()
    var pending: [String] = []
    init?(port: UInt16) {
        #if canImport(Darwin)
        fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        var a = sockaddr_in()
        #if canImport(Darwin)
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        a.sin_family = sa_family_t(AF_INET); a.sin_port = port.bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        if rc != 0 { close(fd); return nil }
    }
    func send(_ s: String) { let b = Array((s + "\n").utf8); _ = b.withUnsafeBytes { write(fd, $0.baseAddress, b.count) } }
    func next(timeout: Double = 5) -> JSONValue? {
        let end = Date().addingTimeInterval(timeout)
        while pending.isEmpty, Date() < end {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&p, 1, 100) <= 0 { continue }
            var buf = [UInt8](repeating: 0, count: 65536)
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0, errno == EINTR || errno == EAGAIN { continue }   // a signal is not the end of the stream
            if n <= 0 { break }
            pending += lb.push(Array(buf[0..<n]))
        }
        return pending.isEmpty ? nil : JSONValue.parse(pending.removeFirst())
    }
    /// Next message whose t is `t`, skipping others (results stream before done).
    func next(_ t: String, timeout: Double = 5) -> JSONValue? {
        while let v = next(timeout: timeout) { if v["t"]?.string == t { return v } }
        return nil
    }
    private var shutDone = false
    /// Idempotent: a second close of the same number could hit a socket another parallel test just opened.
    func shut() { if shutDone { return }; shutDone = true; close(fd) }
}

final class EventLog: @unchecked Sendable {
    private let lock = NSLock(); private var items: [SessionEvent] = []
    func add(_ e: SessionEvent) { lock.lock(); items.append(e); lock.unlock() }
    var all: [SessionEvent] { lock.lock(); defer { lock.unlock() }; return items }
}

@Suite(.serialized) struct LoopbackSessionTests {
    @Test func restartedListenerRebindsTheSamePortAtOnce() throws {
        let a = LineServer(port: 0)
        let port = try a.start()
        #expect(a.isListening)
        a.stop()
        #expect(!a.isListening)
        // the foreground restart binds the same fixed port right after stop
        let b = LineServer(port: port)
        #expect(try b.start() == port)
        defer { b.stop() }
        #expect(b.isListening)
        guard let pc = TestClient(port: port) else { Issue.record("connect after restart"); return }
        pc.shut()
    }

    @Test func fullExchangeStoresTheChosenLink() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lp-\(UUID().uuidString)/link.json")
        let backend = FakeBackend(), log = EventLog()
        let host = ProbeHost(port: 0, backend: backend, store: LinkStore(url: url)) { log.add($0) }
        let port = try host.start()
        defer { host.stop() }
        guard let pc = TestClient(port: port) else { Issue.record("connect"); return }
        defer { pc.shut() }

        pc.send("{\"t\":\"measure\",\"method\":\"udp\",\"secs\":5}")
        #expect(pc.next()?["t"]?.string == "error")          // hello first
        pc.send("{\"t\":\"hello\",\"v\":2,\"role\":\"pc\"}")
        let hello = pc.next("hello")
        #expect(hello?["role"]?.string == "phone" && hello?["v"]?.int == 2)
        // each set's details come on their own, the same-network ones first
        let blob = pc.next("blob")
        #expect(blob?["side"]?.string == "phone")
        #expect(blob?["data"]?["same"]?["token"]?.string == "aa" && blob?["data"]?["diff"] == nil)
        #expect(pc.next("blob")?["data"]?["diff"]?["from"]?.string == "ios")

        pc.send("{\"t\":\"blob\",\"side\":\"pc\",\"data\":{\"same\":{\"t\":\"info\",\"from\":\"win\"}}}")
        pc.send("{\"t\":\"clock\",\"pc_ms\":123}")
        let clock = pc.next("clock")
        #expect(clock?["pc_ms"]?.int == 123 && (clock?["phone_ms"]?.double ?? 0) > 1.7e12)
        #expect(backend.peer?["same"]?["from"]?.string == "win")

        pc.send("{\"t\":\"run\",\"id\":1,\"set\":\"all\",\"secs\":60}")
        let r1 = pc.next("result")
        #expect(r1?["method"]?.string == "udp" && r1?["ok"]?.bool == true && r1?["dir"]?.string == "out" && r1?["if"]?.string == "en0 wifi")
        let r2 = pc.next("result")
        #expect(r2?["set"]?.string == "diff" && r2?["ok"]?.bool == false)
        #expect(pc.next("done")?["id"]?.int == 1)

        pc.send("{\"t\":\"measure\",\"method\":\"udp\",\"secs\":5}")
        let m = pc.next("metrics")
        #expect(m?["method"]?.string == "udp" && m?["out"]?["received"]?.int == 98 && m?["out"]?["loss_pct"]?.double == 2)

        pc.send("{\"t\":\"choose\",\"method\":\"tcp\",\"addr\":\"x\"}")
        let nack = pc.next("ack")
        #expect(nack?["ok"]?.bool == false)
        pc.send("{\"t\":\"choose\",\"method\":\"udp\",\"addr\":\"192.168.1.20:47002\"}")
        let ack = pc.next("ack")
        #expect(ack?["of"]?.string == "choose" && ack?["ok"]?.bool == true)

        let stored = LinkStore(url: url).load()
        #expect(stored?.method == "udp" && stored?.addr == "192.168.1.20:47002" && stored?.metrics?.received == 98)
        #expect(log.all.contains { if case .chosen = $0 { return true }; return false })
        pc.shut()
        Thread.sleep(forTimeInterval: 0.5)
        #expect(!log.all.contains { if case .failed = $0 { return true }; return false })
    }

    @Test func noWorkingMethodEndsAsNetworkUnavailable() throws {
        let backend = FakeBackend(), log = EventLog()
        let host = ProbeHost(port: 0, backend: backend, store: nil) { log.add($0) }
        let port = try host.start()
        defer { host.stop() }
        guard let pc = TestClient(port: port) else { Issue.record("connect"); return }
        pc.send("{\"t\":\"hello\",\"v\":2,\"role\":\"pc\"}")
        _ = pc.next("blob")
        pc.send("{\"t\":\"choose\",\"method\":\"none\"}")
        #expect(pc.next("ack")?["ok"]?.bool == true)
        pc.shut()
        Thread.sleep(forTimeInterval: 0.3)
        #expect(log.all.contains { if case .noLink(let r) = $0 { return r == noWirelessLinkReason }; return false })
    }

    @Test func aConnectionThatSaysNothingIsNotAFailedRun() throws {
        let log = EventLog()
        let host = ProbeHost(port: 0, backend: FakeBackend(), store: nil) { log.add($0) }
        let port = try host.start()
        defer { host.stop() }
        guard let pc = TestClient(port: port) else { Issue.record("connect"); return }
        pc.shut()
        Thread.sleep(forTimeInterval: 0.5)
        #expect(!log.all.contains { if case .failed = $0 { return true }; return false })
    }

    @Test func aNewConnectionWaitsWhileASessionIsActiveUntilItSaysHello() throws {
        let log = EventLog()
        let host = ProbeHost(port: 0, backend: FakeBackend(), store: nil) { log.add($0) }
        let port = try host.start()
        defer { host.stop() }
        guard let pc = TestClient(port: port) else { Issue.record("connect"); return }
        defer { pc.shut() }
        pc.send("{\"t\":\"hello\",\"v\":2,\"role\":\"pc\"}")
        #expect(pc.next("blob")?["side"]?.string == "phone")

        // a second connection that has not said hello leaves the active session alone
        guard let other = TestClient(port: port) else { Issue.record("connect 2"); return }
        defer { other.shut() }
        other.send("{\"t\":\"clock\",\"pc_ms\":1}")
        Thread.sleep(forTimeInterval: 0.3)
        pc.send("{\"t\":\"clock\",\"pc_ms\":7}")
        #expect(pc.next("clock")?["pc_ms"]?.int == 7)

        // the PC starting again on it (a new carrier): it takes over
        other.send("{\"t\":\"hello\",\"v\":2,\"role\":\"pc\"}")
        #expect(other.next("hello")?["role"]?.string == "phone")
        #expect(other.next("blob")?["side"]?.string == "phone")
        #expect(pc.next(timeout: 1) == nil)
    }

    @Test func disconnectBeforeChoosingFails() throws {
        let log = EventLog()
        let host = ProbeHost(port: 0, backend: FakeBackend(), store: nil) { log.add($0) }
        let port = try host.start()
        defer { host.stop() }
        guard let pc = TestClient(port: port) else { Issue.record("connect"); return }
        pc.send("{\"t\":\"hello\",\"v\":3,\"role\":\"pc\"}")
        _ = pc.next("hello")
        #expect(pc.next("error")?["detail"]?.string?.contains("version 3") == true)
        pc.shut()
        Thread.sleep(forTimeInterval: 0.5)
        #expect(log.all.contains { if case .failed = $0 { return true }; return false })
    }
}
