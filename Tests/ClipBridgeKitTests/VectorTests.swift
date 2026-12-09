import Foundation
import Testing
@testable import ClipBridgeKit

@Suite struct VectorTests {
    @Test func manifestBasics() {
        #expect(Vectors.manifest.protocolVersion == Int(ClipBridgeProtocol.version))
        #expect(Vectors.manifest.headerSize == FrameCodec.headerSize)
        #expect(Vectors.all.count == 49)
        #expect(Vectors.okNames.count == 28)
        #expect(Vectors.badNames.count == 21)
    }

    @Test(arguments: Vectors.names)
    func fileMatchesManifest(_ name: String) {
        let v = Vectors.vector(name), d = Vectors.data(name)
        #expect(d.count == v.size)
        #expect(sha(d) == v.sha256)
    }

    @Test(arguments: Vectors.okNames)
    func validVectorDecodesAndReencodes(_ name: String) throws {
        let v = Vectors.vector(name), data = Vectors.data(name)
        let frames = try FrameDecoder.decodeAll(data)
        let expected = try #require(v.frames)
        try #require(frames.count == expected.count)
        for (f, e) in zip(frames, expected) { compare(f, e) }
        #expect(FrameCodec.encode(frames) == data, "re-encode differs")
        for f in frames { #expect(FrameCodec.encode(f).count == FrameCodec.headerSize + f.uti.utf8.count
                                  + (f.name ?? "").utf8.count + f.desc.count + f.payload.count) }
    }

    @Test(arguments: Vectors.okNames)
    func sessionExpectation(_ name: String) throws {
        let v = Vectors.vector(name)
        let frames = try FrameDecoder.decodeAll(Vectors.data(name))
        let ctx = SessionValidator.context(for: frames)
        let expected = v.expect.session ?? "ok"
        do {
            try SessionValidator.validate(frames, context: ctx)
            #expect(expected == "ok", "validator accepted a \(expected) vector")
        } catch {
            #expect(error.code == Vectors.errorCodes[expected] ?? nil, "got \(error)")
            #expect(expected != "ok", "validator rejected: \(error.message)")
        }
    }

    /// Valid bundles rebuilt from their decoded items with BundleEncoder give the same bytes.
    @Test(arguments: Vectors.okNames)
    func bundleEncoderReproducesVector(_ name: String) throws {
        let data = Vectors.data(name)
        let frames = try FrameDecoder.decodeAll(data)
        guard let rebuilt = try rebuildFromSemantics(frames) else { return }
        #expect(rebuilt == data)
    }

    @Test(arguments: Vectors.badNames)
    func invalidVectorFailsAtFrame(_ name: String) throws {
        let v = Vectors.vector(name)
        let expectedCode = try #require(Vectors.errorCodes[v.expect.error ?? ""])
        let data = Vectors.data(name)
        for chunks in [nil, [1], [7, 3], [29]] as [[Int]?] {
            let (frames, error) = decodeCollecting(data, chunks: chunks)
            let e = try #require(error, "no error for \(name)")
            #expect(e.code == expectedCode, "\(name): got \(e)")
            #expect(frames.count == v.expect.atFrame, "\(name): error after \(frames.count) frames")
        }
    }

    @Test func boundaryHeaderIsAcceptedAlone() throws {
        let data = Vectors.data("payload_at_limit_header")
        let h = try FrameHeader.parse(data.prefix(28))
        #expect(h.payloadLength == Limits.maxPayload)
        #expect(h.type == .item)
        var d = FrameDecoder()
        d.append(data)
        #expect(try d.next() == nil)
        #expect(d.pendingPayloadLength == Limits.maxPayload)
        #expect(throws: ProtocolError(nil, "stream ended mid-frame")) { try d.finish() }
        // One more byte of length is rejected from the header alone.
        #expect(throws: ProtocolError.self) { try FrameHeader.parse(Vectors.data("payload_over_limit").prefix(28)) }
    }

    @Test func blobs() throws {
        #expect(Vectors.manifest.blobs.count == 2)
        for b in Vectors.manifest.blobs {
            let data = Vectors.blobData(b)
            let (desc, payload) = try OpaqueBlob.unwrap(data)
            #expect(hex(desc) == b.descHex)
            #expect(payload.count == b.payloadLen)
            #expect(sha(payload) == b.payloadSha256)
            #expect(OpaqueBlob.wrap(desc: desc, payload: payload) == data)
            let rep = try OpaqueBlob.representation(from: data)
            #expect(rep.isWindowsEntry)
            #expect(OpaqueBlob.wrap(rep) == data)
        }
        let ole = try OpaqueBlob.representation(from: Vectors.blobData(Vectors.manifest.blobs[1]))
        #expect(ole.uti == "com.clipbridge.win.r.46696c65436f6e74656e7473.ole.a1.l0.t4")
    }

    @Test func winUTIExamples() throws {
        let ex = try #require(Vectors.rawManifest["win_uti_examples"] as? [String: String])
        let html = WinFormatDescriptor(kind: .registered, formatID: 0, name: "HTML Format")
        let uni = WinFormatDescriptor(kind: .standard, formatID: 13)
        let fc = WinFormatDescriptor(kind: .registered, source: .ole, formatID: 0, tymed: 4, aspect: 1, lindex: 0,
                                     name: "FileContents")
        #expect(html.uti == ex["HTML Format"])
        #expect(uni.uti == ex["CF_UNICODETEXT"])
        #expect(fc.uti == ex["FileContents ole lindex 0 istream"])
    }

    @Test func cfHTMLReferenceIsCarriedVerbatim() throws {
        let ref = try #require(Vectors.rawManifest["cf_html_reference"] as? [String: String])
        let bytes = try #require(Data(base64Encoded: ref["b64"] ?? ""))
        let frames = try FrameDecoder.decodeAll(Vectors.data("win_bundle_three_formats"))
        let html = try #require(frames.first { $0.uti == "com.clipbridge.win.r.48544d4c20466f726d6174" })
        #expect(html.payload == bytes)
    }

    @Test func helloTokenHashMatchesVector() throws {
        let frames = try FrameDecoder.decodeAll(Vectors.data("hello_with_token"))
        let h = try Hello(decoding: frames[0].payload)
        #expect(h.tokenHash == Hello.hash(token: "test-token-not-secret"))
        #expect(!h.isUnpaired)
        #expect(Hello.hash(token: nil) == Hello.zeroHash)
        #expect(Hello.hash(token: "") == Hello.zeroHash)
    }

    // MARK: helpers

    private func compare(_ f: Frame, _ e: VectorManifest.VFrame) {
        #expect(Vectors.typeNames[f.type] == e.type)
        #expect(f.flags.rawValue == e.flags)
        #expect(f.index == e.index)
        #expect(f.count == e.count)
        #expect(f.uti == e.uti)
        #expect((f.name ?? "") == e.name)
        #expect(hex(f.desc) == e.descHex)
        #expect(UInt64(f.payload.count) == e.payloadLen)
        #expect(sha(f.payload) == e.payloadSha256)
        if let b64 = e.payloadB64 { #expect(f.payload.base64EncodedString() == b64) }
        if let d = e.desc {
            let wd = try? WinFormatDescriptor(decoding: f.desc)
            #expect(wd?.kind.rawValue == d.kind)
            #expect(wd?.source.rawValue == d.source)
            #expect(wd?.status.rawValue == d.status)
            #expect(wd?.dflags.rawValue == d.dflags)
            #expect(wd?.formatID == d.formatId)
            #expect(wd?.tymed == d.tymed)
            #expect(wd?.aspect == d.aspect)
            #expect(wd?.lindex == d.lindex)
            #expect(wd?.name == d.fname)
            #expect(wd?.encode() == f.desc)
            #expect(wd?.uti == f.uti)
        }
        if let h = e.hello {
            let hh = try? Hello(decoding: f.payload)
            #expect(hh?.intent.rawValue == h.intent)
            #expect(hh?.role == h.role)
            #expect(hh?.features == h.features)
            #expect(hh.map { hex($0.tokenHash) } == h.tokenHashHex)
            #expect(hh?.encode() == f.payload)
        }
        if let er = e.error {
            #expect(f.errorInfo?.code == er.code)
            #expect(f.errorInfo?.message == er.message)
            if let c = ErrorCode(rawValue: er.code) { #expect(Frame.error(c, er.message) == f) }
        }
        if let s = e.statusJson {
            #expect((try? StatusReply.decode(f.payload)) == s)
        }
        if let m = e.manifest {
            let bm = try? BundleManifest(decoding: f.payload)
            #expect(bm?.itemCount == m.itemCount)
            #expect(bm?.reps.count == m.repCount)
            #expect(bm?.mflags.rawValue == m.mflags)
            #expect(bm?.totalBytes == m.totalBytes)
            #expect(bm?.encode() == f.payload)
            for (r, er) in zip(bm?.reps ?? [], m.reps) {
                #expect(r.index == er.index)
                #expect((r.derived ? 2 : 0) == er.flags)
                #expect(r.status == er.status)
                #expect(r.uti == er.uti)
                #expect((r.name ?? "") == er.name)
                #expect(r.payloadLength == er.payloadLen)
            }
        }
    }
}

/// For a session-valid HELLO + bundle (or bare reply/manifest) stream, rebuilds the bytes from semantic values.
/// Returns nil for streams that are not of that shape.
func rebuildFromSemantics(_ frames: [Frame]) throws -> Data? {
    let ctx = SessionValidator.context(for: frames)
    guard (try? SessionValidator.validate(frames, context: ctx)) != nil else { return nil }
    switch ctx {
    case .reply:
        let f = frames[0]
        switch f.type {
        case .ack: return FrameCodec.encode(.ack)
        case .error:
            guard let info = f.errorInfo, let c = ErrorCode(rawValue: info.code) else { return nil }
            return FrameCodec.encode(.error(c, info.message))
        default: return FrameCodec.encode(.statusReply(f.payload))
        }
    case .manifestBody:
        return FrameCodec.encode(.manifest(try BundleManifest(decoding: frames[0].payload)))
    case .bundleBody:
        return nil
    case .wiredStream:
        let hello = try Hello(decoding: frames[0].payload)
        var out = FrameCodec.encode(.hello(hello))
        let rest = Array(frames.dropFirst())
        if rest.first?.type == .statusRequest { return out + FrameCodec.encode(.statusRequest) }
        guard rest.first?.type == .bundleManifest else { return nil }
        var a = BundleAssembler()
        for f in rest { try a.consume(f) }
        out += BundleEncoder.encode(a.items)
        return out
    }
}
