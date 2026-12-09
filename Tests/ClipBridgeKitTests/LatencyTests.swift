import Foundation
import Testing
@testable import ClipBridgeKit

/// Latency paths: raw receive, quiet send, no-poll lease, direct payload decode, zero-copy writes.
@Suite(.serialized) struct LatencyTests {
    let router = FakeRouting()
    let log = RunLog()

    func api() -> ControlAPI {
        ControlAPI(router: router, settings: { AppSettings() }, runLog: log, makeID: { "abc123" })
    }

    func bundle(_ items: [ClipItem]) -> ReceivedBundle {
        ReceivedBundle(mode: .wired, summary: BundleSummary(items: items), items: items, ms: 3)
    }

    func json(_ r: HTTPResponse) -> [String: Any] {
        guard case let .data(d) = r.body else { return [:] }
        return (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
    }

    // MARK: control API

    @Test func rawReceiveAnswersTheTextItself() async {
        router.receiveResult = .success(bundle([text("hi there")]))
        let a = api()
        let r = await a.handle(ControlRequest(method: "POST", path: "/receive", query: ["raw": "1"]))
        #expect(r.status == 200)
        #expect(r.body == .data(Data("hi there".utf8)))
        #expect(r.header("Content-Type") == "text/plain; charset=utf-8")
        #expect(r.header("X-ClipBridge-Status") == "ready")
        #expect(r.header("X-ClipBridge-Kind") == "text")
        #expect(await log.latest()?.status == "ready")
        // The item stays fetchable the old way.
        #expect(await a.handle(ControlRequest(method: "GET", path: "/receive/item/0")).body == .data(Data("hi there".utf8)))
    }

    @Test func rawReceiveImageAndURL() async {
        router.receiveResult = .success(bundle([ClipItem([ClipRepresentation(uti: UTI.png, data: Data([1, 2, 3]))])]))
        let img = await api().handle(ControlRequest(method: "POST", path: "/receive", query: ["raw": "1"]))
        #expect(img.header("Content-Type") == "image/png")
        #expect(img.body == .data(Data([1, 2, 3])))
        router.receiveResult = .success(bundle([ClipItem([ClipRepresentation(uti: UTI.url, data: Data("https://a.b/".utf8))])]))
        let url = await api().handle(ControlRequest(method: "POST", path: "/receive",
                                                    parts: [MultipartPart(name: "raw", filename: nil, contentType: nil,
                                                                          body: .data(Data("true".utf8)))]))
        #expect(url.header("X-ClipBridge-Kind") == "url")
        #expect(url.body == .data(Data("https://a.b/".utf8)))
    }

    @Test func rawReceiveFallsBackToJSON() async {
        // Several items, a file, HTML, or nothing: the usual JSON.
        let file = ClipItem([ClipRepresentation(uti: "com.adobe.pdf", name: "a.pdf", data: Data([9]))])
        let html = ClipItem([ClipRepresentation(uti: UTI.html, data: Data("<b>x</b>".utf8))])
        for items in [[text("a"), text("b")], [file], [html]] {
            router.receiveResult = .success(bundle(items))
            let r = await api().handle(ControlRequest(method: "POST", path: "/receive", query: ["raw": "1"]))
            #expect(r.header("Content-Type") == "application/json; charset=utf-8")
            #expect(json(r)["status"] as? String == "ready")
        }
        router.receiveResult = .success(bundle([]))
        let empty = await api().handle(ControlRequest(method: "POST", path: "/receive", query: ["raw": "1"]))
        #expect(json(empty)["status"] as? String == "empty")
        router.receiveResult = .failure(RouterError.unreachable(.wired))
        let err = await api().handle(ControlRequest(method: "POST", path: "/receive", query: ["raw": "1"]))
        #expect(json(err)["status"] as? String == "error")
    }

    @Test func receiveWithoutRawIsUnchanged() async {
        router.receiveResult = .success(bundle([text("hi")]))
        let r = await api().handle(ControlRequest(method: "POST", path: "/receive"))
        #expect(json(r)["status"] as? String == "ready")
        #expect(json(r)["count"] as? Int == 1)
    }

    @Test func quietSendIsEmptyOnSuccessOnly() async {
        let parts = [MultipartPart(name: "text", filename: nil, contentType: nil, body: .data(Data("x".utf8)))]
        let ok = await api().handle(ControlRequest(method: "POST", path: "/send", query: ["quiet": "1"], parts: parts))
        #expect(ok.status == 200)
        #expect(ok.body == .data(Data()))
        #expect(ok.header("X-ClipBridge-Status") == "sent")
        #expect(await log.latest()?.status == "sent")
        router.sendResult = .failure(RouterError.unreachable(.wired))
        let bad = await api().handle(ControlRequest(method: "POST", path: "/send", query: ["quiet": "1"], parts: parts))
        #expect(json(bad)["status"] as? String == "error")
        #expect(json(bad)["message"] as? String == "PC not reachable (wired)")
    }

    @Test func debugFlagIsReadableWithoutHop() async {
        let d = DebugLog(enabled: false)
        #expect(!d.isEnabled)
        await d.setEnabled(true)
        #expect(d.isEnabled)
        await d.setEnabled(false)
        #expect(!d.isEnabled)
    }

    // MARK: held link

    /// Fails the first `failures` accepts at once (a listener that dies while the app is suspended).
    final class FlakyAcceptor: WiredAcceptor, @unchecked Sendable {
        let inner = PipeAcceptor()
        private let lock = NSLock()
        private var failures: Int
        init(failures: Int) { self.failures = failures }
        func acceptOne(port: UInt16, timeout: Duration) async throws -> any ByteStream {
            let fail = lock.withLock { () -> Bool in
                if failures > 0 { failures -= 1; return true }
                return false
            }
            if fail { throw BridgeError.noPC }
            return try await inner.acceptOne(port: port, timeout: timeout)
        }
    }

    @Test func leaseCutsTheListenerBackOffShort() async throws {
        let acceptor = FlakyAcceptor(failures: 1)
        let hold = WiredHold(acceptor: acceptor, pairing: { nil })
        let received = KitErrors.Box<[[ClipItem]]>([])
        await hold.start()
        // The first listener failed at once: the loop now backs off for 1 s. A transfer must not wait that out.
        try await Task.sleep(for: .milliseconds(50))
        let t0 = ContinuousClock.now
        let link = WiredLink(acceptor: acceptor, pairing: { nil }, hold: hold)
        let probe = Task { try await link.probe(intent: .send, timeout: .milliseconds(500)) }
        let pcEnd = try await acceptor.inner.nextPC()
        let pc = Task { try await HoldPC(stream: pcEnd, grant: true, clipboard: [], received: received).run(handshake: true) }
        let ch = try #require(try await probe.value)
        #expect(t0.duration(to: .now) < .milliseconds(400), "took \(t0.duration(to: .now))")
        _ = try await ch.send([text("after back-off")])
        #expect(received.get() == [[text("after back-off")]])
        await hold.stop()
        _ = try? await pc.value
    }

    @Test func readyGivesTheHeldLinkWithoutWaiting() async throws {
        let acceptor = PipeAcceptor()
        let hold = WiredHold(acceptor: acceptor, pairing: { nil })
        let link = WiredLink(acceptor: acceptor, pairing: { nil }, hold: hold)
        #expect(await link.ready(intent: .send) == nil, "no link yet")
        let received = KitErrors.Box<[[ClipItem]]>([])
        await hold.start()
        let pcEnd = try await acceptor.nextPC()
        let pc = Task { try await HoldPC(stream: pcEnd, grant: true, clipboard: [], received: received).run(handshake: true) }
        await hold.waitForLink(timeout: .seconds(2))
        #expect(await hold.phase == .held)
        let router = BridgeRouter(wired: link, wireless: FakeLink(.wireless, clock: FakeClock(), .unreachable), cache: MemoryModeCache())
        for i in 0..<3 {
            let out = try await router.send([text("r\(i)")])
            #expect(out.mode == .wired)
        }
        #expect(received.get() == [[text("r0")], [text("r1")], [text("r2")]])
        #expect(acceptor.count == 1)
        await hold.stop()
        _ = try? await pc.value
    }

    @Test func waitForLinkReturnsAtTimeoutWithoutPC() async {
        let hold = WiredHold(acceptor: NeverAcceptor(), pairing: { nil })
        await hold.start()
        let t0 = ContinuousClock.now
        await hold.waitForLink(timeout: .milliseconds(100))
        let dt = t0.duration(to: .now)
        #expect(dt >= .milliseconds(90) && dt < .seconds(1), "took \(dt)")
        await hold.stop()
    }

    struct NeverAcceptor: WiredAcceptor {
        func acceptOne(port: UInt16, timeout: Duration) async throws -> any ByteStream {
            try await Task.sleep(for: timeout)
            throw BridgeError.noPC
        }
    }

    // MARK: codec

    @Test func largePayloadDecodesFromAnyChunking() throws {
        let payload = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let frames: [Frame] = [
            .item(ClipRepresentation(uti: UTI.png, name: nil, data: payload), index: 0, count: 1, last: false),
            .item(ClipRepresentation(uti: UTI.plainText, data: Data("tail".utf8)), index: 0, count: 1, last: true),
            .end(count: 1),
        ]
        let wire = FrameCodec.encode(frames)
        for chunk in [1_000, 4_093, 65_536, 70_000, wire.count] {
            var d = FrameDecoder()
            var out: [Frame] = []
            var off = 0
            while off < wire.count {
                let n = min(chunk, wire.count - off)
                d.append(wire.subdata(in: off..<(off + n)))
                off += n
                while let f = try d.next() { out.append(f) }
            }
            try d.finish()
            #expect(out == frames, "chunk \(chunk)")
        }
        // Cut inside the large payload: truncated.
        var cut = FrameDecoder()
        cut.append(wire.prefix(100_000))
        #expect(try cut.next() == nil)
        #expect(cut.bufferedByteCount == 100_000)
        #expect(throws: ProtocolError.self) { try cut.finish() }
    }

    @Test func encodeMatchesTheFieldByFieldLayout() {
        let f = Frame(type: .item, flags: [.last, .derived], index: 0x0102, count: 0x0304, uti: "public.png", name: "ü.png",
                      payload: Data([7, 8, 9]))
        var w = ByteWriter()
        w.bytes(FrameCodec.magic)
        w.u8(ClipBridgeProtocol.version); w.u8(FrameType.item.rawValue); w.u8(0x03); w.u8(0)
        w.u16(0x0102); w.u16(0x0304)
        w.u16(UInt16("public.png".utf8.count)); w.u16(UInt16("ü.png".utf8.count)); w.u16(0); w.u16(0)
        w.u64(3)
        w.bytes(Array("public.png".utf8)); w.bytes(Array("ü.png".utf8)); w.bytes([7, 8, 9])
        #expect(FrameCodec.encode(f) == w.data)
    }

    @Test func largeSendIsReassembledByThePC() async throws {
        let big = Data((0..<700_000).map { UInt8(truncatingIfNeeded: $0) })
        let items = [ClipItem([ClipRepresentation(uti: UTI.png, data: big)]), text("small")]
        let (phone, pc) = MemoryByteStream.pair()
        let pcTask = Task { try await FakePC(stream: pc, behavior: .acceptSend).run() }
        _ = try await WiredSession.send(items, over: phone, tokenHash: Hello.zeroHash)
        let out = try await pcTask.value
        #expect(out.received == items)
    }

    @Test func pipeHandsLargeChunksOverAndJoinsSmallOnes() async throws {
        let p = MemoryByteStream.Pipe()
        let big = Data(repeating: 1, count: 100_000)
        try p.write(Data([1])); try p.write(Data([2])); try p.write(big)
        #expect(try await p.read(max: 1 << 20) == Data([1, 2]))
        #expect(try await p.read(max: 40_000) == big.prefix(40_000))
        #expect(try await p.read(max: 1 << 20).count == 60_000)
        #expect(p.readAvailable(max: 10) == nil)
    }

    // MARK: HTTP

    @Test func bodyArrivingInPiecesIsPassedOn() throws {
        let body = String(repeating: "x", count: 50_000)
        let raw = Data(("POST /send HTTP/1.1\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: \(body.utf8.count + 5)\r\n\r\n").utf8)
        var reader = ControlRequestReader()
        #expect(try reader.feed(raw) == nil)
        let all = Data(("text=" + body).utf8)
        var got: ControlRequest?
        var off = 0
        while off < all.count {
            let n = min(7_001, all.count - off)
            got = try reader.feed(all.subdata(in: off..<(off + n)))
            off += n
        }
        let req = try #require(got)
        #expect(req.parts.first?.body == .data(Data(body.utf8)))
    }

    @Test func photoSizedPartStaysInMemory() throws {
        let boundary = "b0undary"
        let photo = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"p.png\"\r\nContent-Type: image/png\r\n\r\n".utf8)
        body.append(photo)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var p = try MultipartParser(boundary: boundary)
        var off = 0
        while off < body.count {
            let n = min(65_536, body.count - off)
            try p.feed(body.subdata(in: off..<(off + n)))
            off += n
        }
        let parts = try p.finish()
        #expect(parts.count == 1)
        #expect(parts[0].body == .data(photo))
    }
}
