import XCTest
@testable import LinkTransfer

/// Rust and Swift on the shared vectors (protocol/test-vectors/linkxfer/vectors.json).
final class TransportVectorTests: XCTestCase {
    let v = Vectors.json("linkxfer/vectors.json")

    func testGaloisFieldAndRepairSymbols() {
        let gf = v["gf"] as! [String: Any]
        for t in gf["mul"] as! [[Int]] { XCTAssertEqual(Int(GF.mul(UInt8(t[0]), UInt8(t[1]))), t[2]) }
        for t in gf["coeff"] as! [[Int]] { XCTAssertEqual(Int(GF.coeff(UInt8(t[0]), t[1])), t[2]) }
        let r = gf["repair"] as! [String: Any]
        let src = (r["src"] as! [String]).map(hexBytes)
        for (j, h) in (r["repair"] as! [String]).enumerated() { XCTAssertEqual(hexString(GF.encodeRepair(src, UInt8(j))), h) }
    }

    func testWirePacketsDecodeAndReencodeByteForByte() {
        for p in v["wire"] as! [[String: Any]] {
            let name = p["name"] as! String
            let bytes = hexBytes(p["hex"] as! String)
            guard let pkt = decodePacket(bytes) else { return XCTFail("\(name) did not decode") }
            XCTAssertEqual(encodePacket(pkt), bytes, name)
        }
        XCTAssertNil(decodePacket([0x21, 0]))
        XCTAssertNil(decodePacket([0x11]))
    }

    func testBlake3MatchesTheRustCrate() {
        let h = v["hash"] as! [String: Any]
        for c in h["cases"] as! [[String: Any]] {
            let data = pattern(c["len"] as! Int, c["mul"] as! Int)
            XCTAssertEqual(hexString(chunkHash(data)), c["hash16"] as? String, "len \(data.count)")
        }
        // the official empty-input hash
        XCTAssertEqual(hexString(Blake3.hash([])), "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262")
        XCTAssertEqual(hexString(rootOf([chunkHash(Array("a".utf8)), chunkHash(Array("b".utf8))])), h["root_of_a_b"] as? String)
    }

    func bulkParams(_ b: [String: Any]) -> BulkParams {
        var p = BulkParams()
        p.symLen = b["sym_len"] as! Int; p.k = b["k"] as! Int; p.fecRatio = b["fec_ratio"] as! Double; p.autoFec = false
        return p
    }

    func testSwiftSenderEmitsTheSamePacketsAsRust() {
        let b = v["bulk"] as! [String: Any]
        let tx = BulkSender(xfer: UInt32(b["xfer"] as! Int), data: hexBytes(b["data"] as! String), params: bulkParams(b))
        XCTAssertEqual(hexString(tx.pollTransmit(0)!), b["offer"] as? String)
        tx.onDatagram(0.001, hexBytes(b["ack"] as! String))
        var got: [String] = []
        var t = 0.01
        while let p = tx.pollTransmit(t) {
            got.append(hexString(p))
            t += 0.01
            if got.count > 64 { break }
        }
        XCTAssertEqual(got, b["packets"] as! [String])
    }

    func testSwiftReceiverRebuildsTheDataFromRustPackets() {
        let b = v["bulk"] as! [String: Any]
        let data = hexBytes(b["data"] as! String)
        let rx = BulkReceiver()
        rx.onDatagram(0, hexBytes(b["offer"] as! String))
        var pk = (b["packets"] as! [String]).map(hexBytes)
        // lose every third packet: the repair symbols make up for it
        pk = pk.enumerated().filter { $0.offset % 3 != 1 }.map { $0.element }
        for (i, p) in pk.enumerated() { rx.onDatagram(Double(i) * 0.001, p) }
        var out = [[UInt8]?](repeating: nil, count: rx.progress.total)
        for (c, d) in rx.popChunks() { out[Int(c)] = d }
        let done = out.compactMap { $0 }
        // with one third of the packets lost and 50 % repair, all but possibly the first chunk's tail arrive
        XCTAssertGreaterThanOrEqual(done.count, 2)
        for (i, c) in out.enumerated() where c != nil {
            let s = i * 240
            XCTAssertEqual(c!, Array(data[s..<Swift.min(s + 240, data.count)]))
        }
    }

    func testLiveSenderPacketsMatchRust() {
        let l = v["live"] as! [String: Any]
        var cfg = LiveConfig()
        cfg.stream = UInt32(l["stream"] as! Int); cfg.deadlineMs = UInt16(l["deadline_ms"] as! Int); cfg.symLen = l["sym_len"] as! Int
        cfg.fecRatio = l["fec_ratio"] as! Double; cfg.paceSpan = 0
        let s = LiveSender(cfg)
        s.sendFrame(now: l["now"] as! Double, data: hexBytes(l["frame"] as! String), key: true)
        var got: [String] = []
        while let p = s.pollTransmit(l["now"] as! Double) { got.append(hexString(p)) }
        XCTAssertEqual(got, l["packets"] as! [String])
        // and the receiver rebuilds the frame from them, with the first symbol missing
        let rx = LiveReceiver(cfg)
        for (i, h) in got.enumerated() where i != 0 { rx.onDatagram(1.001, hexBytes(h)) }
        let ev = rx.popEvents()
        guard case .frame(_, let data, let key, _)? = ev.first else { return XCTFail("no frame: \(ev)") }
        XCTAssertEqual(data, hexBytes(l["frame"] as! String))
        XCTAssertTrue(key)
    }
}
