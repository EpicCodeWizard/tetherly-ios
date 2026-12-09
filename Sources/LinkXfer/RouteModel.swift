// The route model: a path model per method, an expected utility per traffic class, a plan.
// Twin of crates/linkxfer/src/{model,measured,plan}.rs; both must give the same numbers
// (shared vectors in protocol/test-vectors/linkplan). The math is documented in
// app/docs/setup-architecture.md, "Route model and transport".

import Foundation

public let priorUtility = 0.30
public let payloadBytes = 1160.0
let hdrOverhead = 1.04

public enum TrafficClass: String, CaseIterable, Sendable {
    case liveVideo = "live_video"
    case liveAudio = "live_audio"
    case interactive
    case message
    case bulk

    public var title: String {
        switch self {
        case .liveVideo: return "Live video"
        case .liveAudio: return "Live audio"
        case .interactive: return "Interactive"
        case .message: return "Message"
        case .bulk: return "Bulk"
        }
    }
}

/// What a feature declares about its stream. Every field has a per-class default.
public struct StreamSpec: Sendable, Equatable {
    public var cls: TrafficClass
    public var bitrateMbps: Double
    public var deadlineMs: Double
    public var rateHz: Double
    public var msgBytes: Double
    public var coexistBulk: Double

    public static func defaultFor(_ c: TrafficClass) -> StreamSpec {
        let (b, d, r, m): (Double, Double, Double, Double)
        switch c {
        case .liveVideo: (b, d, r, m) = (50, 60, 60, 0)
        case .liveAudio: (b, d, r, m) = (0.128, 40, 50, 320)
        case .interactive: (b, d, r, m) = (0.02, 100, 120, 48)
        case .message: (b, d, r, m) = (0.05, 300, 2, 65536)
        case .bulk: (b, d, r, m) = (0, 0, 0, 256 * 1048576)
        }
        return StreamSpec(cls: c, bitrateMbps: b, deadlineMs: d, rateHz: r, msgBytes: m, coexistBulk: 0.15)
    }
}

public struct Rtt: Sendable, Equatable {
    public var n = 0
    public var p50 = 0.0, p90 = 0.0, p99 = 0.0, p999 = 0.0, max = 0.0, jitter = 0.0
    public var ci99: (Double, Double)?
    public init(n: Int = 0, p50: Double = 0, p90: Double = 0, p99: Double = 0, p999: Double = 0, max: Double = 0, jitter: Double = 0) {
        self.n = n; self.p50 = p50; self.p90 = p90; self.p99 = p99; self.p999 = p999; self.max = max; self.jitter = jitter
    }
    public static func == (a: Rtt, b: Rtt) -> Bool {
        a.n == b.n && a.p50 == b.p50 && a.p90 == b.p90 && a.p99 == b.p99 && a.p999 == b.p999 && a.max == b.max && a.jitter == b.jitter
    }

    /// Missing upper quantiles extrapolated from the ones present, monotone.
    public func filled() -> Rtt {
        var r = self
        r.p50 = Swift.max(r.p50, 0.05)
        r.p99 = Swift.max(r.p99, r.p50)
        if r.p90 <= 0 { r.p90 = r.p50 + 0.6 * (r.p99 - r.p50) }
        r.p90 = Swift.min(Swift.max(r.p90, r.p50), r.p99)
        if r.p999 <= 0 { r.p999 = r.p99 + 0.35 * (r.p99 - r.p50) }
        r.p999 = Swift.max(r.p999, r.p99)
        if r.max <= 0 { r.max = r.p999 * 1.2 }
        r.max = Swift.max(r.max, r.p999)
        r.jitter = r.jitter > 0 ? r.jitter : 0.15 * (r.p90 - r.p50) + 0.3
        return r
    }

    init(json j: [String: Any]) {
        self.init(n: Int(j.num("n") ?? 0), p50: j.num("p50") ?? 0, p90: j.num("p90") ?? 0, p99: j.num("p99") ?? 0,
                  p999: j.num("p999") ?? 0, max: j.num("max") ?? 0, jitter: j.num("jitter") ?? 0)
    }
}

extension Dictionary where Key == String, Value == Any {
    func num(_ k: String) -> Double? {
        if let d = self[k] as? Double { return d }
        if let i = self[k] as? Int { return Double(i) }
        if let n = self[k] as? NSNumber { return n.doubleValue }
        return nil
    }
    func bool(_ k: String) -> Bool? { self[k] as? Bool }
    func str(_ k: String) -> String? { self[k] as? String }
    func obj(_ k: String) -> [String: Any]? { self[k] as? [String: Any] }
    func arr(_ k: String) -> [Any]? { self[k] as? [Any] }
}

public struct Recovery: Sendable, Equatable {
    public var mode = ""
    public var fecRatio = 0.0
    public var copies = 1
    public var nack = false
    public var fastRetransmit = false
    public var nodelay = false
    public var staleDrop = false
    public var chunkKiB = 0
    public var window = 0
    public var interleave = 0
    public var bitrateMbps = 0.0
    public var note = ""
    public init() {}

    init(json j: [String: Any]) {
        mode = j.str("mode") ?? ""; fecRatio = j.num("fec_ratio") ?? 0; copies = Int(j.num("copies") ?? 1)
        nack = j.bool("nack") ?? false; fastRetransmit = j.bool("fast_retransmit") ?? false; nodelay = j.bool("nodelay") ?? false
        staleDrop = j.bool("stale_drop") ?? false; chunkKiB = Int(j.num("chunk_kib") ?? 0); window = Int(j.num("window") ?? 0)
        interleave = Int(j.num("interleave") ?? 0); bitrateMbps = j.num("bitrate_mbps") ?? 0; note = j.str("note") ?? ""
    }
}

public struct Eval: Sendable {
    public var score = 0.0, raw = 0.0, pOk = 1.0, quality = 1.0, mbps = 0.0, latencyMs = 0.0
    public var recovery = Recovery()
    public var reason = ""
}

public struct PathModel: Sendable {
    public var reliable: Bool
    public var measured = true
    public var capMbps: Double
    public var capped = false
    public var loss = 0.0
    public var burst = 1.0
    public var reorder = 0.0
    public var idle: Rtt
    public var audio: Rtt?
    public var video: Rtt?
    public var sat: Rtt?
    public var matched = false
    public var gapMs = 0.0
    public var windowS = 5.0
    public var gapWeight = 0.5
    public var setupMs = 0.0
    public var warmupMs = 0.0
    public var conf = 0.8

    public init(reliable: Bool, capMbps: Double, rtt: Rtt) {
        self.reliable = reliable; self.capMbps = capMbps; self.idle = rtt.filled()
    }

    public var bloatMs: Double {
        if let s = sat { return Swift.max(s.p50 - idle.p50, 0) }
        return 0.5 * (idle.p99 - idle.p50)
    }

    func rttFor(_ c: TrafficClass, util: Double) -> Rtt {
        switch c {
        case .interactive, .message, .bulk: return idle
        case .liveAudio: return audio ?? idle
        case .liveVideo:
            if let v = video { return v }
            if let s = sat {
                let w = pow(Swift.min(Swift.max(util, 0), 1), 2)
                return lerpRtt(idle, s, w)
            }
            return idle
        }
    }

    func rttShared(_ c: TrafficClass, util: Double, coexist: Double) -> Rtt {
        var r = rttFor(c, util: util)
        let add = Swift.min(Swift.max(coexist, 0), 1) * bloatMs
        r.p90 += 0.5 * add; r.p99 += add; r.p999 += add; r.max += add
        return r
    }
}

func lerpRtt(_ a: Rtt, _ b: Rtt, _ w: Double) -> Rtt {
    func l(_ x: Double, _ y: Double) -> Double { x + (y - x) * w }
    return Rtt(n: Swift.min(a.n, b.n), p50: l(a.p50, b.p50), p90: l(a.p90, b.p90), p99: l(a.p99, b.p99), p999: l(a.p999, b.p999), max: l(a.max, b.max), jitter: l(a.jitter, b.jitter))
}

func sigmoid(_ x: Double) -> Double { 1.0 / (1.0 + exp(-x)) }

/// P(X > k) for X ~ Binomial(n, p).
public func binomTailGt(_ n: Int, _ p: Double, _ k: Int) -> Double {
    if p <= 0 || k >= n { return 0 }
    if p >= 1 { return 1 }
    let q = 1 - p
    var pmf = exp(Double(n) * log(q))
    var cdf = pmf
    var i = 0
    while i < k {
        pmf *= Double(n - i) / Double(i + 1) * p / q
        cdf += pmf
        i += 1
    }
    return Swift.min(Swift.max(1 - cdf, 0), 1)
}

public func condLoss(_ p: Double, _ b: Double) -> Double {
    Swift.min(Swift.max(1 - (1 - p) / Swift.max(b, 1), p), Swift.max(0.995, p))
}

func roundsAt(_ q: Double, _ p: Double, _ pc: Double) -> Double {
    if p <= 1e-12 { return 0 }
    return Swift.max(log((1 - q) / p) / log(Swift.min(Swift.max(pc, 1e-9), 0.999)), 0)
}

/// P(one-way delay <= t) from the RTT quantiles (one way = RTT / 2), interpolated in ln(survival).
public func delayCdf(_ r: Rtt, _ t: Double) -> Double {
    let pts: [(Double, Double)] = [
        (0, 0), (0.4 * r.p50 / 2, log(0.97)), (r.p50 / 2, log(0.5)), (r.p90 / 2, log(0.1)),
        (r.p99 / 2, log(0.01)), (r.p999 / 2, log(0.001)), (r.max / 2, log(0.0002)),
    ]
    if t <= 0 { return 0 }
    var prev = pts[0]
    for (pt, ls) in pts.dropFirst() {
        if pt <= prev.0 + 1e-9 { continue }
        if t <= pt {
            let f = (t - prev.0) / (pt - prev.0)
            return 1 - exp(prev.1 + (ls - prev.1) * f)
        }
        prev = (pt, ls)
    }
    let tailScale = Swift.max(r.max / 2 - r.p99 / 2, 1) / 2
    return 1 - exp(prev.1 - (t - prev.0) / tailScale)
}

func outage(_ p: PathModel, _ deadline: Double) -> Double {
    let g = p.gapMs / (Swift.max(p.windowS, 0.5) * 1000)
    let gate = sigmoid((p.gapMs - deadline) / (0.5 * deadline + 1))
    return Swift.min(Swift.max(g * gate * p.gapWeight, 0), 0.9)
}

func lossAt(_ p: PathModel, _ rate: Double) -> Double {
    let x = rate / Swift.max(p.capMbps, 1e-6)
    let over = x > 1 ? 1 - 1 / x : 0
    return Swift.min(Swift.max(p.loss + (1 - p.loss) * over, 0), 1)
}

func shrink(_ raw: Double, _ conf: Double) -> Double {
    let c = Swift.min(Swift.max(conf, 0), 1)
    return c * raw + (1 - c) * priorUtility
}

public func quality(_ x: Double) -> Double {
    let k = 3.0
    return Swift.min(Swift.max((1 - exp(-k * Swift.min(Swift.max(x, 0), 1))) / (1 - exp(-k)), 0), 1)
}

public func evaluate(_ p: PathModel, _ spec: StreamSpec) -> Eval {
    var e: Eval
    switch spec.cls {
    case .liveVideo: e = evalVideo(p, spec)
    case .liveAudio: e = evalAudio(p, spec)
    case .interactive: e = evalInteractive(p, spec)
    case .message: e = evalMessage(p, spec)
    case .bulk: e = evalBulk(p, spec)
    }
    e.score = shrink(e.raw, p.conf)
    return e
}

func baseRecovery(_ p: PathModel) -> Recovery {
    var r = Recovery()
    r.mode = p.reliable ? "stream" : "datagram"
    r.copies = 1
    r.nodelay = p.reliable
    return r
}

func fmt(_ v: Double, _ d: Int) -> String { String(format: "%.\(d)f", v) }

func evalVideo(_ p: PathModel, _ s: StreamSpec) -> Eval {
    let d = s.deadlineMs
    let capUse = p.capMbps * (p.capped ? 1.5 : 1.0) * (p.reliable ? 0.9 : 0.95)
    let fecs: [Double] = p.reliable ? [0] : [0, 0.03, 0.06, 0.1, 0.15, 0.25, 0.4, 0.6]
    var best: (u: Double, pOk: Double, q: Double, b: Double, lat: Double, rec: Recovery, util: Double)?
    for frac in [1.0, 0.75, 0.5, 0.35, 0.25, 0.15, 0.1, 0.05, 0.03, 0.02, 0.01] {
        let b = s.bitrateMbps * frac
        for rho in fecs {
            let sent = b * (1 + rho) * hdrOverhead
            let util = Swift.min(sent / Swift.max(capUse, 1e-6), 1.5)
            let r = p.rttShared(.liveVideo, util: util, coexist: s.coexistBulk)
            let frameBytes = b * 1e6 / 8 / Swift.max(s.rateHz, 1)
            let ser = frameBytes * 8 / (Swift.max(capUse, 1e-6) * 1e3)
            let k = Int(Swift.max((frameBytes / payloadBytes).rounded(.up), 1))
            let queue = p.bloatMs * pow(Swift.min(util, 1), 2)
            let onTime = delayCdf(r, d - ser - queue)
            var pOk: Double
            var nack = false
            if p.reliable {
                pOk = onTime
            } else {
                let pl = lossAt(p, sent)
                let rr = Int((rho * Double(k)).rounded(.up))
                let n = k + rr
                let burst = Swift.max(p.burst, 1)
                let clustersOk = Int((Double(rr) / burst).rounded(.down))
                let pf = binomTailGt(n, pl / burst, clustersOk)
                let t1 = r.p50 / 2 + ser + queue
                let rttBack = r.p90 + r.jitter + 1
                let fnack = sigmoid((d - t1 - rttBack) / (r.jitter + 2))
                pOk = (1 - pf + pf * fnack * (1 - pl)) * onTime
                nack = fnack > 0.2
            }
            let over = b > capUse ? exp(-(b / capUse - 1) * 4) : 1.0
            let om = 1 - outage(p, d)
            let q = quality(frac)
            let u = q * pOk * om * over * (1 - 0.3 * rho * rho * Swift.min(util, 1))
            if best == nil || u > best!.u {
                var rec = baseRecovery(p)
                rec.fecRatio = rho
                rec.nack = nack
                rec.staleDrop = true
                rec.chunkKiB = Int((frameBytes / 1024).rounded(.up))
                rec.window = p.reliable ? Int(Swift.max(((b * 1e6 / 8 * 2 / Swift.max(s.rateHz, 1)) / 1024).rounded(.up), 64)) : 0
                rec.interleave = 1
                rec.bitrateMbps = b
                rec.note = p.capped ? "capacity is a lower bound" : ""
                best = (u, pOk * om * over, q, b, r.p99 / 2 + ser + queue, rec, util)
            }
        }
    }
    let x = best!
    let how = p.reliable ? "stream with stale-frame drop" : "fec \(fmt(x.rec.fecRatio * 100, 0))%\(x.rec.nack ? " + nack" : "")"
    let reason = "\(fmt(x.pOk * 100, 0))% of frames on time by \(fmt(d, 0)) ms at \(fmt(x.b, 1)) of \(fmt(s.bitrateMbps, 0)) Mbit/s (quality \(fmt(x.q, 2))); one-way p99 \(fmt(x.lat, 0)) ms, utilisation \(fmt(x.util * 100, 0))%, \(how)"
    return Eval(score: 0, raw: x.u, pOk: x.pOk, quality: x.q, mbps: x.b, latencyMs: x.lat, recovery: x.rec, reason: reason)
}

func evalAudio(_ p: PathModel, _ s: StreamSpec) -> Eval {
    let d = s.deadlineMs
    let r = p.rttShared(.liveAudio, util: 0.1, coexist: s.coexistBulk)
    let ser = s.msgBytes * 8 / (Swift.max(p.capMbps, 1e-6) * 1e3)
    let grid: [Int] = p.reliable ? [1] : [1, 2, 3]
    var best: (u: Double, pOk: Double, m: Int)?
    for m in grid {
        let sent = s.bitrateMbps * Double(m) * hdrOverhead
        let pl = lossAt(p, sent)
        let pc = condLoss(pl, p.burst)
        let lostAll = p.reliable ? 0 : pl * pow(pc, Double(m - 1))
        let late1 = 1 - delayCdf(r, d - ser)
        let late = pow(late1, 1 + Double(m - 1) * 0.5)
        let jitPen = exp(-(r.p99 / 2 + 2 * r.jitter) / 250)
        let u = (1 - lostAll) * (1 - late) * (1 - outage(p, d)) * jitPen
        if best == nil || u > best!.u {
            best = (u, (1 - lostAll) * (1 - late) * (1 - outage(p, d)), m)
        }
    }
    let x = best!
    var rec = baseRecovery(p)
    rec.copies = x.m; rec.fecRatio = 0; rec.nack = false; rec.staleDrop = true; rec.bitrateMbps = s.bitrateMbps; rec.chunkKiB = 1
    let lat = r.p99 / 2
    let reason = "\(fmt(x.pOk * 100, 1))% of audio frames on time by \(fmt(d, 0)) ms at the audio operating point\(p.matched ? " (matched load)" : " (unmatched RTT)"); one-way p99 \(fmt(lat, 1)) ms, jitter \(fmt(r.jitter, 1)) ms, longest gap \(fmt(p.gapMs, 0)) ms, \(x.m) cop\(x.m == 1 ? "y" : "ies")"
    return Eval(score: 0, raw: x.u, pOk: x.pOk, quality: 1, mbps: s.bitrateMbps * Double(x.m), latencyMs: lat, recovery: rec, reason: reason)
}

func evalInteractive(_ p: PathModel, _ s: StreamSpec) -> Eval {
    let r = p.rttShared(.interactive, util: 0, coexist: s.coexistBulk)
    let (t50, t99, tmax) = (r.p50 / 2, r.p99 / 2, Swift.max(r.p999, r.max * 0.7) / 2)
    var (a50, a99, amax) = (t50, t99, tmax)
    var copies = 1
    if !p.reliable {
        copies = 2
        let pl = lossAt(p, s.bitrateMbps * 2)
        let pc = condLoss(pl, p.burst)
        let pe = pl * pc
        let rto = r.p50 + 2 * r.jitter + 1
        a50 += roundsAt(0.5, pe, pc) * rto
        a99 += roundsAt(0.99, pe, pc) * rto
        amax += roundsAt(0.9999, pe, pc) * rto
    }
    let t = 0.25 * a50 + 0.45 * a99 + 0.30 * amax
    let w = 1 - exp(-1.5 * outage(p, s.deadlineMs))
    let u = exp(-t / 100) * (1 - w)
    var rec = baseRecovery(p)
    rec.copies = copies; rec.fastRetransmit = true; rec.staleDrop = false; rec.chunkKiB = 1; rec.bitrateMbps = s.bitrateMbps
    let how = p.reliable ? "stream, no delay on write" : "\(copies) copies + fast retransmit"
    let reason = "tail latency at sparse load: one-way p50 \(fmt(a50, 1)) / p99 \(fmt(a99, 1)) / p99.9 \(fmt(amax, 1)) ms\(p.matched ? "" : " (unmatched RTT)"), longest gap \(fmt(p.gapMs, 0)) ms, \(how)"
    return Eval(score: 0, raw: u, pOk: 1, quality: 1, mbps: s.bitrateMbps, latencyMs: a99, recovery: rec, reason: reason)
}

func evalMessage(_ p: PathModel, _ s: StreamSpec) -> Eval {
    let r = p.rttShared(.message, util: 0, coexist: s.coexistBulk)
    let cap = Swift.max(p.capMbps, 1e-6) * (p.capped ? 1.5 : 1.0)
    let ser = s.msgBytes * 8 / (cap * 1e3)
    var (a50, a90, a99) = (r.p50 / 2 + ser, r.p90 / 2 + ser, r.p99 / 2 + ser)
    if !p.reliable {
        let n = Swift.max((s.msgBytes / payloadBytes).rounded(.up), 1)
        let pl = lossAt(p, s.bitrateMbps)
        let pm = 1 - pow(1 - pl, n)
        let pc = condLoss(pl, p.burst)
        let rto = r.p50 + 4 * r.jitter + 2
        a50 += roundsAt(0.5, pm, pc) * rto
        a90 += roundsAt(0.9, pm, pc) * rto
        a99 += roundsAt(0.99, pm, pc) * rto
    }
    let e = 0.5 * a50 + 0.3 * a90 + 0.2 * a99
    let u = exp(-e / 80) * (1 - outage(p, s.deadlineMs))
    var rec = baseRecovery(p)
    rec.nack = !p.reliable; rec.chunkKiB = 64; rec.window = 64
    let reason = "expected delivery \(fmt(e, 1)) ms for a \(fmt(s.msgBytes / 1024, 0)) KiB message (p50 \(fmt(a50, 1)), p99 \(fmt(a99, 1))), \(fmt(cap, 0)) Mbit/s\(p.reliable ? ", stream" : ", datagram with selective repeat")"
    return Eval(score: 0, raw: u, pOk: 1, quality: 1, mbps: cap, latencyMs: e, recovery: rec, reason: reason)
}

func evalBulk(_ p: PathModel, _ s: StreamSpec) -> Eval {
    let cap = p.capMbps * (p.capped ? 1.3 : 1.0)
    var g: Double
    var rec = baseRecovery(p)
    if p.reliable {
        g = cap * 0.97
        rec.chunkKiB = 256
        rec.window = Int(Swift.max((cap * 1e6 / 8 * p.idle.p50 / 1000 * 2 / 1024).rounded(.up), 256))
    } else {
        let eff = 0.92 * (1 - p.loss) * (payloadBytes / (payloadBytes + 40)) * (1 - 16.0 / 65536.0)
        let proactive = Swift.min(Swift.max(p.loss * (1 + 0.5 * Swift.max(p.burst, 1)) / (1 - p.loss), 0), 0.5) + 0.01
        let bdp = Int(Swift.max((cap * 1e6 / 8 * (p.idle.p50 + p.bloatMs * 0.5) / 1000 / payloadBytes * 2).rounded(.up), 32))
        g = cap * eff
        rec.fecRatio = proactive; rec.nack = true; rec.chunkKiB = 72; rec.window = bdp
        rec.interleave = Int(Swift.max(p.burst.rounded(.up), 1))
    }
    let om = 1 - 0.5 * outage(p, 1000)
    g *= om
    let tS = p.setupMs / 1000 + p.warmupMs / 1000 + s.msgBytes * 8 / (Swift.max(g, 1e-6) * 1e6) + 2 * p.idle.p50 / 1000
    let u = Swift.min(log(1 + g) / log(1001), 1)
    let how = p.reliable ? "stream transfer with chunk hashes" : "fec \(fmt(rec.fecRatio * 100, 0))% + selective repair at loss \(fmt(p.loss * 100, 1))%"
    let reason = "\(fmt(g, 1)) Mbit/s expected goodput\(p.capped ? " (capacity is a lower bound)" : "") after \(how); \(fmt(s.msgBytes / 1048576, 0)) MiB takes \(fmt(tS, 1)) s"
    return Eval(score: 0, raw: u, pOk: 1, quality: 1, mbps: g, latencyMs: tS * 1000, recovery: rec, reason: reason)
}

// MARK: measured -> model

/// The legacy single-load figures plus the optional matched-load extension.
public struct Measured: Sendable {
    public var reliable = false
    public var mbps: Double?
    public var loss: Double?
    public var rttP50: Double?
    public var rttP99: Double?
    public var jitter: Double?
    public var stallMs: Double?
    public var rttSamples = 0
    public var secs = 0.0
    public var paceCapMbps: Double?
    public var ext: Ext?
    public init() {}

    public init(json j: [String: Any]) {
        reliable = j.bool("reliable") ?? false
        mbps = j.num("mbps"); loss = j.num("loss"); rttP50 = j.num("rtt_p50"); rttP99 = j.num("rtt_p99")
        jitter = j.num("jitter"); stallMs = j.num("stall_ms"); rttSamples = Int(j.num("rtt_samples") ?? 0)
        secs = j.num("secs") ?? 0; paceCapMbps = j.num("pace_cap_mbps")
        ext = j.obj("ext").map(Ext.init(json:))
    }
}

public struct SweepFit: Sendable {
    public var kneeMbps = 0.0
    public var censored = false
    public var senderCapped = false
    public var residualLoss = 0.0
    public var burst = 1.0
    public var reorderDepth = 0
    public var bloatMs = 0.0
    public var gapMs = 0.0
    public var n = 0.0
    init(json j: [String: Any]) {
        kneeMbps = j.num("knee_mbps") ?? 0; censored = j.bool("censored") ?? false; senderCapped = j.bool("sender_capped") ?? false
        residualLoss = j.num("residual_loss") ?? 0; burst = j.num("burst") ?? 1; reorderDepth = Int(j.num("reorder_depth") ?? 0)
        bloatMs = j.num("bloat_ms") ?? 0; gapMs = j.num("gap_ms") ?? 0; n = j.num("n") ?? 0
    }
}

public struct Ext: Sendable {
    public var idle: Rtt?
    public var audio: Rtt?
    public var video: Rtt?
    public var sat: Rtt?
    public var fit: SweepFit?
    public var goodputMbps: Double?
    public var capped = false
    public var setupMs: Double?
    public var warmupMs: Double?
    public var rounds = 0
    public var instability = 0.0
    public var probeS = 0.0
    init(json j: [String: Any]) {
        idle = j.obj("idle").map(Rtt.init(json:)); audio = j.obj("audio").map(Rtt.init(json:))
        video = j.obj("video").map(Rtt.init(json:)); sat = j.obj("sat").map(Rtt.init(json:))
        fit = j.obj("fit").map(SweepFit.init(json:)); goodputMbps = j.num("goodput_mbps"); capped = j.bool("capped") ?? false
        setupMs = j.num("setup_ms"); warmupMs = j.num("warmup_ms"); rounds = Int(j.num("rounds") ?? 0)
        instability = j.num("instability") ?? 0; probeS = j.num("probe_s") ?? 0
    }
}

func saturate(_ x: Double, _ scale: Double) -> Double { 1 - exp(-x / scale) }

public func pathModel(from m: Measured) -> PathModel {
    let legacy = Rtt(n: m.rttSamples, p50: m.rttP50 ?? 10, p90: 0, p99: m.rttP99 ?? (m.rttP50 ?? 10) * 3, jitter: m.jitter ?? 0)
    let ext = m.ext
    let idle = ext?.idle ?? legacy
    let mbps = Swift.max(m.mbps ?? 0, 0)
    let loss = Swift.min(Swift.max(m.loss ?? 0, 0), 1)
    var p = PathModel(reliable: m.reliable, capMbps: mbps, rtt: idle)
    p.windowS = m.secs > 0 ? m.secs : 5
    p.gapMs = m.stallMs ?? 0
    p.gapWeight = 0.5
    var structural = 1.0
    if m.reliable {
        p.capped = m.paceCapMbps.map { mbps >= 0.8 * $0 } ?? false
    } else {
        let sentRate = loss < 0.999 ? mbps / (1 - loss) : mbps
        p.capped = m.paceCapMbps.map { sentRate >= 0.85 * $0 } ?? false
        p.capMbps = mbps * (p.capped ? 1.0 : 0.85)
        p.loss = Swift.min(0.005 + 0.25 * loss, 0.3)
        structural = 1 - 0.6 * saturate(loss, 0.03)
    }
    var inst = 0.0
    var matchedBonus = 1.0
    if let e = ext {
        p.audio = e.audio?.filled(); p.video = e.video?.filled(); p.sat = e.sat?.filled()
        p.matched = e.idle != nil && (e.audio != nil || e.video != nil || e.sat != nil)
        if m.reliable, let g = e.goodputMbps { p.capMbps = g }
        if m.reliable { p.capped = e.capped }
        if let f = e.fit, !m.reliable {
            p.capMbps = f.kneeMbps
            p.capped = f.senderCapped || (f.censored && e.capped)
            p.loss = f.residualLoss
            p.burst = Swift.max(f.burst, 1)
            p.reorder = Double(f.reorderDepth)
            p.gapMs = f.gapMs
            p.gapWeight = 1
            structural = Swift.max(saturate(f.n, 800), 0.4)
        }
        p.setupMs = e.setupMs ?? 0
        p.warmupMs = e.warmupMs ?? 0
        inst = e.instability
        if e.rounds >= 3 { matchedBonus = 1.05 }
        if p.matched && m.reliable { p.gapWeight = 0.8 }
    }
    p.loss = Swift.min(p.loss, 0.95)
    let n = Double(Swift.max(idle.n, 1))
    let cN = saturate(n, 80)
    var ciW = 1.0
    if let ci = idle.ci99 { ciW = 1 / (1 + Swift.max((ci.1 - ci.0) / Swift.max(idle.p99, 1), 0)) }
    let cDur = saturate(Swift.max(m.secs, ext?.probeS ?? 0), 2)
    let cMatch = p.matched ? 1.0 : 0.9
    let cCap = p.capped ? 0.85 : 1.0
    let conf = 0.15 + 0.85 * (cN * cDur).squareRoot() * structural * cMatch * cCap * ciW.squareRoot() / (1 + 2 * inst) * matchedBonus
    p.conf = Swift.min(Swift.max(conf, 0.05), 0.98)
    return p
}

// MARK: plan

public struct PathCandidate: Sendable {
    public var key: String
    public var model: PathModel
    public var bulkModel: PathModel?
    public var group = "radio"
    public init(key: String, model: PathModel, bulkModel: PathModel? = nil, group: String = "radio") {
        self.key = key; self.model = model; self.bulkModel = bulkModel; self.group = group
    }
    func modelFor(_ c: TrafficClass) -> PathModel {
        switch c {
        case .message, .bulk: return bulkModel ?? model
        default: return model
        }
    }
}

public struct Alt: Sendable, Equatable {
    public var key: String
    public var score: Double
}

public struct Pick: Sendable {
    public var cls: TrafficClass
    public var spec: StreamSpec
    public var primary: String
    public var score: Double
    public var raw: Double
    public var pOk: Double
    public var mbps: Double
    public var latencyMs: Double
    public var confidence: Double
    public var recovery: Recovery
    public var reason: String
    public var alternates: [Alt]
}

public struct Stripe: Sendable, Equatable {
    public var key: String
    public var weight: Double
    public var mbps: Double
}

public struct Multipath: Sendable {
    public var paths: [Stripe]
    public var expectedMbps: Double
    public var gain: Double
    public var repairOn: String
}

public struct LinkPlan: Sendable {
    public var version = 1
    public var picks: [Pick]
    public var multipath: Multipath?
    public var budgetS: Double

    public func pick(_ c: TrafficClass) -> Pick? { picks.first { $0.cls == c } }

    /// Reads the plan the PC stored in a profile (`pcLink.plan`, the Rust `LinkPlan` as JSON).
    public init?(json j: [String: Any]) {
        guard let ps = j.arr("picks") else { return nil }
        version = Int(j.num("version") ?? 1)
        budgetS = j.num("budget_s") ?? 0
        picks = ps.compactMap { any in
            guard let p = any as? [String: Any], let cls = p.str("class").flatMap(TrafficClass.init(rawValue:)), let prim = p.str("primary") else { return nil }
            var spec = StreamSpec.defaultFor(cls)
            if let s = p.obj("spec") {
                spec.bitrateMbps = s.num("bitrate_mbps") ?? spec.bitrateMbps; spec.deadlineMs = s.num("deadline_ms") ?? spec.deadlineMs
                spec.rateHz = s.num("rate_hz") ?? spec.rateHz; spec.msgBytes = s.num("msg_bytes") ?? spec.msgBytes
                spec.coexistBulk = s.num("coexist_bulk") ?? spec.coexistBulk
            }
            let alts = (p.arr("alternates") ?? []).compactMap { a -> Alt? in
                guard let a = a as? [String: Any], let k = a.str("key") else { return nil }
                return Alt(key: k, score: a.num("score") ?? 0)
            }
            return Pick(cls: cls, spec: spec, primary: prim, score: p.num("score") ?? 0, raw: p.num("raw") ?? 0, pOk: p.num("p_ok") ?? 1,
                        mbps: p.num("mbps") ?? 0, latencyMs: p.num("latency_ms") ?? 0, confidence: p.num("confidence") ?? 0,
                        recovery: Recovery(json: p.obj("recovery") ?? [:]), reason: p.str("reason") ?? "", alternates: alts)
        }
        if let m = j.obj("multipath") {
            let st = (m.arr("paths") ?? []).compactMap { a -> Stripe? in
                guard let a = a as? [String: Any], let k = a.str("key") else { return nil }
                return Stripe(key: k, weight: a.num("weight") ?? 0, mbps: a.num("mbps") ?? 0)
            }
            multipath = Multipath(paths: st, expectedMbps: m.num("expected_mbps") ?? 0, gain: m.num("gain") ?? 0, repairOn: m.str("repair_on") ?? "")
        }
    }

    init(picks: [Pick], multipath: Multipath?, budgetS: Double) {
        self.picks = picks; self.multipath = multipath; self.budgetS = budgetS
    }

    public static func parse(_ data: Data) -> LinkPlan? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return LinkPlan(json: o)
    }
}

public func switchMargin(_ a: Double, _ b: Double) -> Double { 0.03 + 0.12 * (1 - Swift.min(a, b)) }

public func defaultSpecs() -> [StreamSpec] { TrafficClass.allCases.map(StreamSpec.defaultFor) }

/// Builds the plan. `incumbent` keeps a class pick unless a challenger wins by the switch margin.
public func buildPlan(_ cands: [PathCandidate], specs: [StreamSpec], incumbent: LinkPlan? = nil, budgetS: Double = 0) -> LinkPlan {
    var picks: [Pick] = []
    for spec in specs {
        var ev = cands.map { ($0, evaluate($0.modelFor(spec.cls), spec)) }
        ev.sort { a, b in a.1.score != b.1.score ? a.1.score > b.1.score : a.0.key < b.0.key }
        guard !ev.isEmpty else { continue }
        var win = 0
        if let prev = incumbent?.pick(spec.cls), let i = ev.firstIndex(where: { $0.0.key == prev.primary }) {
            if i != 0 && ev[0].1.score - ev[i].1.score < switchMargin(ev[0].0.modelFor(spec.cls).conf, ev[i].0.modelFor(spec.cls).conf) { win = i }
        }
        let (c, e) = (ev[win].0, ev[win].1)
        var reason = e.reason
        if let (rc, re) = ev.enumerated().first(where: { $0.offset != win }).map({ $0.element }) {
            reason += "; next \(rc.key) \(fmt(re.score, 2))"
        }
        picks.append(Pick(cls: spec.cls, spec: spec, primary: c.key, score: e.score, raw: e.raw, pOk: e.pOk, mbps: e.mbps, latencyMs: e.latencyMs,
                          confidence: c.modelFor(spec.cls).conf, recovery: e.recovery, reason: reason,
                          alternates: ev.enumerated().filter { $0.offset != win }.prefix(3).map { Alt(key: $0.element.0.key, score: $0.element.1.score) }))
    }
    return LinkPlan(picks: picks, multipath: bulkMultipath(cands, specs.first { $0.cls == .bulk }), budgetS: budgetS)
}

public func bulkMultipath(_ cands: [PathCandidate], _ spec: StreamSpec?) -> Multipath? {
    guard let spec = spec else { return nil }
    let ev = cands.map { ($0, evaluate($0.modelFor(.bulk), spec).mbps) }.sorted { $0.1 > $1.1 }
    guard let (a, ga) = ev.first, let (b, gb) = ev.dropFirst().first(where: { $0.0.key != a.key }) else { return nil }
    let rho = a.group == b.group ? 0.85 : 0.1
    let rttPen = exp(-abs(b.modelFor(.bulk).idle.p50 - a.modelFor(.bulk).idle.p50) / 80)
    let agg = (ga + (1 - rho) * gb * rttPen) * 0.92
    if agg <= ga * 1.08 { return nil }
    let wa = ga, wb = (1 - rho) * gb * rttPen
    return Multipath(paths: [Stripe(key: a.key, weight: wa / (wa + wb), mbps: ga), Stripe(key: b.key, weight: wb / (wa + wb), mbps: wb)],
                     expectedMbps: agg, gain: agg / ga - 1, repairOn: a.key)
}

/// Text for logs and the developer screen.
public func renderPlan(_ plan: LinkPlan) -> String {
    var s = ""
    for p in plan.picks {
        let r = p.recovery
        s += "\(p.cls.title): \(p.primary) score \(fmt(p.score, 2)), \(fmt(p.mbps, 1)) Mbit/s, \(r.mode), fec \(fmt(r.fecRatio * 100, 0))%, copies \(r.copies), nack \(r.nack ? "on" : "off")\n  \(p.reason)\n"
    }
    if let m = plan.multipath {
        s += "Multipath bulk: \(m.paths.map { "\($0.key) \(fmt($0.weight * 100, 0))%" }.joined(separator: " + ")), expected \(fmt(m.expectedMbps, 1)) Mbit/s\n"
    }
    return s
}
