// Different-network methods (port of p2pcommtest DiffNet). The phone may be on Wi-Fi or cellular.
// STUN against two servers (NAT type, port delta), NAT-PMP + PCP + UPnP-IGD port mapping, then for
// the run window in parallel: UDP to every PC candidate (host/public/overlay/ipv6/teredo/srflx/upnp/
// natpmp/pcp), port prediction, birthday spraying, TCP to every candidate, TCP simultaneous open,
// QUIC over a punched UDP path, and WebRTC ICE data channels (with STUN servers).
// Without com.apple.developer.networking.multicast the phone's own UPnP discovery reports
// "not available: needs entitlement ..."; NAT-PMP, PCP, STUN and all punching still work.

import Foundation
import Network
import Darwin
import LinkProbeCore

final class DiffNetEngine: EngineBase {
    static let ports: [String: UInt16] = LinkWire.diffPorts
    static let stunServers: [(String, UInt16)] = [("stun.l.google.com", 19302), ("stun.cloudflare.com", 3478), ("stun1.l.google.com", 19302)]
    static let ctypes = ["host", "public", "overlay", "ipv6", "teredo"]
    static let methods: [String] = ctypes.map { "udp-\($0)" } + ["udp-srflx", "udp-upnp", "udp-natpmp", "udp-pcp", "udp-predict", "udp-birthday"]
        + ctypes.map { "tcp-\($0)" } + ["tcp-pp", "tcp-upnp", "tcp-natpmp", "tcp-pcp", "tcp-simopen", "tcp-lowttl", "quic-punch", "webrtc", "webrtcu"]
    static let entMulticast = "not available: needs entitlement com.apple.developer.networking.multicast"
    var PORTS: [String: UInt16] { DiffNetEngine.ports }

    var stunPending: [Data: ((String, UInt16)?) -> Void] = [:]
    var ifs: [IFAddr] = []
    var u4: UDPSock?, u6: UDPSock?
    var stunIPs: [(String, UInt16)] = []
    var nat: [String: Any] = [:]
    var setupInfo: [(String, String)] = []
    var cands: [String: [Cand]] = ["udp": [], "tcp": [], "quic": []]
    let rtc: RTCBridge
    var rtcOpen = Set<String>(), rtcOffer: String?
    /// the WebRTC offer once gathered: it goes to the PC on its own, never holding the blob up
    var onOffer: ((String) -> Void)?
    var punchWindow: Double = 60
    private var booted = false, setupDone = false

    init() {
        rtc = RTCBridge(eventQueue: DispatchQueue(label: "linkprobe.diff.rtc"))
        super.init(set: .diff)
    }

    // ---------- lifecycle
    func boot(ready: @escaping ([String: Any]) -> Void) {
        q.async {
            if self.booted { self.waitFor(30, { self.setupDone }) { ready(self.myInfo()); if let o = self.rtcOffer { self.onOffer?(o) } }; return }
            self.booted = true
            self.say("different networks, token \(self.token.prefix(8))...")
            self.ifs = interfaces()
            for i in self.ifs { self.say("iface \(i.name) \(i.addr) \(i.mask)") }
            self.u4 = UDPSock(family: AF_INET, port: self.PORTS["udp"]!, queue: self.q)
            self.u6 = UDPSock(family: AF_INET6, port: self.PORTS["udp"]!, queue: self.q)
            for s in [self.u4, self.u6] {
                s?.onRecv = { [weak self, weak s] d, h, p in self?.udpIn(d, h, p, s) }
                if let s = s { self.keep.append(s) }
            }
            let tp = NWParameters.tcp; tp.allowLocalEndpointReuse = true; tp.includePeerToPeer = false
            do {
                let l = try NWListener(using: tp, on: Network.NWEndpoint.Port(rawValue: self.PORTS["tcp"]!)!)
                l.newConnectionHandler = { c in
                    var handed = false
                    c.stateUpdateHandler = { st in
                        if case .ready = st, !handed { handed = true; self.readLines(c, via: "tcp-in \(c.endpoint) [\(self.ifTag(c))]") }
                        if case .failed = st { c.cancel() }
                    }
                    c.start(queue: self.q)
                }
                l.stateUpdateHandler = { [weak self] st in if case .failed(let e) = st { self?.say("[srv] tcp listener failed \(e)") } }
                l.start(queue: self.q); self.keep.append(l)
            } catch { self.say("[srv] tcp listener error \(error)") }
            self.rtc.onEvent = { [weak self] e in self?.q.async { self?.rtcEvent(e) } }
            self.say("gathering: STUN, NAT type, NAT-PMP, PCP, UPnP-IGD ... (about 10 s)")
            DispatchQueue.global().async {
                self.setup()
                self.q.async {
                    // the candidates go now: the offer follows when gathered
                    self.setupDone = true
                    ready(self.myInfo())
                }
            }
        }
    }
    /// tag for UDP replies: the local interface whose subnet holds the sender, else "?"
    func udpTag(_ h: String) -> String {
        if let i = ifs.first(where: { !$0.v6 && sameNet($0.addr, h, $0.mask) }) { return "if \(i.name) \(i.name.hasPrefix("pdp_ip") ? "cellular" : "wifi")" }
        return "if ?"
    }
    func udpIn(_ d: Data, _ h: String, _ p: UInt16, _ s: UDPSock?) {
        if let sp = stunParse(d) { if let cb = stunPending.removeValue(forKey: sp.0) { cb(sp.1) }; return }
        dispatch(String(decoding: d, as: UTF8.self), via: "udp \(h):\(p) [\(udpTag(h))]") { r in _ = s?.send(Data(r.utf8), host: h, port: p) }
    }

    // ---------- STUN / port mapping (run on a background thread, synchronous helpers)
    func stunQuery(_ sock: UDPSock, server: (String, UInt16), done: @escaping ((String, UInt16)?) -> Void) {
        let tx = Data((0..<12).map { _ in UInt8.random(in: 0...255) })
        var req = Data([0x00, 0x01, 0x00, 0x00, 0x21, 0x12, 0xA4, 0x42]); req.append(tx)
        var finished = false
        stunPending[tx] = { r in if finished { return }; finished = true; done(r) }
        for i in 0..<3 { q.asyncAfter(deadline: .now() + Double(i) * 0.8) { if !finished { _ = sock.send(req, host: server.0, port: server.1) } } }
        q.asyncAfter(deadline: .now() + 3) { if !finished { finished = true; self.stunPending[tx] = nil; done(nil) } }
    }
    func stunSync(_ s: UDPSock?, _ server: (String, UInt16)) -> (String, UInt16)? {
        guard let s = s else { return nil }
        let sem = DispatchSemaphore(value: 0); var res: (String, UInt16)? = nil
        q.async { self.stunQuery(s, server: server) { r in res = r; sem.signal() } }
        _ = sem.wait(timeout: .now() + 4); return res
    }
    func udpRequest(_ host: String, _ port: UInt16, _ payload: Data, tries: Int = 2, timeout: Double = 1.0) -> [UInt8]? {
        guard let s = UDPSock(family: AF_INET, port: 0, queue: q) else { return nil }
        defer { s.shutdown() }
        let sem = DispatchSemaphore(value: 0); var got: [UInt8]? = nil
        q.sync { s.onRecv = { d, h, _ in if got == nil && h == host { got = [UInt8](d); sem.signal() } } }
        for _ in 0..<tries { _ = s.send(payload, host: host, port: port); if sem.wait(timeout: .now() + timeout) == .success { return q.sync { got } } }
        return nil
    }
    func httpSync(_ host: String, _ port: UInt16, method: String, path: String, headers: [String: String] = [:], body: Data = Data()) -> (Int, String)? {
        let sem = DispatchSemaphore(value: 0); var res: (Int, String)? = nil
        q.async { self.httpRequest(host: host, port: port, tls: false, method: method, path: path, headers: headers, body: body, timeout: 5) { st, b, _, _ in if let b = b { res = (st, b) }; sem.signal() } }
        _ = sem.wait(timeout: .now() + 7); return res
    }
    func gatewayGuesses() -> [String] {
        var g: [String] = []
        for i in ifs where !i.v6 && i.name == "en0" {
            var a = in_addr(), m = in_addr()
            guard inet_pton(AF_INET, i.addr, &a) == 1, inet_pton(AF_INET, i.mask, &m) == 1 else { continue }
            let net = UInt32(bigEndian: a.s_addr & m.s_addr), bc = UInt32(bigEndian: a.s_addr | ~m.s_addr)
            for v in [net &+ 1, bc &- 1] {
                var x = in_addr(s_addr: v.bigEndian); var buf = [CChar](repeating: 0, count: 16)
                inet_ntop(AF_INET, &x, &buf, 16); g.append(String(cString: buf))
            }
        }
        return g
    }
    typealias Mapping = (proto: String, port: UInt16, eip: String, eport: UInt16)
    func natpmp(_ gw: String, _ maps: [(String, UInt16)]) -> (String, [Mapping]) {
        guard let r = udpRequest(gw, 5351, Data([0, 0])), r.count >= 12, r[1] == 128, r[2] == 0, r[3] == 0 else { return ("no NAT-PMP response from \(gw)", []) }
        let ext = "\(r[8]).\(r[9]).\(r[10]).\(r[11])"; var got: [Mapping] = []
        for (proto, port) in maps {
            let op: UInt8 = proto == "udp" ? 1 : 2
            var rb: [UInt8] = [0, op, 0, 0]; rb += be16(port); rb += be16(port); rb += be32(3600)
            if let m = udpRequest(gw, 5351, Data(rb)), m.count >= 16, m[2] == 0, m[3] == 0 {
                got.append((proto, port, ext, UInt16(m[10]) << 8 | UInt16(m[11])))
            }
        }
        return ("gw \(gw) external \(ext); " + (got.isEmpty ? "mapping refused" : got.map { "\($0.proto)/\($0.port)->\($0.eport)" }.joined(separator: ", ")), got)
    }
    func pcp(_ gw: String, _ local: String, _ maps: [(String, UInt16)]) -> (String, [Mapping]) {
        var a = in_addr(); inet_pton(AF_INET, local, &a)
        let ipb: [UInt8] = withUnsafeBytes(of: &a.s_addr) { Array($0) }
        var got: [Mapping] = []; var last = "no PCP response from \(gw)"
        for (proto, port) in maps {
            var req: [UInt8] = [2, 1, 0, 0]
            req += be32(3600)
            req += [UInt8](repeating: 0, count: 10); req += [0xff, 0xff]; req += ipb          // client IP (IPv4-mapped)
            req += (0..<12).map { _ in UInt8.random(in: 0...255) }                           // MAP nonce
            let protoNum: UInt8 = proto == "udp" ? 17 : 6
            req += [protoNum, 0, 0, 0]; req += be16(port); req += be16(port)
            req += [UInt8](repeating: 0, count: 10); req += [0xff, 0xff, 0, 0, 0, 0]       // suggested external IP ::ffff:0.0.0.0
            guard let r = udpRequest(gw, 5351, Data(req)) else { continue }
            if r.count >= 60, r[0] == 2, r[1] == 0x81, r[3] == 0 {
                got.append((proto, port, "\(r[56]).\(r[57]).\(r[58]).\(r[59])", UInt16(r[42]) << 8 | UInt16(r[43])))
            } else { last = "PCP result code \(r.count > 3 ? Int(r[3]) : -1) (version \(r.first ?? 0))" }
        }
        return (got.isEmpty ? last : got.map { "\($0.proto)/\($0.port)->\($0.eip):\($0.eport)" }.joined(separator: ", "), got)
    }
    func upnp(_ local: String, _ maps: [(String, UInt16)]) -> (String, [Mapping]) {
        guard let s = UDPSock(family: AF_INET, port: 0, queue: q) else { return ("socket", []) }
        var locs: [String] = []; var refused = false
        q.sync { s.onRecv = { d, _, _ in if let l = header(String(decoding: d, as: UTF8.self), "LOCATION"), !locs.contains(l) { locs.append(l) } } }
        for st in ["urn:schemas-upnp-org:device:InternetGatewayDevice:1", "urn:schemas-upnp-org:service:WANIPConnection:1",
                   "urn:schemas-upnp-org:service:WANIPConnection:2", "urn:schemas-upnp-org:service:WANPPPConnection:1"] {
            if !s.send(Data("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: \(st)\r\n\r\n".utf8), host: "239.255.255.250", port: 1900),
               [EHOSTUNREACH, EPERM, EACCES, ENETUNREACH].contains(s.lastErrno) { refused = true }
        }
        if refused { s.shutdown(); return ("UPnP discovery \(DiffNetEngine.entMulticast)", []) }
        Thread.sleep(forTimeInterval: 2.5)
        let found = q.sync { locs }; s.shutdown()
        if found.isEmpty { return ("no UPnP IGD answered (needs multicast entitlement, or UPnP off)", []) }
        for loc in found {
            guard let u = URL(string: loc), let h = u.host, let desc = httpSync(h, UInt16(u.port ?? 80), method: "GET", path: u.path.isEmpty ? "/" : u.path) else { continue }
            let xml = desc.1
            for chunk in xml.components(separatedBy: "<service>").dropFirst() {
                guard let st = tagValue(chunk, "serviceType"), st.contains("WANIPConnection") || st.contains("WANPPPConnection"),
                      var ctrl = tagValue(chunk, "controlURL") else { continue }
                var ch = h, cp = UInt16(u.port ?? 80)
                if ctrl.hasPrefix("http"), let cu = URL(string: ctrl) { ch = cu.host ?? h; cp = UInt16(cu.port ?? 80); ctrl = cu.path }
                if !ctrl.hasPrefix("/") { ctrl = "/" + ctrl }
                func soap(_ action: String, _ args: String) -> (Int, String)? {
                    let body = "<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body><u:\(action) xmlns:u=\"\(st)\">\(args)</u:\(action)></s:Body></s:Envelope>"
                    return httpSync(ch, cp, method: "POST", path: ctrl, headers: ["Content-Type": "text/xml; charset=\"utf-8\"", "SOAPAction": "\"\(st)#\(action)\""], body: Data(body.utf8))
                }
                let ext = soap("GetExternalIPAddress", "").flatMap { tagValue($0.1, "NewExternalIPAddress") }
                var got: [Mapping] = []; var notes: [String] = []
                for (proto, port) in maps {
                    let args = "<NewRemoteHost></NewRemoteHost><NewExternalPort>\(port)</NewExternalPort><NewProtocol>\(proto.uppercased())</NewProtocol><NewInternalPort>\(port)</NewInternalPort><NewInternalClient>\(local)</NewInternalClient><NewEnabled>1</NewEnabled><NewPortMappingDescription>tetherly</NewPortMappingDescription><NewLeaseDuration>3600</NewLeaseDuration>"
                    if let r = soap("AddPortMapping", args), r.0 == 200, let e = ext { got.append((proto, port, e, port)); notes.append("\(proto)/\(port) ok") }
                    else { notes.append("\(proto)/\(port) refused") }
                }
                return ("IGD \(h) external \(ext ?? "?"): " + notes.joined(separator: ", "), got)
            }
        }
        return ("IGD found but no usable WAN service", [])
    }
    func setup() {
        var servers: [(String, UInt16)] = []
        for (h, p) in DiffNetEngine.stunServers { if let ip = resolveV4(h), !servers.contains(where: { $0.0 == ip }) { servers.append((ip, p)) } }
        var mA: (String, UInt16)? = nil, mB: (String, UInt16)? = nil, mQ: (String, UInt16)? = nil
        if !servers.isEmpty { mA = stunSync(u4, servers[0]) }
        if servers.count > 1 { mB = stunSync(u4, servers[1]) }
        if !servers.isEmpty, let qs = UDPSock(family: AF_INET, port: PORTS["quic"]!, queue: q) {
            q.sync { qs.onRecv = { [weak self] d, _, _ in if let sp = stunParse(d), let cb = self?.stunPending.removeValue(forKey: sp.0) { cb(sp.1) } } }
            mQ = stunSync(qs, servers[0]); qs.shutdown()
        }
        var type = "unknown (STUN failed: UDP blocked?)", delta = 0
        if let a = mA, let b = mB { delta = Int(b.1) - Int(a.1); type = delta == 0 ? "cone (endpoint-independent mapping)" : "symmetric (port delta \(delta))" }
        var mapA: Any = NSNull(), mapB: Any = NSNull()
        if let a = mA { mapA = [a.0, Int(a.1)] as [Any] }
        if let b = mB { mapB = [b.0, Int(b.1)] as [Any] }
        let preserved: Bool = mA?.1 == PORTS["udp"]!
        let natD: [String: Any] = ["mapA": mapA, "mapB": mapB, "type": type, "delta": delta, "preserved": preserved]
        var info: [(String, String)] = [("stun", "A=\(mA.map { "\($0.0):\($0.1)" } ?? "-") B=\(mB.map { "\($0.0):\($0.1)" } ?? "-") quic=\(mQ.map { "\($0.0):\($0.1)" } ?? "-")"),
                                        ("nat", "\(type); port preserved=\(preserved)")]
        let local = ifs.first(where: { !$0.v6 && $0.name == "en0" })?.addr ?? ""
        let maps: [(String, UInt16)] = [("udp", PORTS["udp"]!), ("tcp", PORTS["tcp"]!), ("udp", PORTS["quic"]!)]
        var allMaps: [String: [Mapping]] = [:]
        if local.isEmpty {
            info.append(("mapping", "not on Wi-Fi (cellular NATs don't offer NAT-PMP/PCP/UPnP)"))
        } else {
            var pmpNote = "no gateway answered", pcpNote = "no gateway answered"
            for gw in gatewayGuesses() {
                let r = natpmp(gw, maps); if !r.1.isEmpty || !r.0.hasPrefix("no ") { pmpNote = r.0; allMaps["natpmp"] = r.1; break }
            }
            for gw in gatewayGuesses() {
                let r = pcp(gw, local, maps); if !r.1.isEmpty || !r.0.hasPrefix("no ") { pcpNote = r.0; allMaps["pcp"] = r.1; break }
            }
            let u = upnp(local, maps); allMaps["upnp"] = u.1
            info += [("natpmp", pmpNote), ("pcp", pcpNote), ("upnp", u.0)]
        }
        q.sync {
            self.stunIPs = servers; self.nat = natD; self.setupInfo = info
            func add(_ k: String, _ c: Cand) { if !(self.cands[k]!.contains { $0.ip == c.ip && $0.port == c.port && $0.type == c.type }) { self.cands[k]!.append(c) } }
            for i in self.ifs {
                if i.v6 { if let t = v6type(i.addr) { add("udp", Cand(ip: i.addr, port: self.PORTS["udp"]!, type: t)); add("tcp", Cand(ip: i.addr, port: self.PORTS["tcp"]!, type: t)) } }
                else { let t = v4type(i.addr); add("udp", Cand(ip: i.addr, port: self.PORTS["udp"]!, type: t)); add("tcp", Cand(ip: i.addr, port: self.PORTS["tcp"]!, type: t)) }
            }
            if let a = mA { add("udp", Cand(ip: a.0, port: a.1, type: "srflx")); add("tcp", Cand(ip: a.0, port: self.PORTS["tcp"]!, type: "pp")) }
            if let m = mQ { add("quic", Cand(ip: m.0, port: m.1, type: "srflx")) }
            for (typ, list) in allMaps { for m in list {
                let kind = m.proto == "tcp" ? "tcp" : (m.port == self.PORTS["quic"]! ? "quic" : "udp")
                add(kind, Cand(ip: m.eip, port: m.eport, type: typ)) } }
            for (k, v) in info { self.say("[setup] \(k): \(v)") }
            for k in ["udp", "tcp", "quic"] { self.say("[cands] \(k): " + self.cands[k]!.map { "\($0.type) \($0.ip):\($0.port)" }.joined(separator: ", ")) }
            self.q.asyncAfter(deadline: .now() + 15) { self.keepalive() }
        }
        rtc.makeOffer(iceServers: [["urls": "stun:stun.l.google.com:19302"], ["urls": "stun:stun.cloudflare.com:3478"]])
    }
    func keepalive() {
        guard alive else { return }
        if let s = u4, let srv = stunIPs.first { _ = s.send(Data([0, 1, 0, 0, 0x21, 0x12, 0xA4, 0x42] + (0..<12).map { _ in UInt8.random(in: 0...255) }), host: srv.0, port: srv.1) }
        q.asyncAfter(deadline: .now() + 15) { self.keepalive() }
    }
    func myInfo() -> [String: Any] {
        var o: [String: Any] = ["t": "info", "from": me, "token": token, "host": ProcessInfo.processInfo.hostName, "nat": nat,
                                "cands": cands.mapValues { list in list.map { $0.json } }]
        return o
    }
    func setAnswer(_ sdp: String) { q.async { self.rtc.setAnswer(sdp) } }
    func setPeer(_ o: [String: Any]) {
        q.async {
            guard o["from"] as? String == self.peerName, let tok = o["token"] as? String else { self.say("different-network blob from the PC has no token"); return }
            self.peer = o; self.peerKey = keyFor(tok)
            self.say("PC different-network info. Its NAT: \((o["nat"] as? [String: Any])?["type"] ?? "?")")
            if let a = o["rtc_answer"] as? String, !a.isEmpty { self.rtc.setAnswer(a) }
        }
    }

    // ---------- WebRTC
    func rtcEvent(_ e: [String: Any]) {
        switch e["ev"] as? String ?? "" {
        case "offer": rtcOffer = e["sdp"] as? String; if let s = rtcOffer { onOffer?(s) }
        case "open": if let l = e["label"] as? String { rtcOpen.insert(l); say("[webrtc] channel \(l) open") }
        case "msg": if let l = e["label"] as? String, let d = e["data"] as? String { dispatch(d, via: "datachannel:\(l)") { self.rtc.send(l, $0) } }
        case "ice": say("[webrtc] \(e["state"] ?? "")")
        case "stats":
            let st = e["stats"] as? [String: Any] ?? [:]
            say("[webrtc] selected pair local=\(st["local"] ?? "?") remote=\(st["remote"] ?? "?") \(st["raddr"] ?? ""):\(st["rport"] ?? "")")
            if (st["local"] as? String) == "relay" || (st["remote"] as? String) == "relay" {
                for m in ["webrtc", "webrtcu"] { relay(m, "TURN relay (NOT P2P)") }
            }
        case "err": say("[webrtc] error \(e["msg"] ?? "")")
        default: break
        }
    }

    // ---------- tests
    func peerCands(_ k: String) -> [Cand] {
        ((peer?["cands"] as? [String: Any])?[k] as? [[String: Any]] ?? []).compactMap { d in
            guard let ip = d["ip"] as? String, let p = d["port"] as? Int, let t = d["type"] as? String else { return nil }
            return Cand(ip: ip, port: UInt16(p), type: t)
        }
    }
    func retrying(_ times: Int, gap: Double, _ run: @escaping Runner) -> Runner {
        return { cb in
            var n = 0
            func attempt() { n += 1; run { v, e in if v != nil || n >= times || !self.alive { cb(v, e) } else { self.q.asyncAfter(deadline: .now() + gap) { attempt() } } } }
            attempt()
        }
    }
    func tcpParams() -> NWParameters { let t = NWProtocolTCP.Options(); t.connectionTimeout = 4; return NWParameters(tls: nil, tcp: t) }
    func quicPunchParams() -> NWParameters {
        let p = NWParameters(quic: quicOptions()); p.allowLocalEndpointReuse = true
        p.requiredLocalEndpoint = .hostPort(host: "0.0.0.0", port: Network.NWEndpoint.Port(rawValue: PORTS["quic"]!)!)
        return p
    }
    func simopenParams() -> NWParameters {
        let t = NWProtocolTCP.Options(); t.connectionTimeout = 3
        let p = NWParameters(tls: nil, tcp: t); p.allowLocalEndpointReuse = true
        p.requiredLocalEndpoint = .hostPort(host: "0.0.0.0", port: Network.NWEndpoint.Port(rawValue: PORTS["tcp"]!)!)
        return p
    }

    func runAll(secs: Int, done: @escaping () -> Void) {
        q.async {
            guard self.peer != nil else {
                for m in DiffNetEngine.methods { self.na(m, "the PC sent no different-network blob") }
                done(); return
            }
            self.out = [:]; self.running = []; self.winners = [:]; self.runActive = true; self.runGen += 1
            self.punchWindow = Double(secs)
            self.onRunDone = done
            self.runAllQ()
        }
    }
    private func runAllQ() {
        say("punching/probing every cross-network path for about \(Int(punchWindow)) s")
        // UDP to every PC candidate: host/public/overlay/ipv6/teredo = direct, srflx = hole punch, upnp/natpmp/pcp = mapped
        var groups: [String: [Item]] = [:]
        for c in peerCands("udp") {
            let m = "udp-\(c.type)", s = c.ip.contains(":") ? u6 : u4
            groups[m, default: []].append(Item(label: "\(c.ip):\(c.port)", target: s.map { .udp($0, c.ip, c.port) }, run: { cb in
                guard let s = s else { cb(nil, "no socket"); return }
                self.ping(m, timeout: self.punchWindow, interval: 0.3, send: { _ = s.send(Data($0.utf8), host: c.ip, port: c.port) }) { cb($0, nil) }
            }))
        }
        for (m, items) in groups { multi(m, items) }
        udpPredict(); udpBirthday()
        var tgroups: [String: [Item]] = [:]
        for c in peerCands("tcp") {
            let m = "tcp-\(c.type)", e = ep(c.ip, c.port)
            tgroups[m, default: []].append(Item(label: "\(c.ip):\(c.port)", target: .stream(e, { self.tcpParams() }), run: retrying(4, gap: 5) { cb in
                self.streamPing(m, e, self.tcpParams(), label: "\(c.ip):\(c.port)", done: cb) }))
        }
        for (m, items) in tgroups { multi(m, items) }
        tcpSimopen(); quicPunch()
        for (m, label) in [("webrtc", "rel"), ("webrtcu", "unrel")] {
            multi(m, [Item(label: "datachannel:\(label)", target: .rtc(rtc, label), run: { cb in
                self.waitFor(self.punchWindow, { self.rtcOpen.contains(label) }) {
                    guard self.rtcOpen.contains(label) else { cb(nil, "never opened (ICE failed: symmetric NAT on both sides / UDP blocked -> TURN needed)"); return }
                    self.ping(m, timeout: 10, interval: 0.5, send: { self.rtc.send(label, $0) }) { v in if v != nil { self.rtc.stats() }; cb(v, nil) }
                } })])
        }
        na("tcp-lowttl", "the PC does the low-TTL priming; see its own result")
        for m in DiffNetEngine.methods where out[m] == nil && !running.contains(m) { na(m, "the PC offered no candidate of this type") }
        let gen = runGen
        q.asyncAfter(deadline: .now() + punchWindow + 25) {
            guard gen == self.runGen, self.runActive else { return }
            for m in self.running where self.out[m] == nil { self.out[m] = ("FAIL", "no result within the run"); self.emit?(ProbeResult(method: m, set: .diff, dir: "out", ok: false, detail: "no result within the run", iface: "")) }
            self.running = []; self.endRun()
        }
    }
    func udpPredict() {
        let pn = peer?["nat"] as? [String: Any] ?? [:]
        guard let d = pn["delta"] as? Int, d != 0, let mb = pn["mapB"] as? [Any], mb.count == 2, let ip = mb[0] as? String, let p0 = mb[1] as? Int, let s = u4 else {
            na("udp-predict", "the PC's NAT mapping is not port-sequential"); return
        }
        multi("udp-predict", (1...24).map { k -> Item in
            let p = UInt16(truncatingIfNeeded: (p0 + d * k) & 0xFFFF)
            return Item(label: "\(ip):\(p)", target: .udp(s, ip, p), run: { cb in
                self.ping("udp-predict", timeout: self.punchWindow * 0.7, interval: 0.5, send: { _ = s.send(Data($0.utf8), host: ip, port: p) }) { cb($0, nil) } })
        })
    }
    func udpBirthday() {
        let theirs = (peer?["nat"] as? [String: Any])?["type"] as? String ?? ""
        let mine = nat["type"] as? String ?? ""
        guard mine.contains("symmetric") || theirs.contains("symmetric") else { na("udp-birthday", "neither NAT is symmetric"); return }
        guard let sr = peerCands("udp").first(where: { $0.type == "srflx" }), let main = u4 else { begin("udp-birthday"); fail("udp-birthday", "the PC has no STUN address"); return }
        var items: [Item] = []
        var fan: [UDPSock] = []
        for _ in 0..<64 { if let s = UDPSock(family: AF_INET, port: 0, queue: q) { s.onRecv = { [weak self, weak s] d, h, p in self?.udpIn(d, h, p, s) }; fan.append(s) } }
        keep.append(contentsOf: fan as [AnyObject])
        let window = min(45, punchWindow)
        for (i, s) in fan.enumerated() {   // helps when the phone's NAT is the symmetric one
            items.append(Item(label: "fan\(i)", target: .udp(s, sr.ip, sr.port), run: { cb in
                self.ping("udp-birthday", timeout: window, interval: 1, send: { _ = s.send(Data($0.utf8), host: sr.ip, port: sr.port) }) { cb($0, nil) } }))
        }
        items.append(Item(label: "spray", target: nil, run: { cb in   // helps when the PC's NAT is the symmetric one
            self.ping("udp-birthday", timeout: window, interval: 0.1, send: { m in for _ in 0..<32 { _ = main.send(Data(m.utf8), host: sr.ip, port: UInt16.random(in: 1024...65535)) } }) { cb($0, nil) }
        }))
        multi("udp-birthday", items)
        // keep the socket that worked open for a measurement; close the rest
        q.asyncAfter(deadline: .now() + window + 5) {
            let keepIdx = self.winners["udp-birthday"].flatMap { w in Int(w.label.dropFirst(3)) }
            for (i, s) in fan.enumerated() where i != keepIdx { s.shutdown() }
        }
    }
    func tcpSimopen() {
        let targets = peerCands("tcp").filter { ["pp", "upnp", "natpmp", "pcp", "public"].contains($0.type) }
        begin("tcp-simopen")
        if targets.isEmpty { fail("tcp-simopen", "the PC has no public TCP candidates"); return }
        let until = Date().addingTimeInterval(punchWindow)
        for t in targets { simLoop(t.ip, t.port, until: until) }
        q.asyncAfter(deadline: .now() + punchWindow + 2) { self.fail("tcp-simopen", "no simultaneous open within window") }
    }
    func simLoop(_ ip: String, _ port: UInt16, until: Date) {
        if !alive || Date() > until || out["tcp-simopen"]?.0 == "OK" { return }
        let c = NWConnection(to: ep(ip, port), using: simopenParams())
        var settled = false
        func again() { if settled { return }; settled = true; c.cancel(); q.asyncAfter(deadline: .now() + 1.2) { self.simLoop(ip, port, until: until) } }
        c.stateUpdateHandler = { st in
            switch st {
            case .ready:
                settled = true
                self.readLines(c, via: "tcp-simopen \(ip):\(port) [\(self.ifTag(c))]")
                self.ping("tcp-simopen", timeout: 6, interval: 2, send: { self.sendLine(c, $0) }) { v in
                    if let v = v {
                        if self.winners["tcp-simopen"] == nil { self.winners["tcp-simopen"] = Winner(label: "\(ip):\(port)", target: .stream(self.ep(ip, port), { self.simopenParams() }), via: v) }
                        self.ok("tcp-simopen", "\(ip):\(port) <- \(v)")
                    } else { c.cancel(); self.q.asyncAfter(deadline: .now() + 1) { self.simLoop(ip, port, until: until) } }
                }
            case .failed, .waiting: again()
            default: break
            }
        }
        c.start(queue: q)
        q.asyncAfter(deadline: .now() + 4) { again() }
    }
    func quicPunch() {
        begin("quic-punch")
        let targets = peerCands("quic")
        if targets.isEmpty || pin.isEmpty { fail("quic-punch", "the PC offered no QUIC candidates"); return }
        let until = Date().addingTimeInterval(punchWindow); var idx = 0
        func attempt() {
            if out["quic-punch"]?.0 == "OK" || !alive { return }
            if Date() > until { fail("quic-punch", "no QUIC handshake completed through the NATs"); return }
            let t = targets[idx % targets.count]; idx += 1
            streamPing("quic-punch", ep(t.ip, t.port), quicPunchParams(), label: "\(t.type) \(t.ip):\(t.port)", timeout: 5) { v, _ in
                if let v = v {
                    if self.winners["quic-punch"] == nil { self.winners["quic-punch"] = Winner(label: "\(t.ip):\(t.port)", target: .stream(self.ep(t.ip, t.port), { self.quicPunchParams() }), via: v) }
                    self.ok("quic-punch", "\(t.type) \(t.ip):\(t.port) <- \(v)")
                } else { self.q.asyncAfter(deadline: .now() + 0.5) { attempt() } }
            }
        }
        attempt()
    }

    override func stop() {
        super.stop()
        rtc.close()
    }
}
