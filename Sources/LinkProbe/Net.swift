// Helpers shared by the same-network and different-network engines, ported from the P2P test app
// (p2pcommtest/ios, SameNet and DiffNet). Wire formats are unchanged: P2P1|method|from|PING or
// PONG|nonce|mac, HMAC-SHA256 keyed by SHA-256("p2pkey:" + the receiver's token).

import Foundation
import Network
import CryptoKit
import Darwin
import os

let probeLog = Logger(subsystem: "com.epiccodewizard.tetherly", category: "linkprobe")

func randHex(_ n: Int) -> String { (0..<n).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined() }
func keyFor(_ t: String) -> SymmetricKey { SymmetricKey(data: Data(SHA256.hash(data: Data(("p2pkey:" + t).utf8)))) }
func macHex(_ k: SymmetricKey, _ s: String) -> String {
    String(Data(HMAC<SHA256>.authenticationCode(for: Data(s.utf8), using: k)).map { String(format: "%02x", $0) }.joined().prefix(32))
}
func makeMsg(_ m: String, _ from: String, _ kind: String, _ nonce: String, _ k: SymmetricKey) -> String {
    let base = "P2P1|\(m)|\(from)|\(kind)|\(nonce)"; return base + "|" + macHex(k, base)
}
func hexOf(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
/// monotonic milliseconds (send stamps of measurement frames; only this phone reads them back)
func nowMs() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000 }

func numericHost(_ sa: UnsafePointer<sockaddr>) -> String {
    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST)); let cap = socklen_t(host.count)
    let len = socklen_t(sa.pointee.sa_family == sa_family_t(AF_INET6) ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size)
    _ = getnameinfo(sa, len, &host, cap, nil, 0, NI_NUMERICHOST)
    return String(cString: host)
}
func hostPort(_ ss: sockaddr_storage) -> (String, UInt16) {
    var s = ss
    let h = withUnsafePointer(to: &s) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { numericHost($0) } }
    var port: UInt16 = 0
    if Int32(s.ss_family) == AF_INET { port = withUnsafePointer(to: &s) { $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) } } }
    else { port = withUnsafePointer(to: &s) { $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin6_port) } } }
    return (h, port)
}

struct IFAddr { let name: String; let addr: String; let mask: String; let v6: Bool; let index: UInt32 }
func interfaces() -> [IFAddr] {
    var out: [IFAddr] = []; var ifap: UnsafeMutablePointer<ifaddrs>? = nil
    guard getifaddrs(&ifap) == 0, let first = ifap else { return [] }
    defer { freeifaddrs(ifap) }
    var p: UnsafeMutablePointer<ifaddrs>? = first
    while let i = p {
        p = i.pointee.ifa_next
        guard let sa = i.pointee.ifa_addr else { continue }
        let fam = Int32(sa.pointee.sa_family)
        guard fam == AF_INET || fam == AF_INET6 else { continue }
        let flags = Int32(i.pointee.ifa_flags)
        guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
        let name = String(cString: i.pointee.ifa_name)
        let a = numericHost(sa).components(separatedBy: "%")[0]
        var mask = ""
        if fam == AF_INET, let nm = i.pointee.ifa_netmask {
            var sin = UnsafeRawPointer(nm).load(as: sockaddr_in.self); var buf = [CChar](repeating: 0, count: 16)
            inet_ntop(AF_INET, &sin.sin_addr, &buf, 16); mask = String(cString: buf)
        }
        out.append(IFAddr(name: name, addr: a, mask: mask, v6: fam == AF_INET6, index: if_nametoindex(i.pointee.ifa_name)))
    }
    return out
}
func bcastAddr(_ ip: String, _ mask: String) -> String? {
    var a = in_addr(), m = in_addr()
    guard inet_pton(AF_INET, ip, &a) == 1, inet_pton(AF_INET, mask, &m) == 1, m.s_addr != 0xFFFF_FFFF, m.s_addr != 0 else { return nil }
    var b = in_addr(s_addr: a.s_addr | ~m.s_addr); var buf = [CChar](repeating: 0, count: 16)
    inet_ntop(AF_INET, &b, &buf, 16); return String(cString: buf)
}
func sameNet(_ a: String, _ b: String, _ mask: String) -> Bool {
    var x = in_addr(), y = in_addr(), m = in_addr()
    guard inet_pton(AF_INET, a, &x) == 1, inet_pton(AF_INET, b, &y) == 1, inet_pton(AF_INET, mask, &m) == 1 else { return false }
    return (x.s_addr & m.s_addr) == (y.s_addr & m.s_addr)
}
func header(_ t: String, _ name: String) -> String? {
    for line in t.components(separatedBy: "\r\n") {
        if let c = line.firstIndex(of: ":"), line[..<c].trimmingCharacters(in: .whitespaces).lowercased() == name.lowercased() {
            return line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
    }
    return nil
}
func icmpEcho(id: UInt16, seq: UInt16, payload: Data) -> Data {
    var d = Data([8, 0, 0, 0, UInt8(id >> 8), UInt8(id & 0xff), UInt8(seq >> 8), UInt8(seq & 0xff)]); d.append(payload)
    let b = [UInt8](d); var sum: UInt32 = 0; var i = 0
    while i + 1 < b.count { sum += UInt32(b[i]) << 8 | UInt32(b[i + 1]); i += 2 }
    if i < b.count { sum += UInt32(b[i]) << 8 }
    while sum >> 16 != 0 { sum = (sum & 0xffff) + (sum >> 16) }
    let c = ~UInt16(sum); d[2] = UInt8(c >> 8); d[3] = UInt8(c & 0xff); return d
}
func dnsQuery(name: String, id: UInt16) -> Data {
    var d = Data([UInt8(id >> 8), UInt8(id & 0xff), 0, 0, 0, 1, 0, 0, 0, 0, 0, 0])
    for label in name.split(separator: ".") { let b = Array(label.utf8); d.append(UInt8(b.count)); d.append(contentsOf: b) }
    d.append(0); d.append(contentsOf: [0, 1, 0, 1]); return d
}
func dnsFirstA(_ d: [UInt8]) -> String? {
    guard d.count > 12 else { return nil }
    let qd = Int(d[4]) << 8 | Int(d[5]), an = Int(d[6]) << 8 | Int(d[7]); var i = 12
    func skipName() { while i < d.count { let l = Int(d[i]); if l == 0 { i += 1; return }; if l & 0xC0 == 0xC0 { i += 2; return }; i += l + 1 } }
    for _ in 0..<qd { skipName(); i += 4 }
    for _ in 0..<an {
        skipName(); guard i + 10 <= d.count else { return nil }
        let t = Int(d[i]) << 8 | Int(d[i + 1]), rl = Int(d[i + 8]) << 8 | Int(d[i + 9]); i += 10
        if t == 1 && rl == 4 && i + 4 <= d.count { return "\(d[i]).\(d[i+1]).\(d[i+2]).\(d[i+3])" }
        i += rl
    }
    return nil
}
func nbnsQuery(name: String, id: UInt16) -> Data {
    var n = Array(name.uppercased().utf8.prefix(15)); while n.count < 15 { n.append(0x20) }; n.append(0x00)
    var d = Data([UInt8(id >> 8), UInt8(id & 0xff), 0x01, 0x10, 0, 1, 0, 0, 0, 0, 0, 0, 0x20])
    for b in n { d.append(0x41 + (b >> 4)); d.append(0x41 + (b & 0x0F)) }
    d.append(0); d.append(contentsOf: [0x00, 0x20, 0x00, 0x01]); return d
}
func nbnsIPs(_ d: [UInt8]) -> [String] {
    // answer: header 12, name 34, type 2, class 2, ttl 4, rdlength 2, then 6-byte entries (flags 2 + IPv4)
    guard d.count >= 56, (d[2] & 0x80) != 0 else { return [] }
    let rdlen = Int(d[54]) << 8 | Int(d[55]); var out: [String] = []; var i = 56
    while i + 6 <= min(d.count, 56 + rdlen) { out.append("\(d[i+2]).\(d[i+3]).\(d[i+4]).\(d[i+5])"); i += 6 }
    return out
}
func wsdProbe(_ from: String) -> Data {
    Data(("<?xml version=\"1.0\" encoding=\"utf-8\"?><s:Envelope xmlns:s=\"http://www.w3.org/2003/05/soap-envelope\" xmlns:a=\"http://schemas.xmlsoap.org/ws/2004/08/addressing\" xmlns:d=\"http://schemas.xmlsoap.org/ws/2005/04/discovery\"><s:Header><a:Action>http://schemas.xmlsoap.org/ws/2005/04/discovery/Probe</a:Action><a:MessageID>urn:uuid:\(UUID().uuidString)</a:MessageID><a:To>urn:schemas-xmlsoap-org:ws:2005:04:discovery</a:To></s:Header><s:Body><d:Probe><d:Types>p2p:PeerFrom-\(from)</d:Types></d:Probe></s:Body></s:Envelope>").utf8)
}
func wsdMatch(_ from: String, _ ip: String, _ port: UInt16) -> Data {
    Data(("<?xml version=\"1.0\" encoding=\"utf-8\"?><s:Envelope xmlns:s=\"http://www.w3.org/2003/05/soap-envelope\" xmlns:a=\"http://schemas.xmlsoap.org/ws/2004/08/addressing\" xmlns:d=\"http://schemas.xmlsoap.org/ws/2005/04/discovery\"><s:Header><a:Action>http://schemas.xmlsoap.org/ws/2005/04/discovery/ProbeMatches</a:Action><a:MessageID>urn:uuid:\(UUID().uuidString)</a:MessageID></s:Header><s:Body><d:ProbeMatches><d:ProbeMatch><d:Types>p2p:PeerFrom-\(from)</d:Types><d:XAddrs>http://\(ip):\(port)/</d:XAddrs></d:ProbeMatch></d:ProbeMatches></s:Body></s:Envelope>").utf8)
}

// MARK: - cross-network helpers (DiffNet)

struct Cand { let ip: String; let port: UInt16; let type: String
    var json: [String: Any] { ["ip": ip, "port": Int(port), "type": type] } }
func v4type(_ ip: String) -> String {
    let p = ip.split(separator: ".").compactMap { Int($0) }; guard p.count == 4 else { return "host" }
    if p[0] == 100 && (64...127).contains(p[1]) { return "overlay" }
    if p[0] == 10 || (p[0] == 172 && (16...31).contains(p[1])) || (p[0] == 192 && p[1] == 168) || (p[0] == 169 && p[1] == 254) { return "host" }
    return "public"
}
func v6type(_ ip: String) -> String? {
    let l = ip.lowercased()
    if l.hasPrefix("fe8") || l.hasPrefix("fe9") || l.hasPrefix("fea") || l.hasPrefix("feb") || l == "::1" { return nil }
    if l.hasPrefix("fd7a:115c:a1e0") { return "overlay" }
    if l.hasPrefix("fc") || l.hasPrefix("fd") { return "host" }
    if l.hasPrefix("2001:0:") || l.hasPrefix("2001::") { return "teredo" }
    return "ipv6"
}
func resolveV4(_ host: String) -> String? {
    var hints = addrinfo(); hints.ai_family = AF_INET; hints.ai_socktype = SOCK_DGRAM
    var res: UnsafeMutablePointer<addrinfo>? = nil
    guard getaddrinfo(host, nil, &hints, &res) == 0, let r = res else { return nil }
    defer { freeaddrinfo(res) }
    return numericHost(r.pointee.ai_addr)
}
func stunParse(_ d: Data) -> (Data, (String, UInt16)?)? {
    let b = [UInt8](d)
    guard b.count >= 20, b[0] == 1, b[1] == 1, b[4] == 0x21, b[5] == 0x12, b[6] == 0xA4, b[7] == 0x42 else { return nil }
    let tx = Data(b[8..<20]); let len = Int(b[2]) << 8 | Int(b[3]); var i = 20; var res: (String, UInt16)? = nil
    while i + 4 <= min(b.count, 20 + len) {
        let t = Int(b[i]) << 8 | Int(b[i + 1]), l = Int(b[i + 2]) << 8 | Int(b[i + 3]), v = i + 4
        if v + l > b.count { break }
        if (t == 0x0020 || t == 0x8020), l >= 8, b[v + 1] == 1 {
            res = ("\(b[v+4] ^ 0x21).\(b[v+5] ^ 0x12).\(b[v+6] ^ 0xA4).\(b[v+7] ^ 0x42)", (UInt16(b[v + 2]) << 8 | UInt16(b[v + 3])) ^ 0x2112)
        } else if t == 0x0001, l >= 8, b[v + 1] == 1, res == nil {
            res = ("\(b[v+4]).\(b[v+5]).\(b[v+6]).\(b[v+7])", UInt16(b[v + 2]) << 8 | UInt16(b[v + 3]))
        }
        i = v + ((l + 3) & ~3)
    }
    return (tx, res)
}
func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xff)] }
func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)] }
func tagValue(_ s: String, _ tag: String) -> String? {
    guard let r1 = s.range(of: "<\(tag)>"), let r2 = s.range(of: "</\(tag)>", range: r1.upperBound..<s.endIndex) else { return nil }
    return String(s[r1.upperBound..<r2.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// "[if en0 wifi]" or "[if en0 wifi, bound]" inside a detail string -> "en0 wifi"
func ifaceOf(_ detail: String) -> String {
    guard let r = detail.range(of: "[if ", options: .backwards), let e = detail[r.upperBound...].firstIndex(of: "]") else { return "" }
    let s = String(detail[r.upperBound..<e])
    return s.components(separatedBy: ",")[0].trimmingCharacters(in: .whitespaces)
}

// MARK: - POSIX UDP socket (broadcast, multicast, link-local, one socket talking to many peers)

final class UDPSock {
    let fd: Int32; let family: Int32; var src: DispatchSourceRead?
    var onRecv: ((Data, String, UInt16) -> Void)?
    var lastErrno: Int32 = 0
    /// boundIf: interface index for IP_BOUND_IF / IPV6_BOUND_IF (traffic only on that interface), 0 = any
    init?(family: Int32, port: UInt16, broadcast: Bool = false, boundIf: UInt32 = 0, queue: DispatchQueue) {
        let fd = socket(family, SOCK_DGRAM, IPPROTO_UDP); if fd < 0 { return nil }
        self.fd = fd; self.family = family
        var one: Int32 = 1; let sz = socklen_t(MemoryLayout<Int32>.size)
        if boundIf != 0 {   // IP_BOUND_IF = 25, IPV6_BOUND_IF = 125
            var idx = boundIf
            _ = family == AF_INET ? setsockopt(fd, IPPROTO_IP, 25, &idx, 4) : setsockopt(fd, IPPROTO_IPV6, 125, &idx, 4)
        }
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sz); setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, sz)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sz)
        var bufSize: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufSize, sz); setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufSize, sz)
        if broadcast { setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, sz) }
        var rc: Int32
        if family == AF_INET {
            var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
            a.sin_port = port.bigEndian; a.sin_addr = in_addr(s_addr: 0)
            rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        } else {
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, sz)
            var a = sockaddr_in6(); a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size); a.sin6_family = sa_family_t(AF_INET6)
            a.sin6_port = port.bigEndian; a.sin6_addr = in6addr_any
            rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
        }
        if rc != 0 { Darwin.close(fd); return nil }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        s.setEventHandler { [weak self] in self?.drain() }
        s.setCancelHandler { Darwin.close(fd) }
        s.resume(); src = s
    }
    private func drain() {
        var buf = [UInt8](repeating: 0, count: 65536); let cap = buf.count
        while true {
            var ss = sockaddr_storage(); var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = withUnsafeMutablePointer(to: &ss) { p in p.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, cap, 0, $0, &len) } }
            if n <= 0 { break }
            let (h, pt) = hostPort(ss)
            onRecv?(Data(buf[0..<n]), h, pt)
        }
    }
    @discardableResult func send(_ data: Data, host: String, port: UInt16) -> Bool {
        var hints = addrinfo(); hints.ai_flags = AI_NUMERICHOST; hints.ai_family = family; hints.ai_socktype = SOCK_DGRAM
        var res: UnsafeMutablePointer<addrinfo>? = nil
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let r = res else { return false }
        defer { freeaddrinfo(res) }
        let n = data.withUnsafeBytes { b in sendto(fd, b.baseAddress, data.count, 0, r.pointee.ai_addr, r.pointee.ai_addrlen) }
        if n < 0 { lastErrno = errno }
        return n >= 0
    }
    @discardableResult func joinV4(_ group: String, _ iface: String) -> Bool {
        var m = ip_mreq(); inet_pton(AF_INET, group, &m.imr_multiaddr); inet_pton(AF_INET, iface, &m.imr_interface)
        return setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &m, socklen_t(MemoryLayout<ip_mreq>.size)) == 0
    }
    @discardableResult func joinV6(_ group: String, _ ifindex: UInt32) -> Bool {
        var m = ipv6_mreq(); inet_pton(AF_INET6, group, &m.ipv6mr_multiaddr); m.ipv6mr_interface = ifindex
        return setsockopt(fd, IPPROTO_IPV6, IPV6_JOIN_GROUP, &m, socklen_t(MemoryLayout<ipv6_mreq>.size)) == 0
    }
    func setMcastIfV4(_ iface: String) { var a = in_addr(); inet_pton(AF_INET, iface, &a); setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &a, socklen_t(MemoryLayout<in_addr>.size)) }
    func setMcastIfV6(_ idx: UInt32) { var i = idx; setsockopt(fd, IPPROTO_IPV6, IPV6_MULTICAST_IF, &i, 4) }
    func shutdown() { src?.cancel(); src = nil }
}

/// The Wi-Fi network's public IPv4: one STUN binding request over Wi-Fi only; nil when nothing
/// answers within 1.5 s. Called on every Wi-Fi path change, so the PC keys its cache by network
/// identity (subnet plus public address), not by subnet alone.
public func wifiPublicIPv4(_ done: @escaping (String?) -> Void) {
    let p = NWParameters.udp
    p.requiredInterfaceType = .wifi
    let c = NWConnection(host: "stun.l.google.com", port: 19302, using: p)
    let tx = Data((0..<12).map { _ in UInt8.random(in: 0...255) })
    var req = Data([0x00, 0x01, 0x00, 0x00, 0x21, 0x12, 0xA4, 0x42])
    req.append(tx)
    let q = DispatchQueue(label: "linkprobe.wifiid")
    var finished = false
    let finish: (String?) -> Void = { ip in
        q.async {
            if finished { return }
            finished = true
            c.cancel()
            done(ip)
        }
    }
    c.stateUpdateHandler = { st in
        switch st {
        case .ready:
            c.send(content: req, completion: .contentProcessed { _ in })
            c.receiveMessage { d, _, _, _ in
                if let d, let r = stunParse(d), r.0 == tx { finish(r.1?.0) } else { finish(nil) }
            }
        case .failed, .cancelled: finish(nil)
        default: break
        }
    }
    c.start(queue: q)
    q.asyncAfter(deadline: .now() + 1.5) { finish(nil) }
}
