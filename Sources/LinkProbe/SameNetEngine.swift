// Same Wi-Fi network methods (port of p2pcommtest SameNet, including the fixes after the live run:
// QUIC DATAGRAM with the pinned options, TFO's first PING as idempotent data, the Bonjour listener
// on its own port 47009 without exact-interface pinning, the NetBIOS answer address on the shared
// subnet). Everything stays on the shared Wi-Fi: Network.framework connections require the Wi-Fi
// interface (no cellular, no AWDL/peer-to-peer), POSIX sockets are bound to it (IP_BOUND_IF), and
// only the Wi-Fi addresses go into the blob. Each result says which interface carried it.

import Foundation
import Network
import Darwin
import LinkProbeCore

final class SameNetEngine: EngineBase {
    static let ports: [String: UInt16] = ["tcp": 47001, "udp": 47002, "tls": 47003, "quic": 47004, "ws": 47005, "wss": 47006,
                                          "http": 47007, "https": 47008, "bonjour": 47009, "mcast": 47010, "tfo": 47011]
    static let mcast4 = "239.255.77.77", mcast6 = "ff02::7a7a"
    static let ssdpGroup = "239.255.255.250", ssdpST = "urn:p2ptest:service:peer:1"
    /// Bonjour type (in Info.plist NSBonjourServices). The PC advertises a service whose name
    /// starts with "tetherly-win"; the phone's starts with "tetherly-ios".
    static let bonjourType = "_tetherly-link._tcp"
    static let entMulticast = "not available: needs entitlement com.apple.developer.networking.multicast"
    static let methods: [String] = ["tcp", "tcp6ll", "tcp6", "tfo", "udp", "udp6ll", "udp6", "bcast", "dbcast", "mcast4", "mcast6",
                                    "bonjour", "mdnsname", "llmnr", "netbios", "ssdp", "wsd", "tls", "http", "https", "ws", "wss",
                                    "quic", "quicdg", "webrtc", "webrtcu", "icmp"]
    var PORTS: [String: UInt16] { SameNetEngine.ports }

    var boundIf: UInt32 = 0
    var wifiName = "?"
    var wifi: NWInterface?
    var ifs: [IFAddr] = []
    var u4: UDPSock?, u6: UDPSock?, m4: UDPSock?, m6: UDPSock?, ssdpL: UDPSock?, wsdL: UDPSock?
    var bonjourFound: [(String, Network.NWEndpoint)] = []
    let rtc: RTCBridge
    var rtcOpen = Set<String>(), rtcOffer: String?
    /// the WebRTC offer once gathered: it goes to the PC on its own, never holding the blob up
    var onOffer: ((String) -> Void)?
    var mcastOK = true
    private var booted = false, bootDone = false

    init() {
        let tmp = DispatchQueue(label: "linkprobe.same.rtc")
        rtc = RTCBridge(eventQueue: tmp)
        super.init(set: .same)
    }

    // ---------- lifecycle
    /// Finds the Wi-Fi interface, starts the listeners and the WebRTC offer; `ready` gets the blob.
    func boot(ready: @escaping ([String: Any]) -> Void) {
        q.async {
            if self.booted { self.waitFor(20, { self.bootDone }) { ready(self.myInfo()); if let o = self.rtcOffer { self.onOffer?(o) } }; return }
            self.booted = true
            self.say("same network, token \(self.token.prefix(8))...")
            self.findWifi()
            self.ifs = interfaces().filter { $0.name == self.wifiName }
            for i in self.ifs { self.say("iface \(i.name) \(i.addr) \(i.mask)") }
            if self.ifs.isEmpty { self.say("not on Wi-Fi: the same-network methods need this phone on the shared Wi-Fi") }
            self.startListeners()
            self.rtc.onEvent = { [weak self] e in self?.q.async { self?.rtcEvent(e) } }
            self.rtc.makeOffer(iceServers: [])
            // the addresses, ports and token go now: the offer follows when gathered
            self.bootDone = true
            ready(self.myInfo())
        }
    }

    /// the Wi-Fi interface (NWPathMonitor); all traffic in this set is pinned to it
    func findWifi() {
        let mon = NWPathMonitor(requiredInterfaceType: .wifi)
        let sem = DispatchSemaphore(value: 0); var first = true
        var found: NWInterface?
        mon.pathUpdateHandler = { path in
            if first { first = false; found = path.availableInterfaces.first(where: { $0.type == .wifi }); sem.signal() }
        }
        mon.start(queue: DispatchQueue(label: "linkprobe.wifimon"))
        _ = sem.wait(timeout: .now() + 3)
        mon.cancel()
        wifi = found
        if let w = wifi { wifiName = w.name; boundIf = if_nametoindex(w.name) }
        say("Wi-Fi interface: \(wifi.map { "\($0.name) (index \(boundIf))" } ?? "none")")
    }
    /// Wi-Fi only: no cellular, no AWDL/peer-to-peer, pinned to the Wi-Fi interface when known
    override func params(_ p: NWParameters) -> NWParameters {
        p.requiredInterfaceType = .wifi
        p.prohibitedInterfaceTypes = [.cellular, .wiredEthernet, .loopback, .other]
        p.includePeerToPeer = false
        if let w = wifi { p.requiredInterface = w }
        return p
    }
    func wifiDiscovery(_ p: NWParameters, relaxed: Bool) -> NWParameters {
        p.includePeerToPeer = false
        if !relaxed { p.requiredInterfaceType = .wifi }
        return p
    }
    var boundTag: String { boundIf != 0 ? "if \(wifiName) wifi, bound" : "if unbound (not on Wi-Fi)" }

    func myInfo() -> [String: Any] {
        var ips4: [[String: Any]] = [], ips6: [[String: Any]] = []
        for i in ifs { if i.v6 { ips6.append(["a": i.addr, "if": i.name, "scope": Int(i.index)]) } else { ips4.append(["a": i.addr, "mask": i.mask, "if": i.name]) } }
        var o: [String: Any] = ["t": "info", "from": me, "token": token, "host": ProcessInfo.processInfo.hostName,
                                "ips4": ips4, "ips6": ips6, "ports": PORTS.mapValues { Int($0) },
                                "bonjour": SameNetEngine.bonjourType]
        return o
    }
    func setAnswer(_ sdp: String) { q.async { self.rtc.setAnswer(sdp) } }
    func setPeer(_ o: [String: Any]) {
        q.async {
            guard o["from"] as? String == self.peerName, let tok = o["token"] as? String else { self.say("same-network blob from the PC has no token"); return }
            self.peer = o; self.peerKey = keyFor(tok)
            self.say("PC same-network info: host=\(o["host"] ?? "?") ips4=\(self.pV4)")
            if let a = o["rtc_answer"] as? String, !a.isEmpty { self.rtc.setAnswer(a) }
        }
    }

    // ---------- peer accessors
    var pPorts: [String: Int] { peer?["ports"] as? [String: Int] ?? [:] }
    func pport(_ k: String) -> UInt16 { UInt16(pPorts[k] ?? Int(PORTS[k] ?? 0)) }
    var pV4: [String] { (peer?["ips4"] as? [[String: Any]] ?? []).compactMap { $0["a"] as? String }.filter { !$0.hasPrefix("127.") } }
    var pV4m: [(String, String)] { (peer?["ips4"] as? [[String: Any]] ?? []).compactMap { d in (d["a"] as? String).map { ($0, d["mask"] as? String ?? "255.255.255.0") } } }
    func pV6(linkLocal: Bool) -> [String] {
        (peer?["ips6"] as? [[String: Any]] ?? []).compactMap { $0["a"] as? String }.filter { $0.lowercased().hasPrefix("fe80") == linkLocal }
    }
    var myLLNames: [String] { Array(Set(ifs.filter { $0.v6 && $0.addr.lowercased().hasPrefix("fe80") && ($0.name.hasPrefix("en") || $0.name.hasPrefix("bridge")) }.map { $0.name })) }
    var myV4: [IFAddr] { ifs.filter { !$0.v6 } }
    func myIP(for peerIP: String) -> String {
        myV4.first(where: { sameNet($0.addr, peerIP, $0.mask) })?.addr ?? myV4.first(where: { $0.name == "en0" })?.addr ?? myV4.first?.addr ?? "0.0.0.0"
    }

    func udpItem(_ m: String, _ sock: UDPSock?, _ host: String, _ port: UInt16, timeout: Double = 5) -> Item {
        Item(label: "\(host):\(port)", target: sock.map { .udp($0, host, port) }, run: { cb in
            guard let s = sock else { cb(nil, "socket unavailable"); return }
            self.ping(m, timeout: timeout, interval: 0.5, send: { _ = s.send(Data($0.utf8), host: host, port: port) }) { v in cb(v, nil) }
        })
    }
    func streamItem(_ m: String, _ host: String, _ port: UInt16, label: String? = nil, _ mk: @escaping () -> NWParameters) -> Item {
        let e = ep(host, port)
        return Item(label: label ?? (host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"), target: .stream(e, mk), run: { cb in
            self.streamPing(m, e, mk(), label: label ?? host, done: cb)
        })
    }
    func attachUDP(_ s: UDPSock?, _ name: String) {
        s?.onRecv = { [weak self, weak s] d, h, p in
            self?.dispatch(String(decoding: d, as: UTF8.self), via: "\(name) \(h) [\(self?.boundTag ?? "")]") { r in _ = s?.send(Data(r.utf8), host: h, port: p) }
        }
    }

    // ---------- listeners (PC -> phone direction)
    func listen(_ name: String, port: UInt16, params: NWParameters, onConn: @escaping (NWConnection) -> Void) {
        do {
            let l = try NWListener(using: self.params(params), on: Network.NWEndpoint.Port(rawValue: port)!)
            l.stateUpdateHandler = { [weak self] st in
                switch st {
                case .ready: self?.say("[srv] \(name) listening on \(port)")
                case .failed(let e): self?.say("[srv] \(name) FAILED \(e)")
                default: break
                }
            }
            // hand the connection over once it is ready, so its interface is known
            l.newConnectionHandler = { c in
                var handed = false
                c.stateUpdateHandler = { st in
                    if case .ready = st, !handed { handed = true; onConn(c) }
                    if case .failed = st { c.cancel() }
                }
                c.start(queue: self.q)
            }
            l.start(queue: q); keep.append(l)
        } catch { say("[srv] \(name) error \(error)") }
    }
    func httpServe(_ c: NWConnection, buffer: Data = Data()) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, err in
            var buf = buffer; if let d = data { buf.append(d) }
            if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[..<r.lowerBound], as: UTF8.self)
                var body = "no"
                if let first = head.components(separatedBy: "\r\n").first, let mr = first.range(of: "m=") {
                    var v = String(first[mr.upperBound...]); if let sp = v.firstIndex(where: { $0 == " " || $0 == "&" }) { v = String(v[..<sp]) }
                    self.dispatch(v.removingPercentEncoding ?? v, via: "http-in \(c.endpoint) [\(self.ifTag(c))]") { body = $0 }
                }
                let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                c.send(content: Data(resp.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
            } else if err == nil && !complete { self.httpServe(c, buffer: buf) } else { c.cancel() }
        }
    }
    func startListeners() {
        let tp = NWParameters.tcp; tp.allowLocalEndpointReuse = true
        listen("tcp", port: PORTS["tcp"]!, params: tp) { c in self.readLines(c, via: "tcp-in \(c.endpoint) [\(self.ifTag(c))]") }
        startBonjourListener(relaxed: false)
        startBrowser(relaxed: false)
        let wsp = NWParameters.tcp; let wso = NWProtocolWebSocket.Options(); wso.autoReplyPing = true
        wsp.defaultProtocolStack.applicationProtocols.insert(wso, at: 0)
        listen("websocket", port: PORTS["ws"]!, params: wsp) { c in self.msgReceive(c, via: "ws-in \(c.endpoint) [\(self.ifTag(c))]") { self.wsSend(c, $0) } }
        listen("http", port: PORTS["http"]!, params: .tcp) { c in self.httpServe(c) }

        u4 = UDPSock(family: AF_INET, port: PORTS["udp"]!, broadcast: true, boundIf: boundIf, queue: q); attachUDP(u4, "udp4")
        u6 = UDPSock(family: AF_INET6, port: PORTS["udp"]!, boundIf: boundIf, queue: q); attachUDP(u6, "udp6")
        say("[srv] udp4 \(u4 != nil ? "up" : "FAILED")  udp6 \(u6 != nil ? "up" : "FAILED")")
        m4 = UDPSock(family: AF_INET, port: PORTS["mcast"]!, boundIf: boundIf, queue: q)
        var j4 = 0; for i in myV4 where m4?.joinV4(SameNetEngine.mcast4, i.addr) == true { j4 += 1 }
        attachUDP(m4, "mcast4")
        m6 = UDPSock(family: AF_INET6, port: PORTS["mcast"]!, boundIf: boundIf, queue: q)
        var j6 = 0; for i in ifs where i.v6 && i.addr.lowercased().hasPrefix("fe80") { if m6?.joinV6(SameNetEngine.mcast6, i.index) == true { j6 += 1 } }
        attachUDP(m6, "mcast6")
        say("[srv] multicast joins v4=\(j4) v6=\(j6) (0 usually means the multicast entitlement is missing)")
        for s in [u4, u6, m4, m6] { if let s = s { keep.append(s) } }

        ssdpL = UDPSock(family: AF_INET, port: 1900, boundIf: boundIf, queue: q)
        for i in myV4 { ssdpL?.joinV4(SameNetEngine.ssdpGroup, i.addr) }
        ssdpL?.onRecv = { [weak self] d, h, p in
            guard let self = self else { return }
            let t = String(decoding: d, as: UTF8.self)
            if t.hasPrefix("M-SEARCH"), t.contains(SameNetEngine.ssdpST), t.contains("X-P2P-FROM: win") {
                let r = "HTTP/1.1 200 OK\r\nCACHE-CONTROL: max-age=60\r\nST: \(SameNetEngine.ssdpST)\r\nUSN: uuid:p2ptest-ios::\(SameNetEngine.ssdpST)\r\nLOCATION: http://\(self.myIP(for: h)):\(self.PORTS["tcp"]!)/\r\nX-P2P-FROM: ios\r\n\r\n"
                _ = self.ssdpL?.send(Data(r.utf8), host: h, port: p); self.say("[ssdp] answered M-SEARCH from \(h)")
            }
        }
        wsdL = UDPSock(family: AF_INET, port: 3702, boundIf: boundIf, queue: q)
        for i in myV4 { wsdL?.joinV4(SameNetEngine.ssdpGroup, i.addr) }
        wsdL?.onRecv = { [weak self] d, h, p in
            guard let self = self else { return }
            let t = String(decoding: d, as: UTF8.self)
            if t.contains("/discovery/Probe</a:Action>"), t.contains("p2p:PeerFrom-win") {
                _ = self.wsdL?.send(wsdMatch(self.me, self.myIP(for: h), self.PORTS["tcp"]!), host: h, port: p); self.say("[wsd] answered Probe from \(h)")
            }
        }
        for s in [ssdpL, wsdL] { if let s = s { keep.append(s) } }
    }

    func startBonjourListener(relaxed: Bool) {
        let port = PORTS["bonjour"]!
        do {
            let l = try NWListener(using: wifiDiscovery(.tcp, relaxed: relaxed), on: Network.NWEndpoint.Port(rawValue: port)!)
            l.service = NWListener.Service(name: "tetherly-ios-\(token.prefix(6))", type: SameNetEngine.bonjourType, domain: nil,
                                           txtRecord: NWTXTRecord(["role": "ios"]).data)
            l.stateUpdateHandler = { [weak self] st in
                guard let self = self else { return }
                switch st {
                case .ready: self.say("[srv] bonjour listening on \(port), advertising \(SameNetEngine.bonjourType)" + (relaxed ? " (any interface except AWDL)" : " (Wi-Fi only)"))
                case .failed(let e):
                    self.say("[srv] bonjour listener FAILED \(e)"); l.cancel()
                    if !relaxed && self.alive { self.say("[srv] bonjour: retrying without the Wi-Fi constraint (the data path is still checked per connection)"); self.startBonjourListener(relaxed: true) }
                default: break
                }
            }
            l.serviceRegistrationUpdateHandler = { [weak self] ch in if case .add(let ep) = ch { self?.say("[bonjour] registered \(ep)") } }
            l.newConnectionHandler = { c in
                var handed = false
                c.stateUpdateHandler = { st in
                    if case .ready = st, !handed { handed = true; self.readLines(c, via: "bonjour-in \(c.endpoint) [\(self.ifTag(c))]") }
                    if case .failed = st { c.cancel() }
                }
                c.start(queue: self.q)
            }
            l.start(queue: q); keep.append(l)
        } catch { say("[srv] bonjour listener error \(error)") }
    }

    func startBrowser(relaxed: Bool) {
        let b = NWBrowser(for: .bonjour(type: SameNetEngine.bonjourType, domain: nil), using: wifiDiscovery(.tcp, relaxed: relaxed))
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self = self else { return }
            for r in results {
                if case let .service(name, _, _, _) = r.endpoint, !name.hasPrefix("tetherly-ios"), !self.bonjourFound.contains(where: { $0.0 == name }) {
                    self.bonjourFound.append((name, r.endpoint)); self.say("[bonjour] found \(name)")
                }
            }
        }
        b.stateUpdateHandler = { [weak self] st in
            guard let self = self else { return }
            switch st {
            case .ready: self.say("[bonjour] browsing for \(SameNetEngine.bonjourType)" + (relaxed ? " (any interface except AWDL)" : " (Wi-Fi only)"))
            case .failed(let e):
                self.say("[bonjour] browser failed \(e)"); b.cancel()
                if !relaxed && self.alive { self.say("[bonjour] retrying the browser without the Wi-Fi constraint"); self.startBrowser(relaxed: true) }
            default: break
            }
        }
        b.start(queue: q); keep.append(b)
    }

    // ---------- WebRTC events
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
                for m in ["webrtc", "webrtcu"] { relay(m, "TURN relay (not P2P)") }
            } else {
                // WKWebView can't be bound to an interface; no ICE servers are given, so only host
                // candidates exist. Report whether the remote end is on the shared Wi-Fi subnet.
                let ra = st["raddr"] as? String ?? ""
                let onWifi = pV4m.contains { sameNet($0.0, ra, $0.1) } || pV6(linkLocal: true).contains(ra) || pV6(linkLocal: false).contains(ra)
                let tag = " [remote \(ra.isEmpty ? "?" : ra): \(onWifi ? "on the shared Wi-Fi subnet" : "NOT a PC Wi-Fi address")]"
                for m in ["webrtc", "webrtcu"] where out[m]?.0 == "OK" { out[m] = ("OK", out[m]!.1 + tag) }
            }
        case "err": say("[webrtc] error \(e["msg"] ?? "")")
        default: break
        }
    }

    // ---------- tests (phone -> PC)
    func runAll(secs: Int, done: @escaping () -> Void) {
        q.async {
            guard self.peer != nil else {
                for m in SameNetEngine.methods { self.na(m, "the PC sent no same-network blob") }
                done(); return
            }
            self.out = [:]; self.running = []; self.winners = [:]; self.runActive = true; self.runGen += 1
            self.onRunDone = done
            self.runAllQ(secs: secs)
        }
    }
    private func runAllQ(secs: Int) {
        say("running every same-network method (phone -> PC); PC -> phone shows up as [IN]")
        if boundIf == 0 { say("no Wi-Fi interface: every method will fail (this set only uses the shared Wi-Fi)") }
        mcastOK = multicastAllowed()
        if !mcastOK { say("[mcast] multicast and broadcast: \(SameNetEngine.entMulticast)") }
        let tp = pport("tcp"), up = pport("udp")
        multi("tcp", pV4.map { streamItem("tcp", $0, tp) { .tcp } })
        multi("tcp6ll", pV6(linkLocal: true).flatMap { a in myLLNames.map { n in streamItem("tcp6ll", "\(a)%\(n)", tp) { .tcp } } })
        multi("tcp6", pV6(linkLocal: false).map { streamItem("tcp6", $0, tp) { .tcp } })
        let fp = pport("tfo")
        multi("tfo", pV4.map { ip -> Item in
            let e = ep(ip, fp)
            return Item(label: "\(ip):\(fp)", target: .stream(e, { self.tfoParams() }), run: { cb in
                // the first connect gets the TFO cookie; the second can carry its PING in the SYN
                self.streamPing("tfo", e, self.tfoParams(), label: ip) { v1, e1 in
                    self.streamPing("tfo", e, self.tfoParams(), label: ip) { v2, e2 in
                        cb(v2 ?? v1, v2 == nil && v1 == nil ? "1st: \(e1 ?? "?"); 2nd: \(e2 ?? "?")" : nil)
                    }
                }
            })
        })
        multi("udp", pV4.map { udpItem("udp", u4, $0, up) })
        multi("udp6ll", pV6(linkLocal: true).flatMap { a in myLLNames.map { udpItem("udp6ll", u6, "\(a)%\($0)", up) } })
        multi("udp6", pV6(linkLocal: false).map { udpItem("udp6", u6, $0, up) })
        if mcastOK {
            multi("bcast", [udpItem("bcast", u4, "255.255.255.255", up, timeout: 6)])
            var bcs = Set<String>()
            for i in myV4 { if let b = bcastAddr(i.addr, i.mask) { bcs.insert(b) } }
            for (a, m) in pV4m { if let b = bcastAddr(a, m) { bcs.insert(b) } }
            multi("dbcast", bcs.sorted().map { udpItem("dbcast", u4, $0, up, timeout: 6) })
            let mp = pport("mcast")
            multi("mcast4", [Item(label: "\(SameNetEngine.mcast4):\(mp)", target: m4.map { .udp($0, SameNetEngine.mcast4, mp) }, run: { cb in
                guard let s = self.m4 else { cb(nil, "socket unavailable"); return }
                self.ping("mcast4", timeout: 6, interval: 0.5, send: { msg in for i in self.myV4 { s.setMcastIfV4(i.addr); _ = s.send(Data(msg.utf8), host: SameNetEngine.mcast4, port: mp) } }) { cb($0, $0 == nil ? "no reply (multicast entitlement?)" : nil) }
            })])
            let g6 = myLLNames.first.map { "\(SameNetEngine.mcast6)%\($0)" }
            multi("mcast6", [Item(label: "[\(SameNetEngine.mcast6)]:\(mp)", target: m6.flatMap { s in g6.map { .udp(s, $0, mp) } }, run: { cb in
                guard let s = self.m6 else { cb(nil, "socket unavailable"); return }
                self.ping("mcast6", timeout: 6, interval: 0.5, send: { msg in for n in self.myLLNames { _ = s.send(Data(msg.utf8), host: "\(SameNetEngine.mcast6)%\(n)", port: mp) } }) { cb($0, $0 == nil ? "no reply (multicast entitlement?)" : nil) }
            })])
        } else {
            for m in ["bcast", "dbcast", "mcast4", "mcast6"] { na(m, SameNetEngine.entMulticast) }
        }
        tBonjour(); tMdnsName(); tLLMNR(); tNetBIOS(); tSSDP(); tWSD()
        multi("tls", pV4.map { streamItem("tls", $0, pport("tls")) { self.tlsParams() } })
        multi("http", pV4.map { ip -> Item in
            let run: Runner = { cb in self.httpPing("http", ip, self.pport("http"), tls: false, done: cb) }
            return Item(label: "\(ip):\(pport("http"))", target: .repeatProbe(run), run: run)
        })
        multi("https", pV4.map { ip -> Item in
            let run: Runner = { cb in self.httpPing("https", ip, self.pport("https"), tls: true, done: cb) }
            return Item(label: "\(ip):\(pport("https"))", target: .repeatProbe(run), run: run)
        })
        multi("ws", pV4.map { ip -> Item in
            let url = "ws://\(ip):\(pport("ws"))/"
            return Item(label: url, target: .ws(url, false), run: { cb in self.wsPing("ws", url: url, tls: false, done: cb) })
        })
        multi("wss", pV4.map { ip -> Item in
            let url = "wss://\(ip):\(pport("wss"))/"
            return Item(label: url, target: .ws(url, true), run: { cb in self.wsPing("wss", url: url, tls: true, done: cb) })
        })
        multi("quic", pV4.map { streamItem("quic", $0, pport("quic")) { NWParameters(quic: self.quicOptions()) } })
        multi("quicdg", pV4.map { ip -> Item in
            Item(label: "\(ip):\(pport("quic"))", target: .quicdg(ip, pport("quic")), run: { cb in self.quicDatagram(ip, self.pport("quic"), cb) })
        })
        for (m, label) in [("webrtc", "rel"), ("webrtcu", "unrel")] {
            multi(m, [Item(label: "datachannel:\(label)", target: .rtc(rtc, label), run: { cb in
                self.waitFor(40, { self.rtcOpen.contains(label) }) {
                    guard self.rtcOpen.contains(label) else { cb(nil, "channel never opened (ICE failed or answer missing)"); return }
                    self.ping(m, timeout: 10, interval: 0.5, send: { self.rtc.send(label, $0) }) { v in if v != nil { self.rtc.stats() }; cb(v, nil) }
                } })])
        }
        multi("icmp", pV4.map { ip -> Item in
            let run: Runner = { cb in self.icmpPing(ip, done: cb) }
            return Item(label: ip, target: .repeatProbe(run), run: run)
        })
        let gen = runGen
        q.asyncAfter(deadline: .now() + Double(max(secs, 60) + 15)) {
            guard gen == self.runGen, self.runActive else { return }
            for m in self.running { self.say("[\(m)] still running at the deadline") }
            for m in SameNetEngine.methods where self.out[m] == nil { self.out[m] = ("FAIL", "no result within the run"); self.emit?(ProbeResult(method: m, set: .same, dir: "out", ok: false, detail: "no result within the run", iface: "")) }
            self.running = []; self.endRun()
        }
    }

    // iOS refuses multicast and broadcast sends (EHOSTUNREACH) unless the app has the multicast entitlement.
    func multicastAllowed() -> Bool {
        guard let s = UDPSock(family: AF_INET, port: 0, boundIf: boundIf, queue: q) else { return false }
        defer { s.shutdown() }
        if let i = myV4.first { s.setMcastIfV4(i.addr) }
        if s.send(Data([0]), host: SameNetEngine.mcast4, port: PORTS["mcast"]!) { return true }
        let e = s.lastErrno
        say("[mcast] probe send failed: errno \(e) \(String(cString: strerror(e)))")
        return !(e == EHOSTUNREACH || e == EPERM || e == EACCES || e == ENETUNREACH)
    }

    func tBonjour() {
        begin("bonjour")
        waitFor(12, { !self.bonjourFound.isEmpty }) {
            self.multi("bonjour", self.bonjourFound.map { f -> Item in
                Item(label: f.0, target: .stream(f.1, { .tcp }), run: { cb in self.streamPing("bonjour", f.1, .tcp, label: f.0, done: cb) })
            })
        }
    }
    func tMdnsName() {
        guard var h = peer?["host"] as? String, !h.isEmpty else { begin("mdnsname"); fail("mdnsname", "no PC hostname"); return }
        if !h.hasSuffix(".local") { h = h.components(separatedBy: ".")[0] + ".local" }
        multi("mdnsname", [streamItem("mdnsname", h, pport("tcp"), label: h) { .tcp }])
    }
    func nameQuery(_ m: String, packet: Data, dests: [(String, UInt16)], parse: @escaping ([UInt8]) -> [String], why: String) {
        begin(m)
        guard let s = UDPSock(family: AF_INET, port: 0, broadcast: true, boundIf: boundIf, queue: q) else { fail(m, "socket"); return }
        keep.append(s)
        var resolved = false
        s.onRecv = { [weak self] d, h, _ in
            guard let self = self, !resolved else { return }
            let all = parse([UInt8](d)); if all.isEmpty { return }
            func shared(_ a: String) -> Bool { self.myV4.contains { sameNet($0.addr, a, $0.mask) } }
            // Windows lists every adapter (VMware, WSL, ...); only an address on the shared Wi-Fi subnet is usable
            let ip = all.first(where: shared) ?? (shared(h) ? h : all[0])
            resolved = true; self.say("[\(m)] resolved the PC -> \(ip) (answer from \(h), listed \(all.joined(separator: ", ")))")
            self.multi(m, [self.streamItem(m, ip, self.pport("tcp")) { .tcp }])
        }
        for i in 0..<4 { q.asyncAfter(deadline: .now() + Double(i)) { if !resolved { for d in dests { _ = s.send(packet, host: d.0, port: d.1) } } } }
        q.asyncAfter(deadline: .now() + 5) { if !resolved { self.fail(m, why) }; s.shutdown() }
    }
    func tLLMNR() {
        guard mcastOK else { na("llmnr", SameNetEngine.entMulticast); return }
        guard let h = peer?["host"] as? String else { na("llmnr", "no PC hostname"); return }
        nameQuery("llmnr", packet: dnsQuery(name: h, id: .random(in: 1...65000)), dests: [("224.0.0.252", 5355)], parse: { dnsFirstA($0).map { [$0] } ?? [] },
                  why: "no LLMNR answer (LLMNR disabled by policy, or the phone lacks the multicast entitlement)")
    }
    func tNetBIOS() {
        guard let h = peer?["host"] as? String else { na("netbios", "no PC hostname"); return }
        var dests: [(String, UInt16)] = []
        if mcastOK {
            dests.append(("255.255.255.255", 137))
            for i in myV4 { if let b = bcastAddr(i.addr, i.mask) { dests.append((b, 137)) } }
        } else { say("[netbios] unicast query only (broadcast \(SameNetEngine.entMulticast))") }
        for ip in pV4 { dests.append((ip, 137)) }   // unicast query too
        nameQuery("netbios", packet: nbnsQuery(name: h, id: .random(in: 1...65000)), dests: dests, parse: nbnsIPs,
                  why: "no NetBIOS answer (NetBIOS over TCP/IP disabled on Windows?)")
    }
    func mcastSearch(_ m: String, group: String, port: UInt16, payload: Data, parse: @escaping (String) -> (String, UInt16)?, why: String) {
        begin(m)
        guard let s = UDPSock(family: AF_INET, port: 0, boundIf: boundIf, queue: q) else { fail(m, "socket"); return }
        keep.append(s)
        var found = false
        s.onRecv = { [weak self] d, _, _ in
            guard let self = self, !found, let hp = parse(String(decoding: d, as: UTF8.self)) else { return }
            found = true; self.say("[\(m)] the PC answered: \(hp.0):\(hp.1)")
            self.multi(m, [self.streamItem(m, hp.0, hp.1) { .tcp }])
        }
        for k in 0..<5 { q.asyncAfter(deadline: .now() + Double(k)) { if !found { for i in self.myV4 { s.setMcastIfV4(i.addr); _ = s.send(payload, host: group, port: port) } } } }
        q.asyncAfter(deadline: .now() + 6) { if !found { self.fail(m, why) }; s.shutdown() }
    }
    func tSSDP() {
        guard mcastOK else { na("ssdp", SameNetEngine.entMulticast); return }
        let msg = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: \(SameNetEngine.ssdpST)\r\nX-P2P-FROM: ios\r\n\r\n"
        mcastSearch("ssdp", group: SameNetEngine.ssdpGroup, port: 1900, payload: Data(msg.utf8), parse: { t in
            guard t.contains("X-P2P-FROM: win"), let loc = header(t, "LOCATION"), let u = URL(string: loc), let h = u.host, let p = u.port else { return nil }
            return (h, UInt16(p))
        }, why: "no SSDP answer (multicast entitlement missing, or multicast filtered)")
    }
    func tWSD() {
        guard mcastOK else { na("wsd", SameNetEngine.entMulticast); return }
        mcastSearch("wsd", group: SameNetEngine.ssdpGroup, port: 3702, payload: wsdProbe(me), parse: { t in
            guard t.contains("ProbeMatches"), t.contains("PeerFrom-win"), let r1 = t.range(of: "XAddrs>"), let r2 = t.range(of: "</d:XAddrs>"),
                  r1.upperBound <= r2.lowerBound, let u = URL(string: String(t[r1.upperBound..<r2.lowerBound])), let h = u.host, let p = u.port else { return nil }
            return (h, UInt16(p))
        }, why: "no ProbeMatch (multicast entitlement missing, or multicast filtered)")
    }

    // QUIC DATAGRAM frames (RFC 9221): open a QUIC connection group, then extract a datagram flow;
    // falls back to a plain datagram connection.
    func quicDatagram(_ host: String, _ port: UInt16, _ cb: @escaping Done) {
        var finished = false, fellBack = false
        func finish(_ v: String?, _ e: String?) { if finished { return }; finished = true; cb(v, e) }
        func runFlow(_ c: NWConnection, _ variant: String, onFail: @escaping (String) -> Void) {
            var started = false
            c.stateUpdateHandler = { st in
                switch st {
                case .ready:
                    if started { return }; started = true
                    self.say("[quicdg] \(variant) ready [\(self.ifTag(c))]")
                    self.msgReceive(c, via: "quic-datagram \(host) \(variant) [\(self.ifTag(c))]") { r in c.send(content: Data(r.utf8), completion: .contentProcessed { _ in }) }
                    self.ping("quicdg", timeout: 4, interval: 0.4, send: { c.send(content: Data($0.utf8), completion: .contentProcessed { _ in }) }) { v in
                        if let v = v { finish(v, nil) } else { onFail("\(variant): no PONG datagram") }
                    }
                case .failed(let e): onFail("\(variant): \(e)")
                case .waiting(let e): onFail("\(variant): waiting \(e)")
                default: break
                }
            }
            c.start(queue: q)
        }
        func direct(_ prev: String) {
            let c = NWConnection(to: ep(host, port), using: params(NWParameters(quic: quicDatagramOptions())))
            runFlow(c, "datagram connection") { e in c.cancel(); finish(nil, "\(prev); \(e)") }
            q.asyncAfter(deadline: .now() + 7) { if !finished { c.cancel(); finish(nil, "\(prev); datagram connection: timeout") } }
        }
        let group = NWConnectionGroup(with: NWMultiplexGroup(to: ep(host, port)), using: params(NWParameters(quic: quicOptions())))
        func fallback(_ why: String) {
            if fellBack || finished { return }; fellBack = true; group.cancel()
            say("[quicdg] \(why); trying a datagram connection instead")
            direct(why)
        }
        group.stateUpdateHandler = { st in
            switch st {
            case .ready:
                guard let c = group.extract(connectionTo: nil, using: self.quicDatagramOptions()) else { fallback("group: could not open a datagram flow"); return }
                runFlow(c, "group datagram flow") { e in fallback(e) }
            case .failed(let e): fallback("group: \(e)")
            case .waiting(let e): fallback("group: waiting \(e)")
            default: break
            }
        }
        group.start(queue: q)
        q.asyncAfter(deadline: .now() + 7) { fallback("group: timeout") }
    }

    // ICMP: unprivileged SOCK_DGRAM ICMP socket. Windows (as admin) answers with a crafted echo reply carrying PONG.
    func icmpPing(_ host: String, done: @escaping Done) {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
        guard fd >= 0 else { done(nil, "ICMP socket not permitted (errno \(errno))"); return }
        if boundIf != 0 { var idx = boundIf; _ = setsockopt(fd, IPPROTO_IP, 25, &idx, 4) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var kernelEcho = false
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: q)
        src.setEventHandler { [weak self] in
            guard let self = self else { return }
            var buf = [UInt8](repeating: 0, count: 4096); let cap = buf.count
            while true {
                let n = recv(fd, &buf, cap, 0); if n <= 0 { break }
                var b = Array(buf[0..<n])
                if let f = b.first, f >> 4 == 4 { let ihl = Int(f & 0x0F) * 4; if b.count > ihl { b = Array(b[ihl...]) } }
                guard b.count > 8, b[0] == 0 else { continue }
                let text = String(decoding: b[8...], as: UTF8.self)
                if text.contains("|ios|PING|") { kernelEcho = true; continue }
                self.dispatch(text, via: "icmp echo-reply from \(host) [\(self.boundTag)]") { _ in }
            }
        }
        src.setCancelHandler { Darwin.close(fd) }
        src.resume()
        var seq: UInt16 = 0; let ident = UInt16.random(in: 1...0xFFFE)
        var addr = sockaddr_in(); addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET)
        inet_pton(AF_INET, host, &addr.sin_addr)
        ping("icmp", timeout: 6, interval: 1, send: { msg in
            seq &+= 1
            let pkt = icmpEcho(id: ident, seq: seq, payload: Data(msg.utf8))
            _ = pkt.withUnsafeBytes { b in withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, b.baseAddress, pkt.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } }
        }) { v in
            src.cancel()
            if let v = v { done(v, nil) }
            else if kernelEcho { done("the PC's kernel echoed our payload [\(self.boundTag)] (path OK; the custom PONG needs the PC side elevated)", nil) }
            else { done(nil, "no ICMP reply (PC firewall blocks echo?)") }
        }
    }

    override func stop() {
        super.stop()
        rtc.close()
    }
}
