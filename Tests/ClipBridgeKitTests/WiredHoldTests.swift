import Foundation
import Testing
@testable import ClipBridgeKit

/// Every accept succeeds at once (the PC probes every 25 ms); the test plays the PC on the other end.
final class PipeAcceptor: WiredAcceptor, @unchecked Sendable {
    private let lock = NSLock()
    private var pcEnds: [MemoryByteStream] = []
    private(set) var accepts = 0

    func acceptOne(port: UInt16, timeout: Duration) async throws -> any ByteStream {
        let (phone, pc) = MemoryByteStream.pair()
        lock.withLock { pcEnds.append(pc); accepts += 1 }
        return phone
    }

    /// The PC end of the next accepted connection.
    func nextPC() async throws -> MemoryByteStream {
        for _ in 0..<2000 {
            if let s = lock.withLock({ pcEnds.isEmpty ? nil : pcEnds.removeFirst() }) { return s }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw BridgeError.noPC
    }

    var count: Int { lock.withLock { accepts } }
}

/// PC side of a connection: the hold handshake, then sessions until the phone closes.
struct HoldPC {
    let stream: MemoryByteStream
    let grant: Bool
    let clipboard: [ClipItem]
    let received: KitErrors.Box<[[ClipItem]]>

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

    /// Returns the hello features of the first session.
    func run(handshake: Bool) async throws -> UInt16 {
        var r = Reader(stream: stream)
        var firstFeatures: UInt16 = 0
        var first = true
        while let f = try await r.frame() {
            let hello = try Hello(decoding: f.payload)
            if first { firstFeatures = hello.features }
            switch hello.intent {
            case .status:
                _ = try await r.frame()
                var caps = ["send", "receive", "status"]
                if grant && hello.features & Hello.featureHold != 0 { caps.append(ClipBridgeProtocol.capabilityHold) }
                try await stream.write(FrameCodec.encode(.statusReply(StatusReply(mode: .wired, pcName: "PC", capabilities: caps).encoded())))
                if first && handshake && !grant { await stream.close(); return firstFeatures }
            case .send:
                var a = BundleAssembler()
                while let f = try await r.frame() { if try a.consume(f) { break } }
                received.set(received.get() + [a.items])
                try await stream.write(FrameCodec.encode(.ack))
            case .receive:
                try await stream.write(FrameCodec.encode([.hello(Hello(intent: .receive, role: Hello.rolePC))]
                                                         + BundleEncoder.frames(for: clipboard)))
                _ = try await r.frame()
            }
            first = false
            if !handshake { await stream.close(); return firstFeatures }
        }
        return firstFeatures
    }
}

private func text(_ s: String) -> [ClipItem] {
    [ClipItem([ClipRepresentation(uti: "public.utf8-plain-text", data: Data(s.utf8))])]
}

private func waitFor(_ what: String, _ f: () async -> Bool) async throws {
    for _ in 0..<2000 {
        if await f() { return }
        try await Task.sleep(for: .milliseconds(1))
    }
    Issue.record("timed out waiting for \(what)")
}

@Suite(.serialized) struct WiredHoldTests {
    @Test func heldLinkCarriesEverySession() async throws {
        let acceptor = PipeAcceptor()
        let hold = WiredHold(acceptor: acceptor, pairing: { nil })
        let received = KitErrors.Box<[[ClipItem]]>([])
        await hold.start()
        let pcEnd = try await acceptor.nextPC()
        let pc = Task { try await HoldPC(stream: pcEnd, grant: true, clipboard: text("from pc"), received: received).run(handshake: true) }
        try await waitFor("held") { await hold.phase == .held }

        let link = WiredLink(acceptor: acceptor, pairing: { nil }, hold: hold)
        for i in 0..<3 {
            let ch = try #require(try await link.probe(intent: .send, timeout: .milliseconds(500)))
            _ = try await ch.send(text("hello \(i)"))
            await ch.close()
        }
        let ch = try #require(try await link.probe(intent: .receive, timeout: .milliseconds(500)))
        let (_, items, declined) = try await ch.receive { _ in true }
        #expect(!declined)
        #expect(items == text("from pc"))
        let st = try #require(try await link.probe(intent: .status, timeout: .milliseconds(500)))
        #expect(try await st.status().pcName == "PC")
        #expect(received.get() == [text("hello 0"), text("hello 1"), text("hello 2")])
        #expect(acceptor.count == 1, "one connection for every session")

        // The PC goes away (restart, cable): the phone listens again and the next PC connection is held.
        await pcEnd.close()
        let pcEnd2 = try await acceptor.nextPC()
        let pc2 = Task { try await HoldPC(stream: pcEnd2, grant: true, clipboard: [], received: received).run(handshake: true) }
        try await waitFor("held again") {
            let (n, p) = (await hold.linksHeld, await hold.phase)
            return n == 2 && p == .held
        }
        let ch2 = try #require(try await link.probe(intent: .send, timeout: .milliseconds(500)))
        _ = try await ch2.send(text("after"))
        #expect(received.get().last == text("after"))

        await hold.stop()
        #expect(await hold.phase == .off)
        let features = try await pc.value
        #expect(features & Hello.featureHold != 0)
        _ = try await pc2.value
    }

    @Test func olderPCGetsOneConnectionPerSession() async throws {
        let acceptor = PipeAcceptor()
        let hold = WiredHold(acceptor: acceptor, pairing: { nil })
        let received = KitErrors.Box<[[ClipItem]]>([])
        await hold.start()
        let first = try await acceptor.nextPC()
        _ = try await HoldPC(stream: first, grant: false, clipboard: [], received: received).run(handshake: true)
        try await waitFor("legacy") { await hold.phase == .legacy }

        // The transfer falls back to its own listener and connection.
        let link = WiredLink(acceptor: acceptor, pairing: { nil }, hold: hold)
        let probe = Task { try await link.probe(intent: .send, timeout: .milliseconds(500)) }
        let pcEnd = try await acceptor.nextPC()
        let pc = Task { try await HoldPC(stream: pcEnd, grant: false, clipboard: [], received: received).run(handshake: false) }
        let ch = try #require(try await probe.value)
        _ = try await ch.send(text("legacy"))
        await ch.close()
        let features = try await pc.value
        #expect(features & Hello.featureHold == 0, "a transfer HELLO never asks for the hold")
        #expect(received.get() == [text("legacy")])
        #expect(await hold.linksHeld == 0)
        await hold.stop()
    }

    @Test func noHoldBehavesAsBefore() async throws {
        let acceptor = PipeAcceptor()
        let received = KitErrors.Box<[[ClipItem]]>([])
        let link = WiredLink(acceptor: acceptor, pairing: { nil })
        let probe = Task { try await link.probe(intent: .send, timeout: .milliseconds(500)) }
        let pcEnd = try await acceptor.nextPC()
        let pc = Task { try await HoldPC(stream: pcEnd, grant: true, clipboard: [], received: received).run(handshake: false) }
        let ch = try #require(try await probe.value)
        _ = try await ch.send(text("plain"))
        _ = try await pc.value
        #expect(received.get() == [text("plain")])
    }
}
