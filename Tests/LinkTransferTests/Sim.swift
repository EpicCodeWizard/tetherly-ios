// A deterministic network simulator for the host tests (twin of tetherly's src-tauri/crates/linkxfer/src/sim.rs):
// capacity, a drop-tail queue, delay and jitter, random and Gilbert-Elliott loss, reordering, loss
// above a knee, blackouts and a lossy ack path.

import Foundation
@testable import LinkTransfer

struct SimCfg {
    var rateMbps = 100.0
    var queueMs = 20.0
    var delayMs = 5.0
    var jitterMs = 0.5
    var loss = 0.0
    var ge: (Double, Double, Double)?
    var reorder = 0.0
    var reorderExtraMs = 3.0
    var kneeMbps: Double?
    var ackLoss = 0.0
    var blackout: (Double, Double)?
    var seed: UInt64 = 1
}

struct Rng {
    var s: UInt64
    mutating func next() -> UInt64 {
        s = s &+ 0x9E37_79B9_7F4A_7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func f() -> Double { Double(next() >> 11) / Double(UInt64(1) << 53) }
}

func randomData(_ n: Int, seed: UInt64) -> [UInt8] {
    var r = Rng(s: seed)
    return (0..<n).map { _ in UInt8(truncatingIfNeeded: r.next()) }
}

enum Dir { case fwd, rev }

final class Sim {
    var cfg: SimCfg
    var now = 0.0
    var rng: Rng
    var ev: [(UInt64, UInt64, Dir, [UInt8])] = []
    var seq: UInt64 = 0
    var busyUntil = 0.0
    var bad = false
    var winStart = 0.0, winBytes = 0.0, winDrop = 0.0
    var fwdPackets = 0, fwdDropped = 0

    init(_ cfg: SimCfg) { self.cfg = cfg; rng = Rng(s: cfg.seed) }

    func lossy() -> Bool {
        if let (gb, bg, lb) = cfg.ge {
            if bad { if rng.f() < bg { bad = false } } else if rng.f() < gb { bad = true }
            return bad && rng.f() < lb
        }
        return rng.f() < cfg.loss
    }

    func send(_ dir: Dir, _ d: [UInt8]) {
        var arrive = now + cfg.delayMs / 1000 + rng.f() * cfg.jitterMs / 1000
        if dir == .fwd {
            fwdPackets += 1
            if let (s, l) = cfg.blackout, now >= s && now < s + l { fwdDropped += 1; return }
            if now - winStart >= 0.05 {
                let rate = winBytes * 8 / 1e6 / Swift.max(now - winStart, 1e-3)
                winDrop = cfg.kneeMbps.map { rate > $0 ? 1 - $0 / rate : 0 } ?? 0
                winStart = now
                winBytes = 0
            }
            winBytes += Double(d.count)
            let cap = cfg.rateMbps * 1e6 / 8
            let backlog = Swift.max(busyUntil - now, 0)
            if backlog * 1000 > cfg.queueMs { fwdDropped += 1; return }
            let start = Swift.max(busyUntil, now)
            busyUntil = start + Double(d.count) / cap
            arrive += busyUntil - now
            if lossy() || rng.f() < winDrop { fwdDropped += 1; return }
            if rng.f() < cfg.reorder { arrive += cfg.reorderExtraMs / 1000 * (0.5 + rng.f()) }
        } else if rng.f() < cfg.ackLoss {
            return
        }
        seq += 1
        let key = UInt64((Swift.max(arrive, 0) * 1e6).rounded())
        let item = (key, seq, dir, d)
        var lo = 0, hi = ev.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if (ev[mid].0, ev[mid].1) < (key, seq) { lo = mid + 1 } else { hi = mid }
        }
        ev.insert(item, at: lo)
    }

    func nextEvent() -> Double? { ev.first.map { Double($0.0) / 1e6 } }

    func popDue() -> (Dir, [UInt8])? {
        guard let f = ev.first, Double(f.0) / 1e6 <= now + 1e-9 else { return nil }
        ev.removeFirst()
        return (f.2, f.3)
    }
}

/// Runs endpoint `a` (forward direction) and `b` until `done` or `limit` seconds of simulated time.
@discardableResult
func runPair(_ sim: Sim, _ a: Endpoint, _ b: Endpoint, limit: Double, done: () -> Bool, hook: (Double) -> Void = { _ in }) -> Double {
    var stuck = 0
    while true {
        let now = sim.now
        var progress = false
        while let (dir, d) = sim.popDue() {
            progress = true
            if dir == .fwd { b.onDatagram(now, d) } else { a.onDatagram(now, d) }
        }
        a.onTimeout(now)
        b.onTimeout(now)
        for _ in 0..<10_000 {
            var any = false
            if let d = a.pollTransmit(now) { sim.send(.fwd, d); any = true }
            if let d = b.pollTransmit(now) { sim.send(.rev, d); any = true }
            if !any { break }
            progress = true
        }
        hook(now)
        if done() || now >= limit { return now }
        var next = sim.nextEvent()
        for w in [a.nextWakeup(now), b.nextWakeup(now)].compactMap({ $0 }) { next = next.map { Swift.min($0, w) } ?? w }
        guard var t = next else { return now }
        if t <= now {
            stuck = progress ? 0 : stuck + 1
            t = now + (stuck > 2 ? 0.001 : 1e-6)
        } else {
            stuck = 0
        }
        sim.now = Swift.min(t, limit + 1e-3)
    }
}
