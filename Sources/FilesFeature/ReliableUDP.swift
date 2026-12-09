import Darwin
import Foundation

// Reliable UDP, as netbench's ReliableUdp.cs: the receiver reports missing sequence numbers
// every few ms; the sender resends them and backs off to the rate that got through.
// 'D' id seq payload | 'N' id cumAck highest got count missing... | 'F' id micros | 'R' id total

enum ReliableUDP {
    static let port: UInt16 = 47105
    static let payload = 1384

    /// Connected to one peer, so send and recv skip addresses.
    final class Sock: @unchecked Sendable {
        let fd: Int32
        init?(ip: String, port: UInt16) {
            fd = socket(AF_INET, SOCK_DGRAM, 0)
            guard fd >= 0 else { return nil }
            var big: Int32 = 8 << 20
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &big, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &big, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { close(fd); return nil }
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            if rc != 0 { close(fd); return nil }
        }
        deinit { close(fd) }

        func send(_ p: UnsafeRawPointer, _ n: Int) { _ = Darwin.send(fd, p, n, 0) }

        func recv(_ buf: UnsafeMutableRawPointer, _ cap: Int, timeout: Double) -> Int {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, Int32(max(0, timeout) * 1000)) > 0 else { return 0 }
            return max(0, Darwin.recv(fd, buf, cap, 0))
        }
    }

    private static func put32(_ b: UnsafeMutableRawPointer, _ at: Int, _ v: UInt32) { b.storeBytes(of: v.littleEndian, toByteOffset: at, as: UInt32.self) }
    private static func get32(_ b: UnsafeRawPointer, _ at: Int) -> UInt32 { UInt32(littleEndian: b.loadUnaligned(fromByteOffset: at, as: UInt32.self)) }

    private static func clock() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    /// true once the PC confirmed every byte.
    static func send(_ s: Sock, id: UInt32, total: Int, timeout: Double = 30) -> Bool {
        let packets = (total + payload - 1) / payload
        var lastSent = [Double](repeating: 0, count: packets)
        var resend: [Int] = []
        var resendAt = 0
        var cumAck = 0, delivered = 0, next = 0
        var lossFrac = 0.0
        var done = false
        var lastFeedback = clock()
        var rate = 20000.0, budget = 0.0
        let start = clock()
        var last = start, lastRateChange = start, lastDelivered = 0
        let pkt = UnsafeMutableRawPointer.allocate(byteCount: 9 + payload, alignment: 8)
        let fb = UnsafeMutableRawPointer.allocate(byteCount: 2048, alignment: 8)
        defer { pkt.deallocate(); fb.deallocate() }
        memset(pkt, 0, 9 + payload)
        pkt.storeBytes(of: UInt8(ascii: "D"), as: UInt8.self)
        put32(pkt, 1, id)
        while !done && clock() - start < timeout {
            while true {
                let n = s.recv(fb, 2048, timeout: 0)
                if n < 5 { break }
                lastFeedback = clock()
                let type = fb.load(as: UInt8.self)
                if type == UInt8(ascii: "F") { done = true; break }
                if type == UInt8(ascii: "N"), n >= 19 {
                    let ack = Int(get32(fb, 5)), highest = Int(get32(fb, 9)), got = Int(get32(fb, 13))
                    let count = Int(UInt16(littleEndian: fb.loadUnaligned(fromByteOffset: 17, as: UInt16.self)))
                    cumAck = max(cumAck, ack)
                    delivered = max(delivered, got)
                    var i = 0
                    while i < count && 19 + i * 4 + 4 <= n { resend.append(Int(get32(fb, 19 + i * 4))); i += 1 }
                    lossFrac = min(1, Double(count) / Double(max(1, highest - ack + 1)))
                }
            }
            if done { break }
            let now = clock()
            budget = min(budget + rate * (now - last), max(4, rate * 0.004))
            last = now
            if now - lastRateChange > 0.02 {
                let dt = now - lastRateChange
                lastRateChange = now
                let deliveryRate = Double(delivered - lastDelivered) / dt
                lastDelivered = delivered
                if lossFrac > 0.15 && deliveryRate > 0 { rate = max(2000, deliveryRate * 1.05) }
                else { rate = min(250_000, rate * 1.10) }
            }
            var sentAny = false
            while budget >= 1 {
                var seq = -1
                while resendAt < resend.count {
                    let r = resend[resendAt]; resendAt += 1
                    if r >= cumAck && r < packets && now - lastSent[r] > 0.02 { seq = r; break }
                }
                if resendAt > 4096 { resend.removeFirst(resendAt); resendAt = 0 }
                if seq < 0 && next < packets && next - cumAck < 60000 { seq = next; next += 1 }
                if seq < 0 {
                    if next >= packets && now - lastFeedback > 0.03 {
                        var q = cumAck, k = 0
                        while q < packets && k < 256 { if now - lastSent[q] > 0.05 { resend.append(q); k += 1 }; q += 1 }
                        lastFeedback = now
                    }
                    break
                }
                put32(pkt, 5, UInt32(seq))
                let len = min(payload, total - seq * payload)
                s.send(pkt, 9 + len)
                lastSent[seq] = now
                budget -= 1
                sentAny = true
            }
            if !sentAny { usleep(100) }
        }
        return done
    }

    static func receive(_ s: Sock, id: UInt32, total: Int, timeout: Double = 30) -> (Bool, Double) {
        let packets = (total + payload - 1) / payload
        var have = [Bool](repeating: false, count: packets)
        var got = 0, cumAck = 0, highest = -1, sinceReport = 0
        var first = 0.0, lastData = 0.0, lastReport = 0.0
        let buf = UnsafeMutableRawPointer.allocate(byteCount: 2048, alignment: 8)
        let out = UnsafeMutableRawPointer.allocate(byteCount: 1400, alignment: 8)
        defer { buf.deallocate(); out.deallocate() }
        func report() {
            out.storeBytes(of: UInt8(ascii: "N"), as: UInt8.self)
            put32(out, 1, id)
            put32(out, 5, UInt32(cumAck))
            put32(out, 9, UInt32(max(highest, 0)))
            put32(out, 13, UInt32(got))
            var count = 0, at = 19, q = cumAck
            while q < highest && count < 340 { if !have[q] { put32(out, at, UInt32(q)); at += 4; count += 1 }; q += 1 }
            out.storeBytes(of: UInt16(count).littleEndian, toByteOffset: 17, as: UInt16.self)
            s.send(out, at)
            lastReport = clock()
        }
        var req = [UInt8](repeating: 0, count: 13)
        req[0] = UInt8(ascii: "R")
        withUnsafeBytes(of: id.littleEndian) { for i in 0..<4 { req[1 + i] = $0[i] } }
        withUnsafeBytes(of: UInt64(total).littleEndian) { for i in 0..<8 { req[5 + i] = $0[i] } }
        let start = clock()
        while got < packets && clock() - start < timeout {
            if first == 0 { req.withUnsafeBytes { s.send($0.baseAddress!, 13) } }
            let n = s.recv(buf, 2048, timeout: first == 0 ? 0.3 : 0.02)
            let now = clock()
            if n >= 9, buf.load(as: UInt8.self) == UInt8(ascii: "D") {
                let seq = Int(get32(buf, 5))
                if seq < packets {
                    if first == 0 { first = now }
                    lastData = now
                    if !have[seq] {
                        have[seq] = true
                        got += 1
                        highest = max(highest, seq)
                        while cumAck < packets && have[cumAck] { cumAck += 1 }
                    }
                    sinceReport += 1
                }
            }
            if first > 0 && (sinceReport >= 128 || now - lastReport > 0.003) {
                sinceReport = 0
                report()
            }
        }
        let complete = got == packets
        if complete {
            out.storeBytes(of: UInt8(ascii: "F"), as: UInt8.self)
            put32(out, 1, id)
            for _ in 0..<3 { s.send(out, 13) }
        }
        return (complete, lastData - first)
    }
}
