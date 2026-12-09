import CamerafyWire
import Testing

private func sei(_ frameId: UInt32) -> [UInt8] {
    var buf = [UInt8](repeating: 0, count: Int(CF_SEI_MAX))
    let n = cf_sei_frame_id(&buf, frameId)
    return Array(buf[0..<n])
}

private let uuid: [UInt8] = [0xC4, 0x4E, 0x5F, 0x92, 0x7B, 0x3A, 0x4D, 0x1E, 0x9A, 0x6C, 0x2F, 0x81, 0xD5, 0xB7, 0xE3, 0x48]

/// Decodes our SEI the way the receiver must: strip start code and header, unescape, check UUID.
private func decodeSEI(_ nal: [UInt8]) -> UInt32? {
    guard nal.count > 5, nal[0..<4] == [0, 0, 0, 1], nal[4] == 0x06 else { return nil }
    let escaped = Array(nal[5...])
    var rbsp = [UInt8](repeating: 0, count: escaped.count)
    let n = cf_ep_unescape(escaped, escaped.count, &rbsp)
    rbsp = Array(rbsp[0..<n])
    guard rbsp.count == 23, rbsp[0] == 5, rbsp[1] == 20, Array(rbsp[2..<18]) == uuid, rbsp[22] == 0x80 else { return nil }
    return UInt32(rbsp[18]) | UInt32(rbsp[19]) << 8 | UInt32(rbsp[20]) << 16 | UInt32(rbsp[21]) << 24
}

/// After the start code, 00 00 00, 00 00 01 and 00 00 02 must never appear (00 00 03 is the escape itself).
private func hasEmulation(_ nal: [UInt8]) -> Bool {
    let b = Array(nal[4...])
    guard b.count >= 3 else { return false }
    for i in 0..<(b.count - 2) where b[i] == 0 && b[i + 1] == 0 && b[i + 2] <= 2 { return true }
    return false
}

@Suite struct SEITests {
    @Test func exactBytesForFrameOne() {
        // frameId 1 is 01 00 00 00: the three zeros need an escape, as for every id below 256.
        let expected: [UInt8] = [0, 0, 0, 1, 0x06, 0x05, 0x14] + uuid + [0x01, 0x00, 0x00, 0x03, 0x00, 0x80]
        #expect(sei(1) == expected)
    }

    @Test func noEscapeForTypicalIds() {
        let expected: [UInt8] = [0, 0, 0, 1, 0x06, 0x05, 0x14] + uuid + [0x34, 0x12, 0x00, 0x00, 0x80]
        #expect(sei(0x1234) == expected)
    }

    @Test func uuidMatchesHeaderConstant() {
        let c = withUnsafeBytes(of: cf_sei_uuid) { Array($0) }
        #expect(c == uuid)
    }

    @Test(arguments: [UInt32(0x0100_0000), 0x0001_0000, 0x0000_0100, 0x0300_0000, 0x0200_0000, 0x0000_0000, 0x0001_0001, UInt32.max, 1, 42])
    func escapingRoundTrips(frameId: UInt32) {
        let nal = sei(frameId)
        #expect(!hasEmulation(nal))
        #expect(decodeSEI(nal) == frameId)
    }

    @Test func escapeInsertsWhereRequired() {
        // 0x01000000 little-endian is 00 00 00 01: an 03 goes in after the first two zeros.
        let nal = sei(0x0100_0000)
        #expect(Array(nal[23...]) == [0x00, 0x00, 0x03, 0x00, 0x01, 0x80])
        // 0x00010000 is 00 00 01 00.
        #expect(Array(sei(0x0001_0000)[23...]) == [0x00, 0x00, 0x03, 0x01, 0x00, 0x80])
    }

    @Test func exhaustiveLowBytes() {
        // Every pattern of zero/non-zero bytes across the 4-byte id, with each small value.
        for a: UInt32 in [0, 1, 2, 3, 4, 0xFF] {
            for b: UInt32 in [0, 1, 3, 0x80] {
                for c: UInt32 in [0, 2, 3] {
                    for d: UInt32 in [0, 1, 3, 0x7F] {
                        let id = a | b << 8 | c << 16 | d << 24
                        let nal = sei(id)
                        #expect(!hasEmulation(nal), "id \(id)")
                        #expect(decodeSEI(nal) == id, "id \(id)")
                    }
                }
            }
        }
    }
}

@Suite struct AVCCTests {
    @Test func scansNALs() {
        // IDR slice (type 5), then a non-IDR slice (type 1), then an SEI (type 6).
        let bytes: [UInt8] = [0, 0, 0, 3, 0x65, 0xAA, 0xBB, 0, 0, 0, 2, 0x41, 0xCC, 0, 0, 0, 1, 0x06]
        var nals = [cf_nal](repeating: cf_nal(), count: 8)
        var idr: Int32 = 0, slices: Int32 = 0
        let n = cf_avcc_scan(bytes, bytes.count, 4, &nals, 8, &idr, &slices)
        #expect(n == 3)
        #expect(idr == 1)
        #expect(slices == 2)
        #expect(nals[0].offset == 4 && nals[0].length == 3)
        #expect(nals[1].offset == 11 && nals[1].length == 2)
        #expect(nals[2].offset == 17 && nals[2].length == 1)
    }

    @Test func rejectsTruncated() {
        let bytes: [UInt8] = [0, 0, 0, 9, 0x41, 0x00]
        var nals = [cf_nal](repeating: cf_nal(), count: 8)
        var idr: Int32 = 0, slices: Int32 = 0
        #expect(cf_avcc_scan(bytes, bytes.count, 4, &nals, 8, &idr, &slices) == -1)
    }

    @Test func audIsTypeNine() {
        let aud = withUnsafeBytes(of: cf_aud) { Array($0) }
        #expect(aud == [0, 0, 0, 1, 0x09, 0x30])
        #expect(aud[4] & 0x1F == 9)
    }
}

@Suite struct SidebandTests {
    private func info() -> cf_stream_info {
        var i = cf_stream_info()
        i.codec = UInt16(CF_CODEC_H264)
        i.profile = UInt16(CF_PROFILE_CONSTRAINED_BASELINE)
        i.level = 42
        i.width = 1920
        i.height = 1080
        i.fps_num = 60
        i.fps_den = 1
        i.slices_per_frame = 4
        i.slices_progressive = 0
        return i
    }

    @Test func helloLayout() {
        var i = info()
        let name = Array("iPhone-Sim".utf8)
        var out = [UInt8](repeating: 0xEE, count: 256)
        let n = cf_wire_hello(&out, out.count, &i, name, UInt32(name.count))
        #expect(n == 44 + name.count)
        #expect(cf_get32(out) == UInt32(n - 4))
        #expect(cf_get16(Array(out[4...])) == 1)
        #expect(cf_get16(Array(out[8...])) == 1)
        #expect(cf_get16(Array(out[14...])) == 42)
        #expect(cf_get32(Array(out[16...])) == 1920)
        #expect(cf_get32(Array(out[32...])) == 4)
        #expect(out[36] == 0 && out[37] == 0 && out[38] == 0 && out[39] == 0)
        #expect(cf_get32(Array(out[40...])) == UInt32(name.count))
        #expect(Array(out[44..<n]) == name)
    }

    @Test func formatChangeMatchesHelloPrefix() {
        var i = info()
        var hello = [UInt8](repeating: 0, count: 128)
        var change = [UInt8](repeating: 0, count: 64)
        _ = cf_wire_hello(&hello, hello.count, &i, nil, 0)
        let n = cf_wire_format_change(&change, &i)
        #expect(n == 40)
        #expect(cf_get32(change) == 36)
        #expect(cf_get16(Array(change[4...])) == 6)
        #expect(Array(change[8..<40]) == Array(hello[8..<40]))
    }

    @Test func frameTimingLayout() {
        var t = cf_frame_timing()
        t.frame_id = 7
        t.is_idr = 1
        t.slice_count = 4
        t.frame_bytes = 123_456
        t.capture_pts_us = 1
        t.capture_callback_us = 2
        t.encode_submit_us = 3
        t.encode_output_us = 4
        t.encode_complete_us = 5
        t.first_byte_send_us = 6
        t.last_byte_send_us = 7
        var out = [UInt8](repeating: 0xEE, count: 80)
        #expect(cf_wire_frame_timing(&out, &t) == 80)
        #expect(cf_get32(out) == 76)
        #expect(cf_get16(Array(out[4...])) == 2)
        #expect(cf_get32(Array(out[8...])) == 7)
        #expect(out[12] == 1 && out[13] == 4)
        #expect(cf_get32(Array(out[16...])) == 123_456)
        for (k, off) in [24, 32, 40, 48, 56, 64, 72].enumerated() {
            #expect(cf_get64(Array(out[off...])) == UInt64(k + 1))
        }
    }

    @Test func pingPongAndFraming() {
        var ping = [UInt8](repeating: 0, count: 24)
        #expect(cf_wire_clock_ping(&ping, 9, 1000) == 24)
        var type: UInt16 = 0
        #expect(cf_wire_frame(ping, 3, &type) == 0)
        #expect(cf_wire_frame(ping, 23, &type) == 0)
        #expect(cf_wire_frame(ping, 24, &type) == 24)
        #expect(type == 3)

        var pong = [UInt8](repeating: 0, count: 40)
        #expect(cf_wire_clock_pong(&pong, 9, 1000, 2000, 2001) == 40)
        #expect(cf_get32(pong) == 36)
        #expect(cf_get64(Array(pong[16...])) == 1000)
        #expect(cf_get64(Array(pong[24...])) == 2000)
        #expect(cf_get64(Array(pong[32...])) == 2001)

        var idr = [UInt8](repeating: 0, count: 16)
        #expect(cf_wire_request_idr(&idr, 3, 1) == 16)
        #expect(cf_get32(idr) == 12)

        let bogus: [UInt8] = [0xFF, 0xFF, 0, 0, 1, 0, 0, 0]
        #expect(cf_wire_frame(bogus, bogus.count, &type) == -1)
        let tooShort: [UInt8] = [2, 0, 0, 0, 1, 0]
        #expect(cf_wire_frame(tooShort, tooShort.count, &type) == -1)
    }
}
