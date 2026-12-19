import Foundation

/// The USB coordination protocol (phone side). The phone listens on 127.0.0.1:47130; usbmux
/// forwards the PC's connections there. One JSON object per line, `t` names the message.
/// app/docs/setup-architecture.md holds the contract; this file is the phone's reading of it.
public enum LinkWire {
    public static let port: UInt16 = 47130
    /// phone ports of the different-network set (clear of Files' speed test, 47100-47120)
    public static let diffPorts: [String: UInt16] = ["udp": 47131, "tcp": 47132, "quic": 47133]
    /// 2: each set's details go in their own `blob` once ready, WebRTC offers and answers in `rtc`.
    public static let version = 2
    /// `profiles` capability in `hello`: the sender understands profile, profiles, profile_ack
    /// and forget_profile.
    public static let profilesVersion = 1
}

/// A connection profile as the PC sends it (`profile`, and the items of `profiles`). The link is
/// the PC's stored link without its private key (kept as JSON: the phone reads what it needs);
/// null when no wireless method worked on that network.
public struct WireProfile: Equatable, Sendable {
    public var id: String
    public var name: String
    public var active: Bool
    /// `{"label":..,"kind":"wifi"|"wired"|"hotspot"|"unknown"}`, display only
    public var network: JSONValue
    public var link: JSONValue?
    /// "auto" (Bluetooth when available, else the cable) or "wired"; nil: the PC's global default
    public var transport: String?
    public var createdMs: Double
    public var updatedMs: Double
    public var lastUsedMs: Double

    public init(id: String, name: String, active: Bool = false, network: JSONValue = .null, link: JSONValue? = nil,
                transport: String? = nil, createdMs: Double = 0, updatedMs: Double = 0, lastUsedMs: Double = 0) {
        self.id = id; self.name = name; self.active = active; self.network = network; self.link = link; self.transport = transport
        self.createdMs = createdMs; self.updatedMs = updatedMs; self.lastUsedMs = lastUsedMs
    }

    public var json: JSONValue {
        var o: [String: JSONValue] = ["id": .string(id), "name": .string(name), "active": .bool(active), "network": network,
                 "link": link ?? .null, "created_ms": .number(createdMs), "updated_ms": .number(updatedMs),
                 "last_used_ms": .number(lastUsedMs)]
        if let t = transport { o["transport"] = .string(t) }
        return .object(o)
    }

    public init?(json v: JSONValue) {
        guard let id = v["id"]?.string, !id.isEmpty else { return nil }
        let link = v["link"]
        self.init(id: id, name: v["name"]?.string ?? "", active: v["active"]?.bool ?? false, network: v["network"] ?? .null,
                  link: link == .null ? nil : link, transport: v["transport"]?.string, createdMs: v["created_ms"]?.double ?? 0,
                  updatedMs: v["updated_ms"]?.double ?? 0, lastUsedMs: v["last_used_ms"]?.double ?? 0)
    }
}

/// Which family a method belongs to. The PC can't know which applies, so a run probes both.
public enum ProbeSet: String, Codable, CaseIterable, Sendable {
    case same   // same Wi-Fi network (never leaves the shared Wi-Fi)
    case diff   // different networks (STUN, port mapping, punching; may use cellular)
}

/// One row of the result stream: `dir` out = phone sent PING and got PONG, in = PC's PING arrived.
public struct ProbeResult: Equatable, Sendable {
    public var method: String
    public var set: ProbeSet
    public var dir: String          // "out" | "in"
    public var ok: Bool
    public var detail: String
    public var iface: String        // "en0 wifi", "pdp_ip0 cellular", "" when unknown
    public var status: String       // OK, FAIL, n/a, RELAY (detail of `ok`)

    public init(method: String, set: ProbeSet, dir: String, ok: Bool, detail: String, iface: String, status: String? = nil) {
        self.method = method; self.set = set; self.dir = dir; self.ok = ok
        self.detail = detail; self.iface = iface; self.status = status ?? (ok ? "OK" : "FAIL")
    }
}

/// Throughput, loss and latency of one method, phone -> PC unless noted.
public struct LinkMetrics: Equatable, Codable, Sendable {
    public var method: String
    public var set: ProbeSet
    public var ok: Bool
    public var detail: String
    public var reliable: Bool
    public var secs: Double
    // phone -> PC load (counts as the PC reported them; nil when the PC sent no report)
    public var sent: Int
    public var sentBytes: Int
    public var received: Int?
    public var reordered: Int?
    public var duplicated: Int?
    public var lossPct: Double?
    public var throughputMbps: Double?
    // stall latency (reliable methods): longest gap between send completions on the phone, and
    // the longest gap between arrivals the PC reported
    public var stallMaxMs: Double?
    public var peerStallMaxMs: Double?
    // round trip (echo frames, idle link)
    public var rttSamples: Int
    public var rttP50Ms: Double?
    public var rttP99Ms: Double?
    public var jitterMs: Double?
    // PC -> phone load that arrived during the window (if the PC sent any)
    public var inReceived: Int?
    public var inReordered: Int?
    public var inDuplicated: Int?
    public var inBytes: Int?
    public var inStallMaxMs: Double?
    /// Matched-load round data (measurement v2), the same JSON the PC reads as `RoundData`
    public var round: JSONValue?

    public init(method: String, set: ProbeSet, ok: Bool, detail: String, reliable: Bool, secs: Double) {
        self.method = method; self.set = set; self.ok = ok; self.detail = detail
        self.reliable = reliable; self.secs = secs
        sent = 0; sentBytes = 0; rttSamples = 0
    }

    public var json: JSONValue {
        func n(_ v: Double?) -> JSONValue { v.map { .number(($0 * 1000).rounded() / 1000) } ?? .null }
        func i(_ v: Int?) -> JSONValue { v.map { .number(Double($0)) } ?? .null }
        var o = jsonBase(n, i)
        if let r = round, var m = o.object { m["round"] = r; o = .object(m) }
        return o
    }

    private func jsonBase(_ n: (Double?) -> JSONValue, _ i: (Int?) -> JSONValue) -> JSONValue {
        .object([
            "t": "metrics", "method": .string(method), "set": .string(set.rawValue), "ok": .bool(ok),
            "detail": .string(detail), "side": "phone", "reliable": .bool(reliable), "secs": n(secs),
            "out": .object([
                "sent": i(sent), "sent_bytes": i(sentBytes), "received": i(received), "reordered": i(reordered),
                "duplicated": i(duplicated), "loss_pct": n(lossPct), "throughput_mbps": n(throughputMbps),
                "stall_max_ms": n(stallMaxMs), "peer_stall_max_ms": n(peerStallMaxMs),
            ]),
            "rtt": .object(["samples": i(rttSamples), "p50_ms": n(rttP50Ms), "p99_ms": n(rttP99Ms), "jitter_ms": n(jitterMs)]),
            "in": .object([
                "received": i(inReceived), "reordered": i(inReordered), "duplicated": i(inDuplicated),
                "bytes": i(inBytes), "stall_max_ms": n(inStallMaxMs),
            ]),
        ])
    }
}

/// Coordination messages. `unknown` keeps anything newer so the session can ignore it.
public enum LinkMessage: Equatable {
    /// `profiles`: the capability (0 = none); `mode` "reconnect" (PC to phone): take profiles, run no probe
    case hello(v: Int, role: String, profiles: Int = 0, mode: String? = nil)
    case blob(side: String, data: JSONValue)
    /// a WebRTC offer (phone) or answer (PC) for one set, sent once gathered
    case rtc(set: String, sdp: String)
    case clock(JSONValue)                               // whole object; the phone echoes it with its own time
    case run(id: Int, set: String, secs: Int)
    case result(ProbeResult)
    case done(id: Int)
    /// `round`: measurement v2, one matched-load round (idle, audio, saturation, video) answered with `round` data
    case measure(method: String, set: ProbeSet?, secs: Int, round: Int? = nil)
    case metrics(LinkMetrics)
    case choose(method: String, set: ProbeSet?, addr: String?)
    case ack(of: String, method: String, ok: Bool, detail: String)
    case error(String)
    case profile(WireProfile)
    case profileAck(id: String, ok: Bool, detail: String)
    case profiles(list: [WireProfile], active: String?)
    case forgetProfile(id: String)
    case unknown(String, JSONValue)

    public var json: JSONValue {
        switch self {
        case .hello(let v, let role, let profiles, let mode):
            var o: [String: JSONValue] = ["t": "hello", "v": .number(Double(v)), "role": .string(role)]
            if profiles > 0 { o["profiles"] = .number(Double(profiles)) }
            if let m = mode { o["mode"] = .string(m) }
            return .object(o)
        case .blob(let side, let data): return ["t": "blob", "side": .string(side), "data": data]
        case .rtc(let set, let sdp): return ["t": "rtc", "set": .string(set), "sdp": .string(sdp)]
        case .clock(let o): return o
        case .run(let id, let set, let secs):
            return ["t": "run", "id": .number(Double(id)), "set": .string(set), "secs": .number(Double(secs))]
        case .result(let r):
            return ["t": "result", "method": .string(r.method), "set": .string(r.set.rawValue), "dir": .string(r.dir),
                    "ok": .bool(r.ok), "status": .string(r.status), "detail": .string(r.detail), "if": .string(r.iface)]
        case .done(let id): return ["t": "done", "id": .number(Double(id))]
        case .measure(let m, let set, let secs, let round):
            var o: [String: JSONValue] = ["t": "measure", "method": .string(m), "secs": .number(Double(secs))]
            if let s = set { o["set"] = .string(s.rawValue) }
            if let r = round { o["round"] = .number(Double(r)) }
            return .object(o)
        case .metrics(let m): return m.json
        case .choose(let m, let set, let addr):
            var o: [String: JSONValue] = ["t": "choose", "method": .string(m)]
            if let s = set { o["set"] = .string(s.rawValue) }
            if let a = addr { o["addr"] = .string(a) }
            return .object(o)
        case .ack(let of, let m, let ok, let d):
            return ["t": "ack", "of": .string(of), "method": .string(m), "ok": .bool(ok), "detail": .string(d)]
        case .error(let d): return ["t": "error", "detail": .string(d), "msg": .string(d)]   // the PC reads msg
        case .profile(let p):
            guard var o = p.json.object else { return .null }
            o["t"] = "profile"
            return .object(o)
        case .profileAck(let id, let ok, let d): return ["t": "profile_ack", "id": .string(id), "ok": .bool(ok), "detail": .string(d)]
        case .profiles(let list, let active):
            var o: [String: JSONValue] = ["t": "profiles", "list": .array(list.map(\.json))]
            if let a = active { o["active"] = .string(a) }
            return .object(o)
        case .forgetProfile(let id): return ["t": "forget_profile", "id": .string(id)]
        case .unknown(_, let o): return o
        }
    }

    public var line: String { json.jsonText() + "\n" }

    /// Parses one line. Returns nil for text that is not a JSON object with a string `t`.
    public static func parse(_ line: String) -> LinkMessage? {
        guard let v = JSONValue.parse(line), let t = v["t"]?.string else { return nil }
        func set(_ k: String) -> ProbeSet? { v[k]?.string.flatMap(ProbeSet.init(rawValue:)) }
        switch t {
        case "hello": return .hello(v: v["v"]?.int ?? 0, role: v["role"]?.string ?? "", profiles: v["profiles"]?.int ?? 0, mode: v["mode"]?.string)
        case "blob":
            guard let data = v["data"] else { return .unknown(t, v) }
            return .blob(side: v["side"]?.string ?? "", data: data)
        case "rtc": return .rtc(set: v["set"]?.string ?? "", sdp: v["sdp"]?.string ?? "")
        case "clock": return .clock(v)
        case "run": return .run(id: v["id"]?.int ?? 0, set: v["set"]?.string ?? "all", secs: v["secs"]?.int ?? 60)
        case "result":
            return .result(ProbeResult(method: v["method"]?.string ?? "", set: set("set") ?? .same, dir: v["dir"]?.string ?? "out",
                                       ok: v["ok"]?.bool ?? false, detail: v["detail"]?.string ?? "", iface: v["if"]?.string ?? "",
                                       status: v["status"]?.string))
        case "done": return .done(id: v["id"]?.int ?? 0)
        case "measure":
            guard let m = v["method"]?.string else { return .unknown(t, v) }
            return .measure(method: m, set: set("set"), secs: v["secs"]?.int ?? 5, round: v["round"]?.int)
        case "choose":
            return .choose(method: v["method"]?.string ?? "", set: set("set"), addr: v["addr"]?.string)
        case "ack":
            return .ack(of: v["of"]?.string ?? "", method: v["method"]?.string ?? "", ok: v["ok"]?.bool ?? false,
                        detail: v["detail"]?.string ?? "")
        case "error": return .error(v["detail"]?.string ?? v["msg"]?.string ?? "")
        case "profile":
            guard let p = WireProfile(json: v) else { return .unknown(t, v) }
            return .profile(p)
        case "profile_ack": return .profileAck(id: v["id"]?.string ?? "", ok: v["ok"]?.bool ?? false, detail: v["detail"]?.string ?? "")
        case "profiles":
            guard case .array(let items)? = v["list"] else { return .unknown(t, v) }
            return .profiles(list: items.compactMap(WireProfile.init(json:)), active: v["active"]?.string)
        case "forget_profile":
            guard let id = v["id"]?.string else { return .unknown(t, v) }
            return .forgetProfile(id: id)
        default: return .unknown(t, v)
        }
    }
}

/// Splits a byte stream into lines (LF, an optional CR before it is dropped).
public struct LineBuffer {
    private var buf: [UInt8] = []
    public let maxLine: Int
    public init(maxLine: Int = 4 << 20) { self.maxLine = maxLine }

    /// Appends bytes and returns every complete line. A line longer than `maxLine` is dropped.
    public mutating func push(_ bytes: [UInt8]) -> [String] {
        buf.append(contentsOf: bytes)
        var out: [String] = []
        var start = 0
        while let nl = buf[start...].firstIndex(of: 0x0A) {
            var end = nl
            if end > start, buf[end - 1] == 0x0D { end -= 1 }
            if end - start <= maxLine { out.append(String(decoding: buf[start..<end], as: UTF8.self)) }
            start = nl + 1
        }
        buf.removeFirst(start)
        if buf.count > maxLine { buf.removeAll() }
        return out
    }
}

/// In-band measurement frames sent over the method being measured (text, one per line on stream
/// methods, one per datagram/message otherwise). Both ends understand all of them.
///   P2PM|method|seq|sendMs|pad      numbered load frame (counted, not answered)
///   P2PE|method|seq|sendMs          echo request (answered at once with P2PF, same fields)
///   P2PF|method|seq|sendMs          echo reply
///   P2PS|method|sent|bytes          end of load; the receiver answers with P2PR
///   P2PR|method|received|reordered|duplicated|bytes|stallMaxMs
public enum MeasureFrame: Equatable {
    case data(method: String, seq: Int, sendMs: Double, pad: Int)
    case echo(method: String, seq: Int, sendMs: Double)
    case echoReply(method: String, seq: Int, sendMs: Double)
    case summary(method: String, sent: Int, bytes: Int)
    case report(method: String, received: Int, reordered: Int, duplicated: Int, bytes: Int, stallMaxMs: Double)
    /// `P2PW|m|step|kbps|seq0|count`: the sender's next load frames belong to `step` (open-ended when count is huge)
    case sweepStart(method: String, step: Int, kbps: Int, seq0: Int, count: Int)
    /// `P2PQ|m|step`: report that step
    case sweepQuery(method: String, step: Int)
    /// `P2PG|m|step|expected|received|owdP50|owdP90|gapMs|reorder|runs|spanMs|bytes`
    case sweepReport(method: String, step: Int, stats: SweepStats)

    public var method: String {
        switch self {
        case .data(let m, _, _, _), .echo(let m, _, _), .echoReply(let m, _, _), .summary(let m, _, _), .report(let m, _, _, _, _, _),
             .sweepStart(let m, _, _, _, _), .sweepQuery(let m, _), .sweepReport(let m, _, _): return m
        }
    }

    public var text: String {
        func ms(_ v: Double) -> String { String(format: "%.3f", v) }
        switch self {
        case .data(let m, let s, let t, let pad):
            let head = "P2PM|\(m)|\(s)|\(ms(t))|"
            return head + String(repeating: "x", count: max(0, pad - head.utf8.count))
        case .echo(let m, let s, let t): return "P2PE|\(m)|\(s)|\(ms(t))"
        case .echoReply(let m, let s, let t): return "P2PF|\(m)|\(s)|\(ms(t))"
        case .summary(let m, let n, let b): return "P2PS|\(m)|\(n)|\(b)"
        case .report(let m, let r, let o, let d, let b, let st): return "P2PR|\(m)|\(r)|\(o)|\(d)|\(b)|\(ms(st))"
        case .sweepStart(let m, let s, let k, let q, let c): return "P2PW|\(m)|\(s)|\(k)|\(q)|\(c)"
        case .sweepQuery(let m, let s): return "P2PQ|\(m)|\(s)"
        case .sweepReport(let m, let s, let g):
            return "P2PG|\(m)|\(s)|\(g.expected)|\(g.received)|\(ms(g.owdP50))|\(ms(g.owdP90))|\(ms(g.gapMs))|\(g.reorder)|\(g.runs)|\(ms(g.spanMs))|\(g.bytes)"
        }
    }

    public static func isFrame(_ s: Substring) -> Bool {
        s.hasPrefix("P2PM|") || s.hasPrefix("P2PE|") || s.hasPrefix("P2PF|") || s.hasPrefix("P2PS|") || s.hasPrefix("P2PR|")
            || s.hasPrefix("P2PW|") || s.hasPrefix("P2PQ|") || s.hasPrefix("P2PG|")
    }

    public static func parse<S: StringProtocol>(_ input: S) -> MeasureFrame? {
        let s = String(input)
        let p = s.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard p.count >= 2 else { return nil }
        let m = p[1]
        func i(_ k: Int) -> Int? { k < p.count ? Int(p[k]) : nil }
        func d(_ k: Int) -> Double? { k < p.count ? Double(p[k]) : nil }
        switch p[0] {
        // pad of a parsed load frame is its whole length in bytes (what `text` pads it to)
        case "P2PM": guard let q = i(2), let t = d(3) else { return nil }; return .data(method: m, seq: q, sendMs: t, pad: s.utf8.count)
        case "P2PE": guard let s = i(2), let t = d(3) else { return nil }; return .echo(method: m, seq: s, sendMs: t)
        case "P2PF": guard let s = i(2), let t = d(3) else { return nil }; return .echoReply(method: m, seq: s, sendMs: t)
        case "P2PS": guard let n = i(2), let b = i(3) else { return nil }; return .summary(method: m, sent: n, bytes: b)
        case "P2PR":
            guard let r = i(2), let o = i(3), let du = i(4), let b = i(5) else { return nil }
            return .report(method: m, received: r, reordered: o, duplicated: du, bytes: b, stallMaxMs: d(6) ?? 0)
        case "P2PW": guard let s = i(2), let k = i(3), let q = i(4), let c = i(5) else { return nil }; return .sweepStart(method: m, step: s, kbps: k, seq0: q, count: c)
        case "P2PQ": guard let s = i(2) else { return nil }; return .sweepQuery(method: m, step: s)
        case "P2PG":
            guard let s = i(2), let e = i(3), let r = i(4) else { return nil }
            return .sweepReport(method: m, step: s, stats: SweepStats(expected: e, received: r, owdP50: d(5) ?? 0, owdP90: d(6) ?? 0, gapMs: d(7) ?? 0,
                                                                       reorder: i(8) ?? 0, runs: i(9) ?? 0, spanMs: d(10) ?? 0, bytes: i(11) ?? 0))
        default: return nil
        }
    }
}
