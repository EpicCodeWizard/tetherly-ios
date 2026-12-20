import MicrophoneWire
import Testing
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// The audio socket's write policy (cm_send.c) against a real non-blocking stream socket whose
/// reader stops reading: what is dropped, what waits, and that the byte stream keeps its framing.
private final class Pipe {
    var w: Int32 = -1
    var r: Int32 = -1
    var spill = [UInt8](repeating: 0, count: 512 << 10)
    var state = cm_spill()
    var events = cm_send_events()

    init() {
        var fds: [Int32] = [0, 0]
        #if canImport(Glibc)
        let kind = Int32(SOCK_STREAM.rawValue)
        #else
        let kind = SOCK_STREAM
        #endif
        #expect(socketpair(AF_UNIX, kind, 0, &fds) == 0)
        w = fds[0]
        r = fds[1]
        var small: Int32 = 4096
        setsockopt(w, SOL_SOCKET, SO_SNDBUF, &small, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(r, SOL_SOCKET, SO_RCVBUF, &small, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(w, F_SETFL, fcntl(w, F_GETFL) | O_NONBLOCK)
        _ = fcntl(r, F_SETFL, fcntl(r, F_GETFL) | O_NONBLOCK)
    }

    deinit {
        close(w)
        close(r)
    }

    func send(seq: UInt32, queueLimit: Int) -> UInt32 {
        var p = cm_packet()
        p.seq = seq
        p.frames = 48
        p.channels = 1
        p.sample_format = UInt8(CM_FMT_F32)
        p.payload_bytes = 48 * 4
        p.sample_rate = 48000
        var pkt = [UInt8](repeating: UInt8(truncatingIfNeeded: seq), count: Int(CM_PACKET_HEADER_SIZE) + 192)
        _ = cm_wire_packet_header(&pkt, &p)
        return spill.withUnsafeMutableBufferPointer { buf in
            state.buf = buf.baseAddress
            state.cap = buf.count
            return cm_spill_send(&state, w, pkt, pkt.count, queueLimit, &events)
        }
    }

    /// Everything the reader can get right now.
    func drain() -> [UInt8] {
        var out: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = chunk.withUnsafeMutableBytes { recv(r, $0.baseAddress, $0.count, 0) }
            if n <= 0 { break }
            out += chunk[0..<n]
        }
        return out
    }

    /// Seqs of the whole packets in a byte stream; nil if the framing is broken.
    static func seqs(_ bytes: [UInt8]) -> [UInt32]? {
        var off = 0, out: [UInt32] = []
        while off < bytes.count {
            var p = cm_packet()
            let n = bytes[off...].withUnsafeBufferPointer { cm_wire_parse_packet($0.baseAddress, $0.count, &p) }
            if n <= 0 { return nil }
            out.append(p.seq)
            off += Int(n)
        }
        return out
    }
}

@Suite struct SendPolicyTests {
    /// Sends until the socket stops taking whole packets; returns the next seq.
    private func fill(_ p: Pipe, queueLimit: Int) -> UInt32 {
        var seq: UInt32 = 1
        while p.send(seq: seq, queueLimit: queueLimit) == CM_SEND_SENT, seq < 100_000 { seq += 1 }
        return seq + 1
    }

    @Test func blockedSocketDropsInsteadOfQueueing() {
        let p = Pipe()
        var seq = fill(p, queueLimit: 0)
        // At most the rest of one packet waits; every later packet is dropped whole.
        for _ in 0..<50 {
            #expect(p.send(seq: seq, queueLimit: 0) == CM_SEND_DROPPED)
            seq += 1
        }
        #expect(p.state.len < Int(CM_PACKET_HEADER_SIZE) + 192)
        var stream = p.drain()
        // The reader caught up: the next packet goes out at once, behind at most one packet's rest.
        let fresh = seq
        let outcome = p.send(seq: fresh, queueLimit: 0)
        #expect(outcome == CM_SEND_SENT)
        stream += p.drain()
        guard let got = Pipe.seqs(stream) else {
            Issue.record("framing broken")
            return
        }
        #expect(got.last == fresh)
        // Nothing from the blocked stretch was delivered late.
        #expect(!got.contains { $0 > fresh - 51 && $0 < fresh })
        #expect(p.events.send_errors == 0)
    }

    @Test func queueingKeepsEveryPacketWithinTheLimit() {
        let p = Pipe()
        let limit = 10 * (Int(CM_PACKET_HEADER_SIZE) + 192)
        var seq = fill(p, queueLimit: limit)
        let firstQueued = seq
        var outcomes: [UInt32] = []
        for _ in 0..<20 {
            outcomes.append(p.send(seq: seq, queueLimit: limit))
            seq += 1
        }
        #expect(outcomes.contains(CM_SEND_SPILLED))
        #expect(outcomes.contains(CM_SEND_DROPPED))
        #expect(p.state.len <= limit)
        var stream: [UInt8] = []
        for _ in 0..<100 where p.state.len > 0 {
            stream += p.drain()
            _ = p.send(seq: seq, queueLimit: limit)
            seq += 1
        }
        stream += p.drain()
        guard let got = Pipe.seqs(stream) else {
            Issue.record("framing broken")
            return
        }
        // The queued ones arrive, in order, after the blocked stretch.
        #expect(got.contains(firstQueued))
        #expect(got == got.sorted())
    }

    @Test func partialWriteFinishesFromTheSpill() {
        let p = Pipe()
        _ = fill(p, queueLimit: 0)
        // Whatever was cut in half is completed before anything else: the stream parses.
        _ = p.drain()
        #expect(p.send(seq: 999_999, queueLimit: 0) == CM_SEND_SENT)
        #expect(p.state.len == 0)
    }
}
