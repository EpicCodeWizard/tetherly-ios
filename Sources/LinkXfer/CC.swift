// RTT estimator (RFC 6298), BBR-style rate control with a queueing-delay governor, Gilbert-Elliott
// loss estimator, FEC sizing, GCC-style media rate control. Twin of tetherly's src-tauri/crates/linkxfer/src/cc.rs.
// Time is seconds as Double (sans-IO).

import Foundation

public struct RttEst: Sendable {
    public var srtt = 0.0, rttvar = 0.0, min = Double.infinity, latest = 0.0
    public var samples = 0
    var backoff = 0
    public init() {}
    public var hasSample: Bool { samples > 0 }
    public mutating func onSample(_ rtt: Double) {
        latest = rtt
        min = Swift.min(min, rtt)
        if samples == 0 {
            srtt = rtt
            rttvar = rtt / 2
        } else {
            rttvar = 0.75 * rttvar + 0.25 * abs(srtt - rtt)
            srtt = 0.875 * srtt + 0.125 * rtt
        }
        samples += 1
        backoff = 0
    }
    public var rto: Double {
        let base = samples == 0 ? 0.3 : Swift.max(srtt + Swift.max(4 * rttvar, 0.004), 0.02)
        return Swift.min(base * Double(1 << Swift.min(backoff, 6)), 3)
    }
    public mutating func backOff() { backoff += 1 }
}

public struct Bbr: Sendable {
    enum Phase { case startup, drain, cruise }
    var phase = Phase.startup
    var bw: [(Double, Double)] = []
    public var rtprop = Double.infinity
    var rtpropAt = 0.0
    var fullBw = 0.0
    var fullCnt = 0
    var cycle = 2
    var cycleAt = 0.0
    public var cap: Double
    var queueDelay = 0.0
    static let gains: [Double] = [1.2, 0.85, 1, 1, 1, 1, 1, 1]

    public init(cap: Double) { self.cap = cap }

    public var queueSmall: Bool { queueDelay < Swift.max(0.3 * rtprop, 0.008) }
    public var btlbw: Double { bw.map { $0.1 }.max() ?? 0 }

    public mutating func onSample(now: Double, rate: Double, rtt: Double) {
        if rtt < rtprop || now - rtpropAt > 10 {
            rtprop = rtt
            rtpropAt = now
        }
        queueDelay = Swift.max(rtt - rtprop, 0)
        let win = Swift.max(10 * Swift.min(rtprop, 1), 0.5)
        bw.append((now, rate))
        while let f = bw.first, now - f.0 > win { bw.removeFirst() }
        switch phase {
        case .startup:
            let b = btlbw
            if b >= fullBw * 1.25 {
                fullBw = b
                fullCnt = 0
            } else {
                fullCnt += 1
                if fullCnt >= 8 { phase = .drain }
            }
        case .drain:
            if queueDelay < 0.25 * Swift.min(rtprop, 0.1) + 0.001 {
                phase = .cruise
                cycleAt = now
            }
        case .cruise:
            if now - cycleAt >= Swift.min(rtprop, 0.5) {
                cycle = (cycle + 1) % Bbr.gains.count
                cycleAt = now
            }
        }
    }

    public var pacingRate: Double {
        let b = btlbw
        if b <= 0 { return Swift.min(cap, 1.0e6) }
        let g: Double
        switch phase {
        case .startup: g = 2.0
        case .drain: g = 0.6
        case .cruise: g = Bbr.gains[cycle]
        }
        let thr = Swift.max(0.3 * rtprop, 0.008)
        let gov = Swift.min(Swift.max(1 - Swift.max(queueDelay - thr, 0) / (4 * thr), 0.6), 1)
        return Swift.min(b * g * (g > 1 ? gov : 1) * gov.squareRoot(), cap)
    }

    public var cwnd: Double {
        let bdp = btlbw * Swift.min(rtprop, 2)
        if bdp <= 0 { return 12.0 * 1200.0 }
        return Swift.min(Swift.max(2 * bdp, 8.0 * 1200.0), cap * Swift.min(rtprop, 2) * 2.5 + 8.0 * 1200.0)
    }
}

public struct LossEst: Sendable {
    public var p = 0.0, burst = 0.0
    var run = 0
    var n = 0
    public init() {}
    public mutating func onOutcome(lost: Bool) {
        n += 1
        let a = Swift.max(1.0 / Double(n), 0.01)
        p += a * ((lost ? 1.0 : 0.0) - p)
        if lost {
            run += 1
        } else if run > 0 {
            burst = burst == 0 ? Double(run) : 0.9 * burst + 0.1 * Double(run)
            run = 0
        }
    }
    public var burstLen: Double { Swift.max(burst, 1) }
}

/// Smallest repair ratio for a block of k source symbols so that the chance it needs a repair round
/// is below `target`, losses arriving in runs of `burst`. Capped at 1.
public func fecRatioFor(k: Int, p: Double, burst: Double, target: Double) -> Double {
    if p <= 1e-6 { return 0 }
    let b = Swift.max(burst, 1)
    for r in 0...k {
        let fail = binomTailGt(k + r, p / b, Int((Double(r) / b).rounded(.down)))
        if fail <= target { return Double(r) / Double(k) }
    }
    return 1
}

public struct MediaRate: Sendable {
    enum Hint { case hold, increase, decrease }
    public var targetBps: Double
    public var minBps: Double, maxBps: Double
    var lastSend: Double?, lastArrive: Double?
    var acc = 0.0, smooth = 0.0
    var pts: [(Double, Double)] = []
    var threshold = 12.5
    var hint = Hint.hold
    var lastChange = 0.0
    var incoming: [(Double, Double)] = []
    var loss = 0.0
    var deltas = 0

    public init(start: Double, min: Double, max: Double) { targetBps = start; minBps = min; maxBps = max }

    public mutating func onFrame(send: Double, arrive: Double, bytes: Int) {
        if let ls = lastSend, let la = lastArrive {
            let d = ((arrive - la) - (send - ls)) * 1000
            acc += d
            smooth = 0.9 * smooth + 0.1 * acc
            pts.append((arrive * 1000, smooth))
            if pts.count > 20 { pts.removeFirst() }
            deltas = Swift.min(deltas + 1, 60)
            if pts.count >= 8 {
                let n = Double(pts.count)
                let mx = pts.map { $0.0 }.reduce(0, +) / n, my = pts.map { $0.1 }.reduce(0, +) / n
                var num = 0.0, den = 0.0
                for p in pts { num += (p.0 - mx) * (p.1 - my); den += (p.0 - mx) * (p.0 - mx) }
                let slope = den > 0 ? num / den : 0
                let t = slope * Double(deltas) * 4
                let k = abs(t) < threshold ? 0.00018 : 0.0087
                let dt = Swift.min((arrive - la) * 1000, 100)
                threshold = Swift.min(Swift.max(threshold + k * (abs(t) - threshold) * dt, 6), 600)
                hint = t > threshold ? .decrease : (t < -threshold ? .hold : .increase)
            }
        }
        lastSend = send
        lastArrive = arrive
        update(arrive)
    }

    public mutating func onArrival(now: Double, bytes: Int) {
        incoming.append((now, Double(bytes)))
        while let f = incoming.first, now - f.0 > 0.5 { incoming.removeFirst() }
    }

    public mutating func onLoss(now: Double, lossAfterFec: Double) {
        loss = 0.7 * loss + 0.3 * lossAfterFec
        let inc = incomingBps
        if loss > 0.10 && inc > 0 {
            targetBps = Swift.min(targetBps * (1 - 0.5 * loss * 0.1), 0.9 * inc)
            targetBps = Swift.min(Swift.max(targetBps, minBps), maxBps)
            lastChange = now
        }
    }

    public var incomingBps: Double {
        guard let a = incoming.first, let b = incoming.last, b.0 > a.0 else { return 0 }
        return incoming.map { $0.1 }.reduce(0, +) * 8 / Swift.max(b.0 - a.0, 0.25)
    }

    mutating func update(_ now: Double) {
        let dt = Swift.min(Swift.max(now - lastChange, 0), 1)
        let inc = incomingBps
        var t = targetBps
        switch hint {
        case .decrease:
            if now - lastChange > 0.1 {
                t = Swift.min(0.85 * Swift.max(inc, minBps), t)
                lastChange = now
                hint = .hold
            }
        case .increase:
            t *= 1 + 0.08 * dt
            if inc > 0 { t = Swift.min(t, 1.5 * inc) }
            lastChange = now
        case .hold: break
        }
        if loss > 0.10 {
            t *= 1 - 0.5 * loss * Swift.max(dt, 0.05)
        } else if loss < 0.02 && hint != .decrease {
            t *= 1 + 0.02 * dt
        }
        targetBps = Swift.min(Swift.max(t, minBps), maxBps)
    }
}
