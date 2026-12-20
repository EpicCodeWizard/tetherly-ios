import MicrophoneWire
import Testing

private func header(_ p: cm_packet) -> [UInt8] {
    var buf = [UInt8](repeating: 0xEE, count: Int(CM_PACKET_HEADER_SIZE))
    var p = p
    let n = cm_wire_packet_header(&buf, &p)
    #expect(n == Int(CM_PACKET_HEADER_SIZE))
    return buf
}

private func le<T: FixedWidthInteger>(_ v: T) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }

private func sample() -> cm_packet {
    var p = cm_packet()
    p.flags = UInt16(CM_PKT_DISCONTINUITY)
    p.frames = 128
    p.channels = 1
    p.sample_format = UInt8(CM_FMT_F32)
    p.payload_bytes = 128 * 4
    p.seq = 7
    p.sample_rate = 48000
    p.sample_time = 123_456
    p.capture_us = 5_000_000_000
    p.callback_us = 5_000_001_500
    p.send_us = 5_000_001_530
    return p
}

@Suite struct PacketTests {
    @Test func exactHeaderBytes() {
        let b = header(sample())
        var expected: [UInt8] = [0x43, 0x4D, 0x41, 0x31]        // "CMA1"
        expected += le(UInt16(64)) + le(UInt16(1))               // header size, flags
        expected += le(UInt32(512)) + le(UInt32(7))              // payload bytes, seq
        expected += le(UInt32(128)) + le(UInt32(48000))          // frames, sample rate
        expected += [1, 2, 0, 0] + [0, 0, 0, 0]                  // channels, format, reserved
        expected += le(UInt64(123_456)) + le(UInt64(5_000_000_000))
        expected += le(UInt64(5_000_001_500)) + le(UInt64(5_000_001_530))
        #expect(b == expected)
    }

    @Test func parseRoundTrips() {
        let b = header(sample())
        var out = cm_packet()
        let n = cm_wire_parse_packet(b, b.count, &out)
        #expect(n == 64 + 512)
        #expect(out.seq == 7 && out.frames == 128 && out.sample_rate == 48000 && out.channels == 1)
        #expect(out.sample_format == UInt8(CM_FMT_F32) && out.flags == UInt16(CM_PKT_DISCONTINUITY))
        #expect(out.sample_time == 123_456 && out.capture_us == 5_000_000_000 && out.send_us == 5_000_001_530)
    }

    @Test func needsWholeHeader() {
        let b = header(sample())
        var out = cm_packet()
        #expect(cm_wire_parse_packet(b, 63, &out) == 0)
    }

    @Test func rejectsBadMagicAndSizes() {
        var b = header(sample())
        var out = cm_packet()
        b[0] = 0
        #expect(cm_wire_parse_packet(b, b.count, &out) == -1)
        var p = sample()
        p.payload_bytes = 500  // not frames x channels x 4
        #expect(cm_wire_parse_packet(header(p), 64, &out) == -1)
        p = sample()
        p.sample_format = 9
        #expect(cm_wire_parse_packet(header(p), 64, &out) == -1)
        p = sample()
        p.frames = 5000
        p.payload_bytes = 5000 * 4
        #expect(cm_wire_parse_packet(header(p), 64, &out) == -1)
    }

    @Test(arguments: [UInt8(CM_FMT_S16), UInt8(CM_FMT_F32), UInt8(CM_FMT_S24), UInt8(CM_FMT_S32)])
    func formatsAndStereo(fmt: UInt8) {
        let bytes: UInt32 = [UInt8(CM_FMT_S16): 2, UInt8(CM_FMT_F32): 4, UInt8(CM_FMT_S24): 3, UInt8(CM_FMT_S32): 4][fmt]!
        var p = sample()
        p.sample_format = fmt
        p.channels = 2
        p.payload_bytes = 128 * 2 * bytes
        #expect(cm_sample_bytes(fmt) == bytes)
        var out = cm_packet()
        #expect(cm_wire_parse_packet(header(p), 64, &out) == Int64(64 + p.payload_bytes))
    }

    @Test func patchSendTime() {
        var b = header(sample())
        cm_wire_patch_send_us(&b, 42)
        var out = cm_packet()
        _ = cm_wire_parse_packet(b, b.count, &out)
        #expect(out.send_us == 42)
    }
}

@Suite struct SidebandTests {
    @Test func helloLayout() {
        var info = cm_stream_info()
        info.sample_format = UInt16(CM_FMT_F32)
        info.sample_rate = 48000
        info.channels = 1
        info.flags = UInt16(CM_INFO_VOICE_PROCESSING)
        info.io_buffer_frames = 128
        info.input_latency_us = 1500
        let device = Array("iPhone".utf8), input = Array("Bottom".utf8)
        var buf = [UInt8](repeating: 0, count: 256)
        let n = cm_wire_hello(&buf, buf.count, &info, device, UInt32(device.count), input, UInt32(input.count))
        #expect(n == 40 + 6 + 6)
        var expected = le(UInt32(n - 4)) + le(UInt16(CM_MSG_HELLO)) + le(UInt16(0))
        expected += le(UInt16(1)) + le(UInt16(2)) + le(UInt32(48000)) + le(UInt16(1)) + le(UInt16(1))
        expected += le(UInt32(128)) + le(UInt32(1500)) + le(UInt32(0)) + le(UInt32(6)) + le(UInt32(6))
        expected += device + input
        #expect(Array(buf[0..<n]) == expected)
        var back = cm_stream_info()
        cm_wire_read_info(buf, &back)
        #expect(back.sample_rate == 48000 && back.io_buffer_frames == 128 && back.input_latency_us == 1500)
    }

    @Test func helloTooBig() {
        var info = cm_stream_info()
        let name = [UInt8](repeating: 65, count: 5000)
        var buf = [UInt8](repeating: 0, count: 8192)
        #expect(cm_wire_hello(&buf, buf.count, &info, name, UInt32(name.count), nil, 0) == 0)
    }

    @Test func formatChangeIsHelloPrefix() {
        var info = cm_stream_info()
        info.sample_rate = 44100
        info.channels = 2
        var a = [UInt8](repeating: 0, count: 64), b = [UInt8](repeating: 0, count: 32)
        _ = cm_wire_hello(&a, a.count, &info, nil, 0, nil, 0)
        #expect(cm_wire_format_change(&b, &info) == 32)
        #expect(Array(a[8..<32]) == Array(b[8..<32]))
        #expect(cm_get16(Array(b[4..<6])) == UInt16(CM_MSG_FORMAT_CHANGE))
    }

    @Test func pingPongStats() {
        var ping = [UInt8](repeating: 0, count: 24)
        #expect(cm_wire_clock_ping(&ping, 9, 1000) == 24)
        #expect(ping == [0x14, 0, 0, 0, 3, 0, 0, 0, 9, 0, 0, 0, 0, 0, 0, 0, 0xE8, 3, 0, 0, 0, 0, 0, 0])
        var pong = [UInt8](repeating: 0, count: 40)
        #expect(cm_wire_clock_pong(&pong, 9, 1000, 2000, 2010) == 40)
        #expect(Array(pong[16..<24]) == le(UInt64(1000)) && Array(pong[32..<40]) == le(UInt64(2010)))
        var s = cm_stats()
        s.packets_captured = 10
        s.packets_dropped = 2
        s.route_changes = 3
        var st = [UInt8](repeating: 0, count: 48)
        #expect(cm_wire_stats(&st, &s) == 48)
        #expect(Array(st[8..<16]) == le(UInt64(10)) && Array(st[44..<48]) == le(UInt32(3)))
    }

    @Test func framing() {
        var ping = [UInt8](repeating: 0, count: 24)
        _ = cm_wire_clock_ping(&ping, 1, 2)
        var type: UInt16 = 0
        #expect(cm_wire_frame(ping, 3, &type) == 0)
        #expect(cm_wire_frame(ping, 23, &type) == 0)
        #expect(cm_wire_frame(ping, 24, &type) == 24 && type == UInt16(CM_MSG_CLOCK_PING))
        #expect(cm_wire_frame([3, 0, 0, 0, 0, 0, 0, 0], 8, &type) == -1)
        #expect(cm_wire_frame([0xFD, 0x0F, 0, 0], 4, &type) == -1)  // 4093 + 4 > 4096
    }
}
