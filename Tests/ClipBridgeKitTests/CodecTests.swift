import Foundation
import Testing
@testable import ClipBridgeKit

@Suite struct CodecTests {
    func item(_ f: Frame) -> Data { FrameCodec.encode(f) }

    func expectCode(_ code: ErrorCode?, _ data: Data, sourceLocation: SourceLocation = #_sourceLocation) {
        let (_, e) = decodeCollecting(data)
        #expect(e?.code == code && e != nil, "got \(String(describing: e))", sourceLocation: sourceLocation)
    }

    @Test func descriptorRoundTripAndUTI() throws {
        let d = WinFormatDescriptor(kind: .registered, source: .ole, status: .ok, dflags: [.behavior], formatID: 0xC0D1,
                                    tymed: 4, aspect: 1, lindex: 0, name: "Preferred DropEffect")
        let back = try WinFormatDescriptor(decoding: d.encode())
        #expect(back == d)
        #expect(d.uti == "com.clipbridge.win.r.5072656665727265642044726f70456666656374.ole.a1.l0.t4")
        #expect(WinFormatDescriptor(kind: .privateFormat, formatID: 0x200).uti == "com.clipbridge.win.p.512")
        #expect(WinFormatDescriptor(kind: .gdiObject, formatID: 0x300).uti == "com.clipbridge.win.g.768")
        #expect(WinFormatDescriptor(kind: .display, formatID: 0x80).uti == "com.clipbridge.win.d.128")
        #expect(WinFormatDescriptor(kind: .standard, source: .ole, formatID: 1, tymed: 1, aspect: 4, lindex: -1).uti
                == "com.clipbridge.win.s.1.ole.a4.l-1.t1")
    }

    @Test func descriptorRejects() {
        let good = WinFormatDescriptor(kind: .standard, formatID: 13).encode()
        func mutate(_ i: Int, _ v: UInt8) -> Data { var d = good; d[i] = v; return d }
        for bad in [mutate(0, 0), mutate(0, 6), mutate(1, 0), mutate(1, 3), mutate(2, 4), mutate(3, 8),
                    mutate(11, 2), mutate(11, 3), Data(good.prefix(19)), good + Data(repeating: 0x41, count: 256),
                    good + Data([0xFF]), good + Data([0x41, 0x00])] {
            #expect(throws: ProtocolError.self) { try WinFormatDescriptor(decoding: bad) }
        }
        // Registered formats need a name.
        #expect(throws: ProtocolError.self) {
            try WinFormatDescriptor(decoding: WinFormatDescriptor(kind: .registered, formatID: 1).encode())
        }
        #expect((try? WinFormatDescriptor(decoding: good + Data(repeating: 0x41, count: 255))) != nil)
    }

    @Test func itemDescriptorMustMatchUTI() {
        let d = WinFormatDescriptor(kind: .standard, formatID: 13)
        expectCode(.badFrame, item(Frame(type: .item, uti: "com.clipbridge.win.s.14", desc: d.encode(), payload: Data([1]))))
        let failed = WinFormatDescriptor(kind: .standard, status: .unavailable, formatID: 13)
        // A failed entry with a payload decodes, but the bundle rules reject it (SEQUENCE, as in the C# codec).
        let withPayload = ClipRepresentation(uti: failed.uti, data: Data([1]), desc: failed.encode())
        #expect(decodeCollecting(item(.item(withPayload, index: 0, count: 1, last: true))).error == nil)
        var m = BundleManifest(items: [ClipItem([withPayload])])
        m.reps[0].payloadLength = 1
        var a = BundleAssembler()
        #expect(throws: ProtocolError(.sequence, "payload on failed entry")) { try a.consume(.manifest(m)) }
        // Encoders drop such payloads.
        #expect(BundleManifest(items: [ClipItem([withPayload])]).totalBytes == 0)
        #expect(decodeCollecting(item(Frame(type: .item, uti: failed.uti, desc: failed.encode()))).error == nil)
    }

    @Test func headerRules() {
        let ok = item(Frame(type: .item, uti: UTI.plainText, payload: Data("x".utf8)))
        func patch(_ d: Data, _ i: Int, _ v: UInt8) -> Data { var d = d; d[i] = v; return d }
        #expect(decodeCollecting(patch(item(.ack), 9, 1)).error == nil)   // index on ACK is tolerated
        expectCode(.badFrame, patch(item(.ack), 13, 1))          // uti_len on ACK
        expectCode(.badFrame, item(Frame(type: .ack, payload: Data([1]))))
        expectCode(.badFrame, item(Frame(type: .end, desc: Data(count: 20))))
        expectCode(.badFrame, item(Frame(type: .error, payload: Data([0]))))
        expectCode(.tooLarge, item(Frame.error(rawCode: 1, "")) .prefix(20) + Data([0, 0, 0, 0, 0, 0, 2, 3]))
        expectCode(.badFrame, item(Frame(type: .bundleManifest, payload: Data(count: 15))))
        expectCode(.badFrame, item(Frame(type: .item, uti: "has space", payload: Data())))
        expectCode(.badFrame, item(Frame(type: .item, uti: "caf\u{e9}", payload: Data())))
        expectCode(.badFrame, item(Frame(type: .item, uti: UTI.data, name: "a\\b", payload: Data())))
        expectCode(.badFrame, item(Frame(type: .item, uti: UTI.data, name: "a\u{0}b", payload: Data())))
        expectCode(.badFrame, patch(ok, 6, 0x80))
        expectCode(.badFrame, item(Frame(type: .hello, payload: Data([1, 3, 0, 0]) + Data(count: 32))))
        // Unknown feature bits are tolerated.
        #expect(decodeCollecting(item(Frame(type: .hello, payload: Data([1, 1, 0x80, 4]) + Data(count: 32)))).error == nil)
        expectCode(.badFrame, item(Frame(type: .statusReply, payload: Data([0xFF]))))
        #expect(decodeCollecting(ok).error == nil)
    }

    @Test func nameAndUTILimits() {
        let name255 = String(repeating: "n", count: 255)
        #expect(decodeCollecting(item(Frame(type: .item, uti: String(repeating: "u", count: 1024), name: name255))).error == nil)
        expectCode(.badFrame, item(Frame(type: .item, uti: UTI.data, name: name255 + "n")))
    }

    @Test func decoderStaysFailed() {
        var d = FrameDecoder()
        d.append(Vectors.data("bad_magic"))
        #expect(throws: ProtocolError.self) { try d.next() }
        d.append(item(.ack))
        #expect(throws: ProtocolError.self) { try d.next() }
        #expect(throws: ProtocolError.self) { try d.finish() }
    }

    @Test func headerOnlyLimitDoesNotAllocate() {
        // A header claiming 2^63 bytes is rejected as soon as 28 bytes are in.
        var h = [UInt8](item(Frame(type: .item, uti: UTI.data)))
        for i in 20..<28 { h[i] = 0x7F }
        var d = FrameDecoder()
        d.append(Data(h.prefix(28)))
        #expect(throws: ProtocolError(.tooLarge, "payload too large")) { try d.next() }
    }

    @Test func customLimits() {
        var l = FrameLimits()
        l.maxPayload = 4
        var d = FrameDecoder(limits: l)
        d.append(item(Frame(type: .item, uti: UTI.data, payload: Data(count: 5))))
        #expect(throws: ProtocolError.self) { try d.next() }
    }

    @Test func errorFrameMessageIsCutOnCharBoundary() throws {
        let msg = String(repeating: "a", count: 511) + "\u{e9}\u{e9}"
        let f = Frame.error(.internalError, msg)
        #expect(f.payload.count == 2 + 511)
        let back = try FrameDecoder.decodeAll(FrameCodec.encode(f))
        #expect(back[0].errorInfo?.message == String(repeating: "a", count: 511))
        let exact = Frame.error(.busy, String(repeating: "\u{e9}", count: 256))
        #expect(exact.payload.count == 514)
        #expect(throws: Never.self) { try FrameDecoder.decodeAll(FrameCodec.encode(exact)) }
    }

    @Test func helloRoundTrip() throws {
        let h = Hello(intent: .receive, role: Hello.rolePC, features: 1, tokenHash: Hello.hash(token: "t"))
        #expect(try Hello(decoding: h.encode()) == h)
        #expect(h.encode().count == 36)
    }

    @Test func manifestFlags() {
        let rich = ClipItem([ClipRepresentation(uti: UTI.html, data: Data("h".utf8)),
                             ClipRepresentation(uti: UTI.plainText, data: Data("t".utf8))])
        #expect(BundleManifest(items: [rich]).needsForeground)
        #expect(!BundleManifest(items: [rich]).hasWindowsEntries)
        let d = WinFormatDescriptor(kind: .standard, formatID: 13)
        let win = ClipItem([ClipRepresentation(uti: UTI.plainText, data: Data()),
                            ClipRepresentation(uti: d.uti, data: Data(), desc: d.encode())])
        #expect(!BundleManifest(items: [win]).needsForeground)
        #expect(BundleManifest(items: [win]).hasWindowsEntries)
        #expect(BundleManifest(items: [ClipItem([]), win]).itemCount == 1)
        #expect(BundleManifest(items: []).encode() == BundleManifest.empty.encode())
    }

    @Test func manifestLayoutRejects() {
        let m = BundleManifest(items: [ClipItem([ClipRepresentation(uti: UTI.plainText, data: Data("ab".utf8))])]).encode()
        func patch(_ i: Int, _ v: UInt8) -> Data { var d = m; d[i] = v; return d }
        for bad in [patch(7, 1), patch(5, 4), patch(15, 9), patch(18, 1), patch(19, 4),
                    m + Data([0]), Data(m.dropLast())] {
            #expect(throws: ProtocolError.self) { try BundleManifest(decoding: bad) }
        }
    }

    @Test func assemblerLimits() throws {
        func run(_ items: [ClipItem], limits: FrameLimits = .standard) -> ProtocolError? {
            var a = BundleAssembler(limits: limits)
            do { for f in BundleEncoder.frames(for: items) { try a.consume(f) } } catch { return error }
            return nil
        }
        let one = ClipRepresentation(uti: UTI.plainText, data: Data("x".utf8))
        #expect(run(Array(repeating: ClipItem([one]), count: 64)) == nil)
        #expect(run(Array(repeating: ClipItem([one]), count: 65))?.code == .tooLarge)
        let many = (0..<513).map { ClipRepresentation(uti: "com.example.t\($0)", data: Data()) }
        #expect(run([ClipItem(Array(many.prefix(512)))]) == nil)
        #expect(run([ClipItem(many)])?.code == .tooLarge)
        var l = FrameLimits()
        l.maxSession = 3
        #expect(run([ClipItem([ClipRepresentation(uti: UTI.data, data: Data(count: 4))])], limits: l)?.code == .tooLarge)
        #expect(throws: ProtocolError.self) { try BundleEncoder.check(Array(repeating: ClipItem([one]), count: 65)) }
    }

    @Test func assemblerSequenceRules() throws {
        let rep = ClipRepresentation(uti: UTI.plainText, data: Data("x".utf8))
        let frames = BundleEncoder.frames(for: [ClipItem([rep])])
        func run(_ fs: [Frame]) -> ErrorCode? {
            var a = BundleAssembler()
            do { for f in fs { try a.consume(f) } } catch { return error.code }
            return nil
        }
        #expect(run(frames) == nil)
        #expect(run([frames[0], frames[0]]) == .sequence)
        var noLast = frames[1]; noLast.flags = []
        #expect(run([frames[0], noLast, frames[2]]) == .sequence)
        var badCount = frames[1]; badCount.count = 5
        #expect(run([frames[0], badCount, frames[2]]) == nil)   // count is informational
        var afterLast = frames[1]; afterLast.flags = [.last]
        #expect(run([frames[0], frames[1], afterLast, frames[2]]) == .sequence)
        #expect(run([frames[0], frames[2]]) == .sequence)
        #expect(run([frames[0], .hello(Hello(intent: .send))]) == .sequence)
        #expect(run(frames + [.ack]) == .sequence)
    }

    @Test func statusReplyIgnoresUnknownKeys() throws {
        let json = #"{"mode":"wireless","pcName":"PC","protocol":2,"capabilities":["send"],"formats":true,"paired":true,"extra":{"a":1}}"#
        let s = try StatusReply.decode(Data(json.utf8))
        #expect(s == StatusReply(mode: .wireless, pcName: "PC", protocol: 2, capabilities: ["send"], formats: true, paired: true))
        let odd = try StatusReply.decode(Data(#"{"mode":"carrier-pigeon"}"#.utf8))
        #expect(odd.mode == nil)
        #expect(try StatusReply.decode(s.encoded()) == s)
        #expect(throws: ProtocolError.self) { try StatusReply.decode(Data("[1]".utf8)) }
    }

    @Test func blobRejects() {
        let d = WinFormatDescriptor(kind: .standard, formatID: 13).encode()
        let good = OpaqueBlob.wrap(desc: d, payload: Data([1, 2]))
        var badMagic = good; badMagic[3] = 0x31
        var longLen = good; longLen[5] = 0xFF
        for bad in [Data(), Data("CBW2".utf8), badMagic, longLen, OpaqueBlob.wrap(desc: Data(count: 20), payload: Data())] {
            #expect(throws: (any Error).self) { try OpaqueBlob.unwrap(bad) }
        }
        #expect((try? OpaqueBlob.unwrap(good))?.payload == Data([1, 2]))
    }

    @Test func sessionValidatorContexts() throws {
        let rep = ClipRepresentation(uti: UTI.plainText, data: Data("x".utf8))
        let bundle = BundleEncoder.frames(for: [ClipItem([rep])])
        try SessionValidator.validate(bundle, context: .bundleBody)
        #expect(throws: ProtocolError.self) { try SessionValidator.validate(bundle, context: .wiredStream) }
        #expect(throws: ProtocolError.self) { try SessionValidator.validate(Array(bundle.dropLast()), context: .bundleBody) }
        let hello = Frame.hello(Hello(intent: .send))
        try SessionValidator.validate([hello] + bundle, context: .wiredStream)
        try SessionValidator.validate([hello, bundle[0], .error(.timeout, "slow")], context: .wiredStream)
        #expect(throws: ProtocolError.self) { try SessionValidator.validate([hello, hello], context: .wiredStream) }
        #expect(throws: ProtocolError.self) {
            try SessionValidator.validate([hello, .error(.busy, ""), .ack], context: .wiredStream)
        }
        let recv = Frame.hello(Hello(intent: .receive))
        try SessionValidator.validate([recv, .ack], context: .wiredStream)
        #expect(throws: ProtocolError.self) { try SessionValidator.validate([recv] + bundle, context: .wiredStream) }
        #expect(throws: ProtocolError.self) { try SessionValidator.validate([.ack, .ack], context: .reply) }
    }
}
