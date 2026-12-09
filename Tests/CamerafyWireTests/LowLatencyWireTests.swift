import CamerafyWire
import Testing

@Suite struct LowLatencyWireTests {
    @Test func setProfileBytes() {
        var buf = [UInt8](repeating: 0xFF, count: Int(CF_SET_PROFILE_SIZE))
        #expect(cf_wire_set_profile(&buf, 3, 1) == Int(CF_SET_PROFILE_SIZE))
        #expect(buf == [12, 0, 0, 0, 7, 0, 0, 0, 3, 0, 0, 0, 1, 0, 0, 0])
        var type: UInt16 = 0
        #expect(cf_wire_frame(buf, buf.count, &type) == Int64(CF_SET_PROFILE_SIZE))
        #expect(type == UInt16(CF_MSG_SET_PROFILE))
    }

    @Test func streamStateBytes() {
        var buf = [UInt8](repeating: 0xFF, count: Int(CF_STREAM_STATE_SIZE))
        #expect(cf_wire_stream_state(&buf, UInt32(CF_STREAM_STATE_PAUSED), UInt32(CF_PAUSE_REASON_BACKGROUND)) == Int(CF_STREAM_STATE_SIZE))
        #expect(buf == [12, 0, 0, 0, 8, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0])
        var type: UInt16 = 0
        #expect(cf_wire_frame(buf, buf.count, &type) == Int64(CF_STREAM_STATE_SIZE))
        #expect(type == UInt16(CF_MSG_STREAM_STATE))
    }

    @Test func helloCarriesCapsAndProfile() {
        var info = cf_stream_info()
        info.codec = UInt16(CF_CODEC_HEVC)
        info.caps = UInt8(CF_CAP_SET_PROFILE | CF_CAP_HEVC)
        info.active_profile = UInt8(CF_STREAM_PROFILE_LOW_LATENCY_HEVC)
        var buf = [UInt8](repeating: 0, count: 64)
        let n = cf_wire_hello(&buf, buf.count, &info, nil, 0)
        #expect(n == Int(CF_HELLO_FIXED_SIZE))
        #expect(buf[10] == 2 && buf[37] == 3 && buf[38] == 2 && buf[39] == 0)
        // An info without the new fields set writes zeros there, as older apps did.
        var plain = cf_stream_info()
        _ = cf_wire_format_change(&buf, &plain)
        #expect(buf[37] == 0 && buf[38] == 0)
    }

    @Test func hevcSeiAndAud() {
        var sei = [UInt8](repeating: 0, count: Int(CF_SEI_MAX))
        let n = cf_sei_frame_id_hevc(&sei, 0x0102_0304)
        #expect(n >= 29 && n <= Int(CF_SEI_MAX))
        #expect(Array(sei[0..<6]) == [0, 0, 0, 1, 0x4E, 0x01])
        let aud = withUnsafeBytes(of: cf_aud_hevc) { Array($0) }
        #expect(aud == [0, 0, 0, 1, 0x46, 0x01, 0x50])
    }

    @Test func hevcScan() {
        // VPS, SPS, PPS, IDR_W_RADL slice, length-prefixed (4 bytes).
        let nals: [[UInt8]] = [[0x40, 0x01, 0xAA], [0x42, 0x01, 0xBB], [0x44, 0x01, 0xCC], [0x26, 0x01, 0xDD, 0xEE]]
        var p: [UInt8] = []
        for n in nals { p += [0, 0, 0, UInt8(n.count)] + n }
        var out = [cf_nal](repeating: cf_nal(), count: 8)
        var idr: Int32 = 0, slices: Int32 = 0
        #expect(cf_avcc_scan_hevc(p, p.count, 4, &out, 8, &idr, &slices) == 4)
        #expect(idr == 1 && slices == 1)
        // A TRAIL_R slice (type 1) is not an IDR.
        let trail: [UInt8] = [0, 0, 0, 3, 0x02, 0x01, 0x11]
        #expect(cf_avcc_scan_hevc(trail, trail.count, 4, &out, 8, &idr, &slices) == 1)
        #expect(idr == 0 && slices == 1)
    }
}
