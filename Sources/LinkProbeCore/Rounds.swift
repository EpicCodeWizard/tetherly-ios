import Foundation

// Measurement v2 on the phone: what the receiver of a sweep step reports, the sender's rate planner
// and the round data the PC reads (the Rust `RoundData`). Twin of tetherly's src-tauri/crates/linkxfer/src/sweep.rs
// (next_rate) and tetherly's src-tauri/crates/linkprobe/src/{engine,measure}.rs.
//
// One round, in this order, the same for every method (TCP included): idle echoes (sparse small
// messages), audio-rate frames with echoes, saturation (a datagram path climbs the rate sweep, a
// reliable path sends as fast as it can), and for a reliable path the video bitrate with echoes.

public struct SweepStats: Equatable, Sendable {
    public var expected = 0, received = 0
    public var owdP50 = 0.0, owdP90 = 0.0, gapMs = 0.0
    public var reorder = 0, runs = 0
    public var spanMs = 0.0
    public var bytes = 0
    public init(expected: Int = 0, received: Int = 0, owdP50: Double = 0, owdP90: Double = 0, gapMs: Double = 0,
                reorder: Int = 0, runs: Int = 0, spanMs: Double = 0, bytes: Int = 0) {
        self.expected = expected; self.received = received; self.owdP50 = owdP50; self.owdP90 = owdP90; self.gapMs = gapMs
        self.reorder = reorder; self.runs = runs; self.spanMs = spanMs; self.bytes = bytes
    }
}

/// Receiver side of the rate sweep: per step, what arrived. One-way delays are receive time minus the
/// sender's stamp, so they carry the clock offset; only differences between steps mean anything.
public struct SweepRx {
    struct StepDef { var seq0: Int, count: Int }
    private var steps: [Int: StepDef] = [:]
    private var arr: [(seq: Int, owd: Double, at: Double, bytes: Int)] = []
    public init() {}

    public var active: Bool { !steps.isEmpty }

    public mutating func start(step: Int, seq0: Int, count: Int) { steps[step] = StepDef(seq0: seq0, count: count) }

    public mutating func add(seq: Int, sendMs: Double, atMs: Double, bytes: Int) {
        if !steps.isEmpty { arr.append((seq, atMs - sendMs, atMs, bytes)) }
    }

    public func stats(step: Int) -> SweepStats {
        guard let def = steps[step] else { return SweepStats() }
        let open = def.count >= 1 << 40
        let end = def.seq0 + Swift.min(def.count, 1 << 50)
        var a = arr.filter { $0.seq >= def.seq0 && $0.seq < end }
        var g = SweepStats()
        if a.isEmpty { g.expected = open ? 0 : def.count; return g }
        var seen = Set<Int>()
        var hi: Int?
        var depth = 0
        for x in a {
            if let h = hi, x.seq < h { depth = Swift.max(depth, h - x.seq) }
            hi = Swift.max(hi ?? x.seq, x.seq)
            seen.insert(x.seq)
        }
        g.expected = open ? (hi ?? def.seq0) - def.seq0 + 1 : def.count
        g.received = seen.count
        var next = def.seq0, runs = 0
        for s in seen.sorted() {
            if s > next { runs += 1 }
            next = s + 1
        }
        if !open && next < end { runs += 1 }
        g.runs = runs
        g.reorder = depth
        let owd = a.map { $0.owd }
        g.owdP50 = percentile(owd, 50) ?? 0
        g.owdP90 = percentile(owd, 90) ?? 0
        a.sort { $0.at < $1.at }
        for i in 1..<Swift.max(a.count, 1) where a.count > 1 { g.gapMs = Swift.max(g.gapMs, a[i].at - a[i - 1].at) }
        g.spanMs = (a.last?.at ?? 0) - (a.first?.at ?? 0)
        g.bytes = a.reduce(0) { $0 + $1.bytes }
        return g
    }
}

/// One step as the sender saw it joined with the receiver's report.
public struct SweepStepRecord: Equatable, Sendable {
    public var rateMbps: Double
    public var sent: Int
    public var received: Int
    public var owdP50: Double, owdP90: Double, gapMs: Double
    public var reorderDepth: Int, lossRuns: Int
    public var senderOK: Bool

    public init(rateMbps: Double, sent: Int, received: Int, owdP50: Double, owdP90: Double, gapMs: Double, reorderDepth: Int, lossRuns: Int, senderOK: Bool) {
        self.rateMbps = rateMbps; self.sent = sent; self.received = received; self.owdP50 = owdP50; self.owdP90 = owdP90
        self.gapMs = gapMs; self.reorderDepth = reorderDepth; self.lossRuns = lossRuns; self.senderOK = senderOK
    }

    public var loss: Double { sent == 0 ? 0 : Swift.min(Swift.max(1 - Double(received) / Double(sent), 0), 1) }

    var json: JSONValue {
        func n(_ v: Double) -> JSONValue { .number((v * 1000).rounded() / 1000) }
        return .object(["rate_mbps": n(rateMbps), "sent": .number(Double(sent)), "received": .number(Double(received)), "owd_p50": n(owdP50),
                        "owd_p90": n(owdP90), "gap_ms": n(gapMs), "reorder_depth": .number(Double(reorderDepth)),
                        "loss_runs": .number(Double(lossRuns)), "sender_ok": .bool(senderOK)])
    }
}

public enum SweepPlanner {
    public static let rates: [Double] = [2, 5, 10, 20, 40, 80, 160]

    static func climbing(_ s: SweepStepRecord, _ first: SweepStepRecord) -> Bool { s.loss > 0.04 || s.owdP50 - first.owdP50 > 15 }

    /// The next offered rate, nil when the sweep is done: one overloaded step ends the climb, after one
    /// refinement between the last good and the bad rate. `maxRate` is what the sender can reach.
    public static func nextRate(done: [SweepStepRecord], maxRate: Double) -> Double? {
        guard let first = done.first else { return rates[0] }
        if let i = done.firstIndex(where: { climbing($0, first) }) {
            if i > 0 && done.count == i + 1 {
                let (g, b) = (done[i - 1].rateMbps, done[i].rateMbps)
                if b / g > 1.6 { return (g * b).squareRoot() }
            }
            return nil
        }
        guard let l = done.last, l.senderOK else { return nil }
        guard let next = rates.first(where: { $0 > l.rateMbps * 1.01 }) else { return nil }
        return next <= maxRate * 1.001 ? next : nil
    }
}

/// Collects one round and renders the JSON the PC reads (`RoundData`).
public struct RoundBuilder {
    public var idle: [Double] = [], audio: [Double] = [], video: [Double] = [], sat: [Double] = []
    public var goodputMbps: Double?
    public var gapMs: Double?
    public var steps: [SweepStepRecord] = []
    public var firstEchoMs: Double?
    public var secs = 0.0
    public var capped = false
    public init() {}

    public var json: JSONValue {
        func arr(_ v: [Double]) -> JSONValue { .array(v.map { .number(($0 * 1000).rounded() / 1000) }) }
        var o: [String: JSONValue] = ["idle": arr(idle), "audio": arr(audio), "video": arr(video), "sat": arr(sat),
                                      "steps": .array(steps.map(\.json)), "secs": .number((secs * 1000).rounded() / 1000), "capped": .bool(capped)]
        if let g = goodputMbps { o["goodput_mbps"] = .number((g * 1000).rounded() / 1000) }
        if let g = gapMs { o["gap_ms"] = .number((g * 1000).rounded() / 1000) }
        if let f = firstEchoMs { o["first_echo_ms"] = .number((f * 1000).rounded() / 1000) }
        return .object(o)
    }
}
