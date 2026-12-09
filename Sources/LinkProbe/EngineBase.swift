import Foundation
import Network
import CryptoKit
import LinkProbeCore

typealias Done = (String?, String?) -> Void
typealias Runner = (@escaping Done) -> Void

/// How to open the method again for a measurement or a revalidation.
enum Target {
    case stream(Network.NWEndpoint, () -> NWParameters)   // TCP, TFO, TLS, QUIC stream: newline-delimited text
    case ws(String, Bool)                                 // WebSocket URL, TLS
    case udp(UDPSock, String, UInt16)                     // datagrams from this socket to host:port
    case quicdg(String, UInt16)                           // QUIC DATAGRAM connection
    case rtc(RTCBridge, String)                           // data channel "rel" or "unrel"
    case repeatProbe(Runner)                              // request/response only (http, https, icmp): repeat the probe
}

struct Item { let label: String; let target: Target?; let run: Runner }
struct Winner { let label: String; let target: Target?; let via: String }

/// What both engines share: PING/PONG matching, result bookkeeping, measurement frames, and the
/// Network.framework building blocks of the test app. Everything runs on `q`.
class EngineBase {
    let set: ProbeSet
    let me = "ios", peerName = "win"
    static let alpn = "p2ptest"
    let q: DispatchQueue
    let token: String
    lazy var myKey = keyFor(token)
    var peer: [String: Any]?
    var peerKey: SymmetricKey?
    var pending: [String: (String) -> Void] = [:]
    var out: [String: (String, String)] = [:]
    var inb: [String: String] = [:]
    var running = Set<String>()
    var runActive = false
    var runGen = 0
    var keep: [AnyObject] = []
    var winners: [String: Winner] = [:]
    var alive = true
    var emit: ((ProbeResult) -> Void)?
    var onRunDone: (() -> Void)?
    var logLine: ((String) -> Void)?
    var inTrackers: [String: SeqTracker] = [:]
    var measureSinks: [String: (MeasureFrame) -> Void] = [:]
    /// receiver half of the rate sweep, per method (measurement v2)
    var sweepRx: [String: SweepRx] = [:]

    init(set: ProbeSet, token: String = randHex(16)) {
        self.set = set; self.token = token
        q = DispatchQueue(label: "linkprobe.\(set.rawValue)")
    }

    func say(_ s: String) {
        probeLog.debug("[\(self.set.rawValue, privacy: .public)] \(s, privacy: .public)")
        logLine?("[\(set.rawValue)] \(s)")
    }

    /// Hook for interface restrictions (same network: Wi-Fi only).
    func params(_ p: NWParameters) -> NWParameters { p }
    var pin: String { peer?["cert"] as? String ?? "" }

    func ifTag(_ c: NWConnection) -> String {
        guard let i = c.currentPath?.availableInterfaces.first else { return "if ?" }
        return "if \(i.name) \(i.type)"
    }
    func ep(_ h: String, _ p: UInt16) -> Network.NWEndpoint {
        .hostPort(host: Network.NWEndpoint.Host(h), port: Network.NWEndpoint.Port(rawValue: p)!)
    }

    // ---------- results
    private func report(_ m: String, _ status: String, _ d: String) {
        emit?(ProbeResult(method: m, set: set, dir: "out", ok: status == "OK", detail: d, iface: ifaceOf(d), status: status))
    }
    func recordIn(_ m: String, _ via: String) {
        if inb[m] == nil {
            inb[m] = via; say("[IN  ] \(m): PING from Windows via \(via)")
            emit?(ProbeResult(method: m, set: set, dir: "in", ok: true, detail: "via \(via)", iface: ifaceOf(via)))
        }
    }
    func ok(_ m: String, _ d: String) {
        if out[m]?.0 != "OK" { report(m, "OK", d) }
        out[m] = ("OK", d); say("[OK  ] \(m): \(d)"); finish(m)
    }
    func fail(_ m: String, _ d: String) {
        if out[m]?.0 != "OK" && out[m]?.0 != "RELAY" && out[m]?.0 != "FAIL" { out[m] = ("FAIL", d); say("[FAIL] \(m): \(d)"); report(m, "FAIL", d) }
        finish(m)
    }
    func na(_ m: String, _ d: String) {
        if out[m] == nil { out[m] = ("n/a", d); say("[n/a ] \(m): \(d)"); report(m, "n/a", d) }
        finish(m)
    }
    /// A data channel that only worked through TURN is not peer to peer.
    func relay(_ m: String, _ d: String) {
        guard out[m]?.0 == "OK" else { return }
        out[m] = ("RELAY", d); winners[m] = nil; report(m, "RELAY", d)
    }
    func begin(_ m: String) { running.insert(m) }
    func finish(_ m: String) {
        if running.remove(m) != nil, runActive, running.isEmpty { endRun() }
    }
    func endRun() {
        guard runActive else { return }
        runActive = false
        let cb = onRunDone; onRunDone = nil
        cb?()
    }
    func multi(_ m: String, _ items: [Item]) {
        begin(m)
        if items.isEmpty { fail(m, "no candidate addresses"); return }
        var left = items.count, oks: [String] = [], bads: [String] = []
        for it in items {
            var called = false
            it.run { v, e in self.q.async {
                if called { return }; called = true; left -= 1
                if let v = v {
                    oks.append("\(it.label) <- \(v)")
                    if self.winners[m] == nil { self.winners[m] = Winner(label: it.label, target: it.target, via: v) }
                } else { bads.append("\(it.label): \(e ?? "no PONG")") }
                if left == 0 { if oks.isEmpty { self.fail(m, String(bads.joined(separator: "; ").prefix(400))) } else { self.ok(m, oks.joined(separator: "; ")) } }
            } }
        }
    }
    func waitFor(_ secs: Double, _ cond: @escaping () -> Bool, then: @escaping () -> Void) {
        let start = Date()
        func tick() {
            if !alive { return }
            if cond() || Date().timeIntervalSince(start) > secs { then(); return }
            self.q.asyncAfter(deadline: .now() + 0.5) { tick() }
        }
        tick()
    }

    // ---------- protocol
    func dispatch(_ text: String, via: String, reply: (String) -> Void) {
        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if MeasureFrame.isFrame(Substring(line)) {
                if let f = MeasureFrame.parse(line) { handleFrame(f, bytes: line.utf8.count, reply: reply) }
                continue
            }
            let p = line.components(separatedBy: "|")
            guard p.count == 6, p[0] == "P2P1" else { continue }
            let base = p[0...4].joined(separator: "|")
            if p[3] == "PING", p[2] == peerName, macHex(myKey, base) == p[5] {
                recordIn(p[1], via); reply(makeMsg(p[1], me, "PONG", p[4], myKey))
            } else if p[3] == "PONG", p[2] == peerName, let pk = peerKey, macHex(pk, base) == p[5], let cb = pending.removeValue(forKey: p[4]) {
                cb(via)
            }
        }
    }
    func handleFrame(_ f: MeasureFrame, bytes: Int, reply: (String) -> Void) {
        switch f {
        case .data(let m, let seq, let sendMs, _):
            let at = nowMs()
            inTrackers[m, default: SeqTracker()].add(seq: seq, bytes: bytes, atMs: at)
            sweepRx[m, default: SweepRx()].add(seq: seq, sendMs: sendMs, atMs: at, bytes: bytes)
        case .sweepStart(let m, let step, _, let seq0, let count):
            if step == 0 { sweepRx[m] = SweepRx() } else { sweepRx[m, default: SweepRx()].start(step: step, seq0: seq0, count: count) }
        case .sweepQuery(let m, let step):
            reply(MeasureFrame.sweepReport(method: m, step: step, stats: (sweepRx[m] ?? SweepRx()).stats(step: step)).text)
        case .echo(let m, let s, let t): reply(MeasureFrame.echoReply(method: m, seq: s, sendMs: t).text)
        case .summary(let m, _, _): reply((inTrackers[m] ?? SeqTracker()).report(method: m).text)
        case .echoReply, .report, .sweepReport: measureSinks[f.method]?(f)
        }
    }
    func ping(_ m: String, timeout: Double, interval: Double, send: @escaping (String) -> Void, done: @escaping (String?) -> Void) {
        guard let pk = peerKey else { done(nil); return }
        let nonce = randHex(8), msg = makeMsg(m, me, "PING", nonce, pk), start = Date()
        var finished = false
        pending[nonce] = { via in if finished { return }; finished = true; done(via) }
        func tick() {
            if finished { return }
            if !alive || Date().timeIntervalSince(start) > timeout { finished = true; self.pending[nonce] = nil; done(nil); return }
            send(msg)
            self.q.asyncAfter(deadline: .now() + interval) { tick() }
        }
        tick()
    }

    // ---------- Network.framework building blocks
    func sendLine(_ c: NWConnection, _ s: String) { c.send(content: Data((s + "\n").utf8), completion: .contentProcessed { _ in }) }
    func readLines(_ c: NWConnection, via: String, buffer: Data = Data()) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, err in
            guard let self = self else { return }
            var buf = buffer; if let d = data { buf.append(d) }
            while let nl = buf.firstIndex(of: 0x0A) {
                let line = String(decoding: buf[buf.startIndex..<nl], as: UTF8.self)
                buf = Data(buf[buf.index(after: nl)...])
                self.dispatch(line, via: via) { self.sendLine(c, $0) }
            }
            if err == nil && !complete { self.readLines(c, via: via, buffer: buf) }
        }
    }
    func readAll(_ c: NWConnection, _ acc: Data = Data(), done: @escaping (Data) -> Void) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { d, _, complete, err in
            var a = acc; if let d = d { a.append(d) }
            if complete || err != nil { done(a) } else { self.readAll(c, a, done: done) }
        }
    }
    func wsSend(_ c: NWConnection, _ s: String, completion: @escaping () -> Void = {}) {
        let md = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "ws", metadata: [md])
        c.send(content: Data(s.utf8), contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in completion() })
    }
    func msgReceive(_ c: NWConnection, via: String, reply: @escaping (String) -> Void) {
        c.receiveMessage { [weak self] data, _, complete, err in
            guard let self = self else { return }
            if let d = data, !d.isEmpty { self.dispatch(String(decoding: d, as: UTF8.self), via: via) { reply($0) } }
            if err == nil && !(data == nil && complete) { self.msgReceive(c, via: via, reply: reply) }
        }
    }
    func pinnedVerify(_ o: sec_protocol_options_t) {
        let want = pin
        sec_protocol_options_set_verify_block(o, { [weak self] _, trust, complete in
            let st = sec_trust_copy_ref(trust).takeRetainedValue()
            var got = ""
            if let chain = SecTrustCopyCertificateChain(st) as? [SecCertificate], let leaf = chain.first {
                got = hexOf(Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data)))
            }
            if got != want { self?.say("[tls] certificate pin mismatch (got \(got.prefix(12))...)") }
            complete(!want.isEmpty && got == want)
        }, q)
    }
    func tlsParams() -> NWParameters { let t = NWProtocolTLS.Options(); pinnedVerify(t.securityProtocolOptions); return NWParameters(tls: t, tcp: NWProtocolTCP.Options()) }
    func quicOptions() -> NWProtocolQUIC.Options {
        let o = NWProtocolQUIC.Options(alpn: [EngineBase.alpn]); pinnedVerify(o.securityProtocolOptions)
        o.idleTimeout = 15_000; o.maxDatagramFrameSize = 1200; return o
    }
    /// the datagram flow needs the same ALPN and certificate pin as the tunnel, plus DATAGRAM support
    func quicDatagramOptions() -> NWProtocolQUIC.Options { let o = quicOptions(); o.isDatagram = true; o.maxDatagramFrameSize = 1200; return o }
    func tfoParams() -> NWParameters {
        let t = NWProtocolTCP.Options(); t.enableFastOpen = true
        let p = NWParameters(tls: nil, tcp: t); p.allowFastOpen = true; return p
    }

    func streamPing(_ m: String, _ endpoint: Network.NWEndpoint, _ params: NWParameters, label: String, timeout: Double = 6, done: @escaping Done) {
        let fastOpen = params.allowFastOpen
        let c = NWConnection(to: endpoint, using: self.params(params))
        var finished = false, pinging = false
        func finish(_ v: String?, _ e: String?) { if finished { return }; finished = true; done(v, e); c.cancel() }
        func startPing() {
            if pinging { return }; pinging = true
            var first = fastOpen
            self.ping(m, timeout: timeout, interval: 2, send: { msg in
                // fast open: the first PING is queued as idempotent data before start, so it can ride in the SYN
                if first { first = false; c.send(content: Data((msg + "\n").utf8), completion: .idempotent) } else { self.sendLine(c, msg) }
            }) { v in finish(v, v == nil ? (fastOpen ? "no PONG (fast open)" : "connected, no PONG") : nil) }
        }
        c.stateUpdateHandler = { [weak self] st in
            guard let self = self else { return }
            switch st {
            case .ready:
                self.readLines(c, via: "\(m) \(label) [\(self.ifTag(c))]")
                startPing()
            case .failed(let e): finish(nil, "\(e)")
            case .waiting(let e): finish(nil, "\(e)")
            default: break
            }
        }
        if fastOpen { startPing() }
        c.start(queue: q)
        q.asyncAfter(deadline: .now() + timeout + 2) { finish(nil, "timeout") }
    }

    func httpRequest(host: String, port: UInt16, tls: Bool, method: String = "GET", path: String, headers: [String: String] = [:],
                     body: Data = Data(), timeout: Double = 6, done: @escaping (Int, String?, String?, String) -> Void) {
        let c = NWConnection(to: ep(host, port), using: params(tls ? tlsParams() : .tcp))
        var finished = false, iface = "if ?"
        func finish(_ s: Int, _ b: String?, _ e: String?) { if finished { return }; finished = true; c.cancel(); done(s, b, e, iface) }
        c.stateUpdateHandler = { st in
            switch st {
            case .ready:
                iface = self.ifTag(c)
                let hh = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
                var req = "\(method) \(path) HTTP/1.0\r\nHost: \(hh)\r\nConnection: close\r\n"
                if method != "GET" || !body.isEmpty { req += "Content-Length: \(body.count)\r\n" }
                for (k, v) in headers { req += "\(k): \(v)\r\n" }
                var d = Data((req + "\r\n").utf8); d.append(body)
                c.send(content: d, completion: .contentProcessed { _ in })
                self.readAll(c) { all in
                    let s = String(decoding: all, as: UTF8.self)
                    guard let r = s.range(of: "\r\n\r\n") else { finish(0, nil, "no HTTP response"); return }
                    finish(Int(s.split(separator: " ").dropFirst().first ?? "") ?? 0, String(s[r.upperBound...]), nil)
                }
            case .failed(let e): finish(0, nil, "\(e)")
            case .waiting(let e): finish(0, nil, "\(e)")
            default: break
            }
        }
        c.start(queue: q)
        q.asyncAfter(deadline: .now() + timeout) { finish(0, nil, "timeout") }
    }
    func httpPing(_ m: String, _ host: String, _ port: UInt16, tls: Bool, done: @escaping Done) {
        guard let pk = peerKey else { done(nil, "no peer"); return }
        let nonce = randHex(8), msg = makeMsg(m, me, "PING", nonce, pk)
        var finished = false
        pending[nonce] = { v in if !finished { finished = true; done(v, nil) } }
        httpRequest(host: host, port: port, tls: tls, path: "/p2p?m=" + msg.replacingOccurrences(of: "|", with: "%7C")) { status, body, err, iface in
            if let b = body { self.dispatch(b, via: "\(m) \(host):\(port) HTTP \(status) [\(iface)]") { _ in } }
            if !finished { finished = true; self.pending[nonce] = nil; done(nil, err ?? "HTTP \(status) without PONG") }
        }
    }
    func wsParams(tls: Bool) -> NWParameters {
        let params: NWParameters = tls ? tlsParams() : .tcp
        let wso = NWProtocolWebSocket.Options(); wso.autoReplyPing = true
        params.defaultProtocolStack.applicationProtocols.insert(wso, at: 0)
        return params
    }
    func wsPing(_ m: String, url: String, tls: Bool, done: @escaping Done) {
        guard let u = URL(string: url) else { done(nil, "bad url"); return }
        let c = NWConnection(to: .url(u), using: params(wsParams(tls: tls)))
        var finished = false
        func finish(_ v: String?, _ e: String?) { if finished { return }; finished = true; done(v, e); c.cancel() }
        c.stateUpdateHandler = { st in
            switch st {
            case .ready:
                self.msgReceive(c, via: "\(m) \(url) [\(self.ifTag(c))]") { self.wsSend(c, $0) }
                self.ping(m, timeout: 6, interval: 2, send: { self.wsSend(c, $0) }) { v in finish(v, v == nil ? "no PONG" : nil) }
            case .failed(let e): finish(nil, "\(e)")
            case .waiting(let e): finish(nil, "\(e)")
            default: break
            }
        }
        c.start(queue: q)
        q.asyncAfter(deadline: .now() + 9) { finish(nil, "timeout") }
    }

    /// Cancels listeners, browsers and sockets; pending pings end with no PONG.
    func stop() {
        alive = false
        for k in keep {
            if let l = k as? NWListener { l.cancel() }
            else if let b = k as? NWBrowser { b.cancel() }
            else if let s = k as? UDPSock { s.shutdown() }
            else if let c = k as? NWConnection { c.cancel() }
        }
        keep = []
    }
}
