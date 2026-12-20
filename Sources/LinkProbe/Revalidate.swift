import Foundation
import Network
import Darwin
import LinkProbeCore

/// Result of checking the stored link without the cable.
public enum Revalidation: Equatable, Sendable {
    /// a PING over the stored method got the PC's PONG
    case ok(method: String, rttMs: Double, via: String)
    /// a same-network link, but the phone is on another network (or not on Wi-Fi)
    case networkChanged(String)
    /// the network looks right but the PC did not answer
    case unreachable(String)
    /// the method can't be checked alone (WebRTC needs a new offer/answer, ICMP and the birthday
    /// spray have no fixed path); run the full probe with the cable
    case needsReprobe(String)
    case noStoredLink
}

/// Speaks the probe's PING/PONG with the stored tokens: the PC side must keep answering on the
/// stored ports with the token it had during the probe (the stored `peerToken`).
final class RevalidateEngine: EngineBase {
    let link: StoredLink
    var wifi: NWInterface?

    init(link: StoredLink) {
        self.link = link
        super.init(set: link.set, token: link.phoneToken)
        peerKey = keyFor(link.peerToken)
    }
    override var pin: String { link.pin }
    override func params(_ p: NWParameters) -> NWParameters {
        guard link.set == .same else { return p }
        p.requiredInterfaceType = .wifi
        p.prohibitedInterfaceTypes = [.cellular, .wiredEthernet, .loopback, .other]
        p.includePeerToPeer = false
        if let w = wifi { p.requiredInterface = w }
        return p
    }

    /// "1.2.3.4:5", "[fe80::1%en0]:5", "host.local" (port from the stored ports), "ws://..." stays whole
    func hostPort(defaultKey: String) -> (String, UInt16)? {
        var a = link.addr
        if let r = a.range(of: " <- ") { a = String(a[..<r.lowerBound]) }
        if a.hasPrefix("[") , let close = a.firstIndex(of: "]") {
            let h = String(a[a.index(after: a.startIndex)..<close])
            let rest = a[a.index(after: close)...]
            let p = rest.hasPrefix(":") ? UInt16(rest.dropFirst()) : nil
            return (h, p ?? UInt16(link.peerPorts[defaultKey] ?? 0))
        }
        let parts = a.split(separator: ":")
        if parts.count == 2, let p = UInt16(parts[1]) { return (String(parts[0]), p) }
        if parts.count == 1, !a.isEmpty, let p = link.peerPorts[defaultKey] { return (a, UInt16(p)) }
        return nil
    }

    func check(_ done: @escaping (Revalidation) -> Void) {
        let m = link.method
        let start = nowMs()
        func finish(_ v: String?, _ e: String?) {
            if let v = v { done(.ok(method: m, rttMs: nowMs() - start, via: v)) }
            else { done(.unreachable("\(m) to \(link.addr): \(e ?? "no PONG")")) }
        }
        let streamTCP: Set<String> = ["tcp", "tcp6ll", "tcp6", "tfo", "mdnsname", "llmnr", "netbios", "ssdp", "wsd",
                                      "tcp-host", "tcp-public", "tcp-overlay", "tcp-ipv6", "tcp-teredo", "tcp-pp", "tcp-upnp",
                                      "tcp-natpmp", "tcp-pcp", "tcp-simopen", "tcp-lowttl"]
        let udpLike: Set<String> = ["udp", "udp6ll", "udp6", "bcast", "dbcast", "mcast4", "mcast6", "udp-host", "udp-public",
                                    "udp-overlay", "udp-ipv6", "udp-teredo", "udp-srflx", "udp-upnp", "udp-natpmp", "udp-pcp", "udp-predict"]
        switch m {
        case "webrtc", "webrtcu": done(.needsReprobe("WebRTC needs a fresh offer and answer from the PC")); return
        case "icmp": done(.needsReprobe("ICMP has no PING/PONG path without the PC side elevated")); return
        case "udp-birthday": done(.needsReprobe("the birthday spray has no fixed port pair")); return
        case "ws", "wss":
            let url = link.addr.hasPrefix("ws") ? String(link.addr.split(separator: " ")[0]) : ""
            guard !url.isEmpty else { done(.unreachable("no WebSocket URL stored")); return }
            wsPing(m, url: url, tls: m == "wss", done: finish); return
        case "bonjour":
            if let hp = hostPort(defaultKey: "bonjour"), inet_addr(hp.0) != INADDR_NONE || hp.0.contains(":") {
                streamPing(m, ep(hp.0, hp.1), .tcp, label: hp.0, timeout: 4, done: finish)
            } else {
                let name = link.addr.split(separator: " ")[0]
                streamPing(m, .service(name: String(name), type: SameNetEngine.bonjourType, domain: "local.", interface: nil), .tcp,
                           label: String(name), timeout: 5, done: finish)
            }
            return
        default: break
        }
        let key: String
        switch m {
        case "tls": key = "tls"; case "quic", "quicdg": key = "quic"; case "http": key = "http"; case "https": key = "https"
        case "tfo": key = "tfo"; case "quic-punch": key = "quic"
        default: key = udpLike.contains(m) ? "udp" : "tcp"
        }
        guard let (h, p) = hostPort(defaultKey: key) else { done(.unreachable("no address stored for \(m)")); return }
        if streamTCP.contains(m) {
            streamPing(m, ep(h, p), .tcp, label: h, timeout: 4, done: finish)
        } else if m == "tls" {
            streamPing(m, ep(h, p), tlsParams(), label: h, timeout: 4, done: finish)
        } else if m == "quic" || m == "quic-punch" {
            streamPing(m, ep(h, p), NWParameters(quic: quicOptions()), label: h, timeout: 4, done: finish)
        } else if m == "http" || m == "https" {
            httpPing(m, h, p, tls: m == "https", done: finish)
        } else if m == "quicdg" {
            let c = NWConnection(to: ep(h, p), using: params(NWParameters(quic: quicDatagramOptions())))
            var over = false
            func end(_ v: String?, _ e: String?) { if over { return }; over = true; c.cancel(); finish(v, e) }
            c.stateUpdateHandler = { st in
                switch st {
                case .ready:
                    self.msgReceive(c, via: "quic-datagram \(h) [\(self.ifTag(c))]") { _ in }
                    self.ping(m, timeout: 4, interval: 0.4, send: { c.send(content: Data($0.utf8), completion: .contentProcessed { _ in }) }) { v in end(v, v == nil ? "no PONG datagram" : nil) }
                case .failed(let e), .waiting(let e): end(nil, "\(e)")
                default: break
                }
            }
            c.start(queue: q)
            q.asyncAfter(deadline: .now() + 6) { end(nil, "timeout") }
        } else if udpLike.contains(m) {
            let fam = h.contains(":") ? AF_INET6 : AF_INET
            // the different-network ones send from the probe's port so a punched NAT mapping still fits
            let local: UInt16 = link.set == .diff ? UInt16(link.phonePorts["udp"] ?? 0) : 0
            let bound = link.set == .same ? (wifi.map { if_nametoindex($0.name) } ?? 0) : 0
            guard let s = UDPSock(family: fam, port: local, boundIf: bound, queue: q) ?? UDPSock(family: fam, port: 0, boundIf: bound, queue: q) else {
                done(.unreachable("no UDP socket")); return
            }
            keep.append(s)
            s.onRecv = { [weak self] d, from, _ in self?.dispatch(String(decoding: d, as: UTF8.self), via: "udp \(from) [if \(self?.wifi?.name ?? "?")]") { _ in } }
            ping(m, timeout: 4, interval: 0.4, send: { _ = s.send(Data($0.utf8), host: h, port: p) }) { v in s.shutdown(); finish(v, v == nil ? "no PONG" : nil) }
        } else {
            done(.needsReprobe("\(m) can't be checked alone"))
        }
    }
}

/// The Wi-Fi interface right now (nil when not on Wi-Fi). Blocks up to 2 s; call off the main thread.
func currentWifiInterface() -> NWInterface? {
    let mon = NWPathMonitor(requiredInterfaceType: .wifi)
    let sem = DispatchSemaphore(value: 0)
    var found: NWInterface?, first = true
    mon.pathUpdateHandler = { path in
        if first { first = false; if path.status == .satisfied { found = path.availableInterfaces.first { $0.type == .wifi } }; sem.signal() }
    }
    mon.start(queue: DispatchQueue(label: "com.tetherly.dev.linkprobe.reval.mon"))
    _ = sem.wait(timeout: .now() + 2)
    mon.cancel()
    return found
}

func revalidateLink(_ link: StoredLink) async -> Revalidation {
    await withCheckedContinuation { (cont: CheckedContinuation<Revalidation, Never>) in
        DispatchQueue.global().async {
            let wifi = currentWifiInterface()
            if link.set == .same {
                guard let w = wifi else { cont.resume(returning: .networkChanged("not on Wi-Fi")); return }
                let now = currentNetwork(interface: "\(w.name) wifi")
                if !now.sameNetwork(as: link.network) {
                    cont.resume(returning: .networkChanged("on subnet \(now.subnet.isEmpty ? "?" : now.subnet), the link was made on \(link.network.subnet)"))
                    return
                }
            }
            let e = RevalidateEngine(link: link)
            e.wifi = wifi
            e.q.async {
                var resumed = false
                e.check { r in
                    e.q.async {
                        if resumed { return }; resumed = true
                        e.stop()
                        cont.resume(returning: r)
                    }
                }
                e.q.asyncAfter(deadline: .now() + 12) {
                    if resumed { return }; resumed = true
                    e.stop()
                    cont.resume(returning: .unreachable("no answer within 12 s"))
                }
            }
        }
    }
}

/// What the phone's network path looks like right now: on cellular only (no Wi-Fi, so no
/// same-network link can work) and the Wi-Fi subnet. The SSID is not readable without the
/// wifi-info entitlement, so the subnet is what recognises a network. `NWPathMonitor` is iOS 12
/// or later. Blocks up to 2 s; call off the main thread.
struct PathInfo: Equatable {
    var onCellular: Bool
    var wifiSubnet: String?
}

/// The IPv4 subnet of the Wi-Fi interface ("192.168.1.0/24"), nil when it has none.
public func currentWifiSubnet() -> String? {
    guard let w = interfaces().first(where: { $0.name == "en0" && !$0.v6 }) else { return nil }
    let s = cidrSubnet(w.addr, w.mask)
    return s.isEmpty ? nil : s
}

func currentPathInfo() -> PathInfo {
    let mon = NWPathMonitor()
    let sem = DispatchSemaphore(value: 0)
    var wifi = false, cellular = false, first = true
    mon.pathUpdateHandler = { path in
        if first {
            first = false
            if path.status == .satisfied { wifi = path.usesInterfaceType(.wifi); cellular = path.usesInterfaceType(.cellular) }
            sem.signal()
        }
    }
    mon.start(queue: DispatchQueue(label: "com.tetherly.dev.linkprobe.path.mon"))
    _ = sem.wait(timeout: .now() + 2)
    mon.cancel()
    return PathInfo(onCellular: !wifi && cellular, wifiSubnet: wifi ? currentWifiSubnet() : nil)
}
