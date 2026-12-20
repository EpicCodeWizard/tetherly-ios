import Darwin
import Foundation
import Network

// NAT hole punching to the PC, as WebRTC does, for Wi-Fi that isolates devices: STUN for
// address discovery only, addresses swapped over the cable, then simultaneous sends.

/// One local port for STUN and for the peer.
final class PunchSocket: @unchecked Sendable {
    let fd: Int32

    init?() {
        fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var big: Int32 = 4 << 20
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &big, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &big, socklen_t(MemoryLayout<Int32>.size))
        if ok != 0 { close(fd); return nil }
    }

    deinit { close(fd) }

    var localPort: UInt16 {
        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        return UInt16(bigEndian: addr.sin_port)
    }

    @discardableResult
    func send(_ bytes: [UInt8], to ip: String, port: UInt16) -> Bool {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { return false }
        let n = bytes.withUnsafeBytes { raw in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        return n == bytes.count
    }

    /// (bytes, from ip, from port), or nil after `timeout` seconds.
    func receive(timeout: Double, max: Int = 2048) -> ([UInt8], String, UInt16)? {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&p, 1, Int32(timeout * 1000)) > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: max)
        var from = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = buf.withUnsafeMutableBytes { raw in
            withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, raw.baseAddress, max, 0, $0, &len) }
            }
        }
        guard n > 0 else { return nil }
        var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &from.sin_addr, &ipBuf, socklen_t(INET_ADDRSTRLEN))
        return (Array(buf[0..<n]), String(cString: ipBuf), UInt16(bigEndian: from.sin_port))
    }
}

enum HolePunch {
    static let signalPort: UInt16 = 47120

    static func stun(_ s: PunchSocket, secondServer: Bool = false) -> (String, UInt16)? {
        let servers = [("stun.l.google.com", "19302"), ("stun.cloudflare.com", "3478")]
        for (host, port) in secondServer ? Array(servers.reversed()) : servers {
            var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_DGRAM, ai_protocol: 0,
                                 ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
            var res: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, port, &hints, &res) == 0, let ai = res else { continue }
            defer { freeaddrinfo(res) }
            var sin = ai.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &sin.sin_addr, &ipBuf, socklen_t(INET_ADDRSTRLEN))
            let ip = String(cString: ipBuf)
            var req: [UInt8] = [0x00, 0x01, 0x00, 0x00, 0x21, 0x12, 0xA4, 0x42]
            let txn = (0..<12).map { _ in UInt8.random(in: 0...255) }
            req += txn
            for _ in 0..<3 {
                s.send(req, to: ip, port: UInt16(port)!)
                if let (m, _, _) = s.receive(timeout: 0.8), m.count >= 20, Array(m[8..<20]) == txn,
                   let mapped = parse(m) {
                    return mapped
                }
            }
        }
        return nil
    }

    private static func parse(_ m: [UInt8]) -> (String, UInt16)? {
        var i = 20
        while i + 4 <= m.count {
            let type = Int(m[i]) << 8 | Int(m[i + 1])
            let len = Int(m[i + 2]) << 8 | Int(m[i + 3])
            let v = Array(m[(i + 4)..<min(m.count, i + 4 + len)])
            if (type == 0x0020 || type == 0x0001), v.count >= 8, v[1] == 0x01 {
                var port = UInt16(v[2]) << 8 | UInt16(v[3])
                var ip = [v[4], v[5], v[6], v[7]]
                if type == 0x0020 {
                    port ^= 0x2112
                    let cookie: [UInt8] = [0x21, 0x12, 0xA4, 0x42]
                    ip = zip(ip, cookie).map { $0 ^ $1 }
                }
                return (ip.map(String.init).joined(separator: "."), port)
            }
            i += 4 + ((len + 3) & ~3)
        }
        return nil
    }

    static func lanAddress() -> String {
        var ifs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifs) == 0 else { return "0.0.0.0" }
        defer { freeifaddrs(ifs) }
        var p = ifs
        while let cur = p {
            let ifa = cur.pointee
            if String(cString: ifa.ifa_name) == "en0", let a = ifa.ifa_addr, a.pointee.sa_family == UInt8(AF_INET) {
                var sin = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                inet_ntop(AF_INET, &sin.sin_addr, &ipBuf, socklen_t(INET_ADDRSTRLEN))
                return String(cString: ipBuf)
            }
            p = ifa.ifa_next
        }
        return "0.0.0.0"
    }

    /// Loopback: the PC comes in over the cable.
    static func waitForPC(timeout: Double) async -> NWConnection? {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: signalPort)!)
        params.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: params) else { return nil }
        return await withCheckedContinuation { (k: CheckedContinuation<NWConnection?, Never>) in
            let lock = NSLock()
            var done = false
            func finish(_ c: NWConnection?) {
                lock.lock()
                if done { lock.unlock(); c?.cancel(); return }
                done = true
                lock.unlock()
                listener.cancel()
                k.resume(returning: c)
            }
            let q = DispatchQueue(label: "com.tetherly.dev.punch.signal")
            listener.newConnectionHandler = { c in finish(c) }
            listener.start(queue: q)
            q.asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }
}
