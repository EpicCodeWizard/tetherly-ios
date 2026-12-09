import Foundation
import Testing
@testable import ClipBridgeKit

/// PC side of the wired protocol, built from the codec.
struct FakePC {
    enum Behavior: Sendable {
        /// SEND: read the bundle, reply ACK.
        case acceptSend
        /// RECEIVE: reply HELLO + this bundle, expect ACK.
        case serve([ClipItem])
        /// RECEIVE: reply these raw bytes (for example a vector), expect ACK.
        case serveRaw(Data)
        /// STATUS: reply this.
        case status(StatusReply)
        /// Reply ERROR right after the phone's HELLO.
        case error(ErrorCode, String)
        /// Read forever, never reply.
        case silent
        /// After HELLO, send half a frame and close.
        case truncate
    }

    struct Outcome: Sendable {
        var hello: Hello?
        var received: [ClipItem] = []
        var gotAck = false
        var frames: [Frame] = []
    }

    let stream: any ByteStream
    let behavior: Behavior

    private struct Reader {
        let stream: any ByteStream
        var decoder = FrameDecoder()
        mutating func frame() async throws -> Frame? {
            while true {
                if let f = try decoder.next() { return f }
                let d = try await stream.read(max: 65536)
                if d.isEmpty { return nil }
                decoder.append(d)
            }
        }
    }

    func run() async throws -> Outcome {
        var out = Outcome()
        var r = Reader(stream: stream)
        guard let first = try await r.frame() else { return out }
        out.frames.append(first)
        out.hello = try Hello(decoding: first.payload)
        switch behavior {
        case .acceptSend:
            var a = BundleAssembler()
            while let f = try await r.frame() {
                out.frames.append(f)
                if try a.consume(f) { break }
            }
            out.received = a.items
            try await stream.write(FrameCodec.encode(.ack))
        case .serve(let items):
            try await stream.write(FrameCodec.encode([.hello(Hello(intent: .receive, role: Hello.rolePC))]
                                                     + BundleEncoder.frames(for: items)))
            out.gotAck = try await r.frame()?.type == .ack
        case .serveRaw(let bytes):
            // Write in pieces so the phone's streaming decoder sees partial frames.
            var off = 0
            while off < bytes.count {
                let n = min(4093, bytes.count - off)
                try await stream.write(bytes.subdata(in: off..<(off + n)))
                off += n
            }
            out.gotAck = try await r.frame()?.type == .ack
        case .status(let s):
            if let f = try await r.frame() { out.frames.append(f) }
            try await stream.write(FrameCodec.encode(.statusReply(s.encoded())))
        case .error(let code, let msg):
            try await stream.write(FrameCodec.encode(.error(code, msg)))
        case .silent:
            while let f = try await r.frame() { out.frames.append(f) }
        case .truncate:
            let f = FrameCodec.encode(.hello(Hello(intent: .receive, role: Hello.rolePC)))
            try await stream.write(f.prefix(20))
        }
        await stream.close()
        return out
    }
}

enum Link: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case memory, posix
    var testDescription: String { rawValue }

    /// (phone end, PC end)
    func connect() async throws -> (any ByteStream, any ByteStream) {
        switch self {
        case .memory:
            let (a, b) = MemoryByteStream.pair()
            return (a, b)
        case .posix:
            let listener = try POSIXListener(port: 0)
            defer { listener.close() }
            async let phone = listener.accept(timeout: .seconds(2))
            let pc = try await POSIXSocketStream.connectLoopback(port: listener.port)
            return (try await phone, pc)
        }
    }
}

let quick = Timeouts(probe: .milliseconds(200), noProgress: .milliseconds(300), total: .seconds(3))

let sampleItems: [ClipItem] = {
    let d = WinFormatDescriptor(kind: .registered, formatID: 0xC0A1, name: "HTML Format")
    return [
        ClipItem([ClipRepresentation(uti: UTI.html, data: Data("<b>x</b>".utf8)),
                  ClipRepresentation(uti: UTI.plainText, data: Data("x".utf8)),
                  ClipRepresentation(uti: d.uti, data: Data("Version:0.9".utf8), desc: d.encode())]),
        ClipItem([ClipRepresentation(uti: "public.plain-text", name: "notes.txt", data: Data(count: 300_000), derived: true)]),
    ]
}()

@Suite struct WiredSessionTests {
    @Test(arguments: Link.allCases)
    func send(_ link: Link) async throws {
        let (phone, pc) = try await link.connect()
        async let outcome = FakePC(stream: pc, behavior: .acceptSend).run()
        let hash = Hello.hash(token: "tok")
        let r = try await WiredSession.send(sampleItems, over: phone, tokenHash: hash, timeouts: quick)
        let o = try await outcome
        #expect(r.items == 2)
        #expect(r.representations == 4)
        #expect(o.received == sampleItems)
        #expect(o.hello?.intent == .send)
        #expect(o.hello?.role == Hello.rolePhone)
        #expect(o.hello?.tokenHash == hash)
        try SessionValidator.validate(o.frames, context: .wiredStream)
    }

    @Test(arguments: Link.allCases)
    func sendEmpty(_ link: Link) async throws {
        let (phone, pc) = try await link.connect()
        async let outcome = FakePC(stream: pc, behavior: .acceptSend).run()
        let r = try await WiredSession.send([], over: phone, tokenHash: Hello.zeroHash, timeouts: quick)
        #expect(r.items == 0)
        #expect(try await outcome.received.isEmpty)
    }

    @Test(arguments: Link.allCases)
    func receive(_ link: Link) async throws {
        let (phone, pc) = try await link.connect()
        async let outcome = FakePC(stream: pc, behavior: .serve(sampleItems)).run()
        let seen = Box<BundleManifest?>(nil)
        let items = try await WiredSession.receive(over: phone, tokenHash: Hello.zeroHash, timeouts: quick) { m in
            seen.set(m)
        }
        #expect(items == sampleItems)
        #expect(seen.get()?.needsForeground == true)
        #expect(seen.get()?.hasWindowsEntries == true)
        #expect(try await outcome.gotAck)
    }

    /// The phone receives every PC-side vector over the wire and gets the vector's items.
    @Test(arguments: ["receive_pc_reply", "win_bundle_three_formats", "win_bundle_virtual_file",
                      "win_entry_unavailable", "win_behavior_formats"])
    func receiveVector(_ name: String) async throws {
        let data = Vectors.data(name)
        var a = BundleAssembler()
        for f in try FrameDecoder.decodeAll(data).dropFirst() { try a.consume(f) }
        let (phone, pc) = try await Link.posix.connect()
        async let outcome = FakePC(stream: pc, behavior: .serveRaw(data)).run()
        let items = try await WiredSession.receive(over: phone, tokenHash: Hello.zeroHash, timeouts: quick)
        #expect(items == a.items)
        #expect(try await outcome.gotAck)
    }

    @Test(arguments: Link.allCases)
    func status(_ link: Link) async throws {
        let (phone, pc) = try await link.connect()
        let reply = StatusReply(mode: .wired, pcName: "TEST-PC", capabilities: ["send", "receive"], formats: true)
        async let outcome = FakePC(stream: pc, behavior: .status(reply)).run()
        let s = try await WiredSession.status(over: phone, timeouts: quick)
        #expect(s == reply)
        let o = try await outcome
        #expect(o.hello?.intent == .status)
        #expect(o.frames.last?.type == .statusRequest)
    }

    @Test(arguments: Link.allCases)
    func pcErrors(_ link: Link) async throws {
        for (code, expected) in [(ErrorCode.busy, BridgeError.pcError(.busy, "busy")), (.auth, .auth)] {
            let (phone, pc) = try await link.connect()
            async let outcome = FakePC(stream: pc, behavior: .error(code, "busy")).run()
            await #expect(throws: expected) {
                _ = try await WiredSession.send(sampleItems, over: phone, tokenHash: Hello.zeroHash, timeouts: quick)
            }
            _ = try? await outcome
        }
        let (phone, pc) = try await link.connect()
        async let outcome = FakePC(stream: pc, behavior: .error(.empty, "empty")).run()
        #expect(try await WiredSession.receive(over: phone, tokenHash: Hello.zeroHash, timeouts: quick).isEmpty)
        _ = try? await outcome
    }

    @Test(arguments: Link.allCases)
    func silentPCTimesOut(_ link: Link) async throws {
        let (phone, pc) = try await link.connect()
        let pcTask = Task { try await FakePC(stream: pc, behavior: .silent).run() }
        let t0 = ContinuousClock.now
        await #expect(throws: BridgeError.timeout) {
            _ = try await WiredSession.status(over: phone, timeouts: quick)
        }
        let dt = t0.duration(to: .now)
        // 300 ms no-progress window; the upper bound is loose because the suite runs in parallel.
        #expect(dt >= .milliseconds(250) && dt < .seconds(4), "took \(dt)")
        await pc.close()
        _ = try? await pcTask.value
    }

    @Test func totalBudgetTimesOut() async throws {
        // The PC trickles a byte every 100 ms: always progress, but the total budget runs out.
        let (phone, pc) = MemoryByteStream.pair()
        let pcTask = Task {
            let bytes = FrameCodec.encode(.hello(Hello(intent: .receive, role: Hello.rolePC)))
            for b in bytes {
                try await Task.sleep(for: .milliseconds(100))
                try await pc.write(Data([b]))
            }
        }
        let t = Timeouts(probe: .milliseconds(100), noProgress: .milliseconds(500), total: .milliseconds(800))
        let t0 = ContinuousClock.now
        await #expect(throws: BridgeError.timeout) {
            _ = try await WiredSession.receive(over: phone, tokenHash: Hello.zeroHash, timeouts: t)
        }
        #expect(t0.duration(to: .now) < .seconds(2))
        pcTask.cancel()
    }

    @Test(arguments: Link.allCases)
    func truncatedStream(_ link: Link) async throws {
        let (phone, pc) = try await link.connect()
        async let outcome = FakePC(stream: pc, behavior: .truncate).run()
        do {
            _ = try await WiredSession.receive(over: phone, tokenHash: Hello.zeroHash, timeouts: quick)
            Issue.record("expected an error")
        } catch let e as BridgeError {
            guard case .protocolError(let p) = e else { Issue.record("got \(e)"); return }
            #expect(p.isTruncated)
            #expect(e.message == "Connection to the PC was lost")
        }
        _ = try? await outcome
    }

    @Test(arguments: Link.allCases)
    func closedWithoutReply(_ link: Link) async throws {
        let (phone, pc) = try await link.connect()
        await pc.close()
        await #expect(throws: BridgeError.self) {
            _ = try await WiredSession.status(over: phone, timeouts: quick)
        }
    }

    @Test(arguments: Link.allCases)
    func protocolViolationIsReportedToPC(_ link: Link) async throws {
        let (phone, pc) = try await link.connect()
        let pcTask = Task { () -> Frame? in
            var d = FrameDecoder()
            _ = try await pc.read(max: 65536)
            // An ITEM where the PC's HELLO belongs.
            try await pc.write(FrameCodec.encode(.ack))
            while true {
                let chunk = try await pc.read(max: 65536)
                if chunk.isEmpty { return nil }
                d.append(chunk)
                if let f = try d.next() { return f }
            }
        }
        await #expect(throws: BridgeError.protocolError(ProtocolError(.sequence, "expected PC HELLO"))) {
            _ = try await WiredSession.receive(over: phone, tokenHash: Hello.zeroHash, timeouts: quick)
        }
        let f = try await pcTask.value
        #expect(f?.errorInfo?.code == ErrorCode.sequence.rawValue)
    }

    @Test(arguments: Link.allCases)
    func cancellation(_ link: Link) async throws {
        let (phone, pc) = try await link.connect()
        let pcTask = Task { try await FakePC(stream: pc, behavior: .silent).run() }
        let slow = Timeouts(probe: .seconds(10), noProgress: .seconds(10), total: .seconds(30))
        let session = Task { try await WiredSession.receive(over: phone, tokenHash: Hello.zeroHash, timeouts: slow) }
        try await Task.sleep(for: .milliseconds(100))
        let t0 = ContinuousClock.now
        session.cancel()
        await #expect(throws: CancellationError.self) { _ = try await session.value }
        #expect(t0.duration(to: .now) < .seconds(1))
        await pc.close()
        _ = try? await pcTask.value
    }

    @Test func tooLargeIsRejectedBeforeSending() async throws {
        let (phone, pc) = MemoryByteStream.pair()
        let items = Array(repeating: ClipItem([ClipRepresentation(uti: UTI.plainText, data: Data("x".utf8))]), count: 65)
        do {
            _ = try await WiredSession.send(items, over: phone, tokenHash: Hello.zeroHash, timeouts: quick)
            Issue.record("expected an error")
        } catch let e as BridgeError {
            #expect(e.code == "too_large")
            #expect(e.message == "Clipboard is too large")
        }
        // The PC sees only an ERROR frame, then EOF.
        var all = Data()
        while true { let d = try await pc.read(max: 4096); if d.isEmpty { break }; all += d }
        let frames = try FrameDecoder.decodeAll(all)
        #expect(frames.map(\.type) == [.error])
    }

    @Test func acceptorTimesOutWithNoPC() async throws {
        let t0 = ContinuousClock.now
        await #expect(throws: BridgeError.noPC) {
            _ = try await POSIXLoopbackAcceptor().acceptOne(port: 47_941, timeout: .milliseconds(200))
        }
        let dt = t0.duration(to: .now)
        // Upper bound is loose: the suite runs many blocking socket tests in parallel.
        #expect(dt >= .milliseconds(150) && dt < .seconds(3), "took \(dt)")
    }

    @Test func acceptorAcceptsOne() async throws {
        let port: UInt16 = 47_942
        async let accepted = POSIXLoopbackAcceptor().acceptOne(port: port, timeout: .seconds(2))
        var pc: POSIXSocketStream?
        for _ in 0..<80 where pc == nil {
            pc = try? await POSIXSocketStream.connectLoopback(port: port)
            if pc == nil { try await Task.sleep(for: .milliseconds(25)) }
        }
        let phone = try await accepted
        let client = try #require(pc)
        try await client.write(Data("ping".utf8))
        #expect(try await phone.read(max: 16) == Data("ping".utf8))
        await phone.close()
        #expect(try await client.read(max: 16).isEmpty)
        await client.close()
    }

    @Test func bridgeErrorMessages() {
        let all: [BridgeError] = [.noPC, .timeout, .auth, .io("x"), .pcError(.busy, ""), .pcError(.empty, ""),
                                  .pcError(.internalError, ""), .protocolError(ProtocolError(.badFrame, "")),
                                  .protocolError(ProtocolError(nil, ""))]
        for e in all {
            #expect(!e.message.contains("\u{2014}") && !e.message.contains("\u{2013}") && !e.message.contains(" - "))
            #expect(e.message.first?.isUppercase == true)
        }
        #expect(BridgeError.noPC.message(mode: .wired) == "PC not reachable (wired)")
        #expect(BridgeError.noPC.code == "no_pc")
        #expect(BridgeError.pcError(.busy, "").code == "busy")
    }

    @Test func timeoutsBudget() {
        let t = Timeouts()
        #expect(t.totalBudget(forBytes: 0) == .seconds(5))
        #expect(t.totalBudget(forBytes: 1 << 20) == .seconds(5))
        #expect(t.totalBudget(forBytes: (1 << 20) + 1) == .seconds(6))
        #expect(t.totalBudget(forBytes: (9 << 20)) == .seconds(6))
        #expect(t.totalBudget(forBytes: (9 << 20) + 1) == .seconds(7))
    }

    @Test func timeoutsBudgetScalesWithLinkSpeed() {
        let t = Timeouts()
        // 5 s of slack plus twice the bytes' time at the link's speed
        #expect(t.totalBudget(forBytes: 10_000_000, bytesPerSecond: 1_000_000) == .seconds(25))
        #expect(t.totalBudget(forBytes: 100_000, bytesPerSecond: 20_000) == .seconds(15))
        #expect(t.totalBudget(forBytes: 0, bytesPerSecond: 20_000) == .seconds(5))
        #expect(t.totalBudget(forBytes: 9 << 20, bytesPerSecond: 0) == .seconds(6), "unknown speed: the old rule")
    }
}

/// Thread-safe box for values set from @Sendable callbacks.
final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ v: T) { value = v }
    func set(_ v: T) { lock.withLock { value = v } }
    func get() -> T { lock.withLock { value } }
}
