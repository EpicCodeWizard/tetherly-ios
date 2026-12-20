// Live media over a datagram path: deadline-aware delivery. Twin of tetherly's src-tauri/crates/linkxfer/src/live.rs.
// One frame is one FEC block; NACK only when a repair can still make the deadline; stale frames
// are dropped; unrecoverable loss raises a keyframe request; the receiver recommends a bitrate and
// a repair ratio that the sender hands to the encoder.

import Foundation

public struct LiveConfig: Sendable {
    public var stream: UInt32 = 1
    public var deadlineMs: UInt16 = 60
    public var symLen = 1100
    public var fecRatio = 0.1
    public var nack = true
    public var paceSpan = 0.006
    public var startBps = 20e6
    public var minBps = 0.5e6
    public var maxBps = 100e6
    public var adaptFec = true
    public init() {}
}

final class SentFrame {
    let key: Bool, tsMs: UInt32, t: Double, syms: [[UInt8]], frameLen: UInt32
    var nextRep: UInt8
    init(key: Bool, tsMs: UInt32, t: Double, syms: [[UInt8]], frameLen: UInt32, nextRep: UInt8) {
        self.key = key; self.tsMs = tsMs; self.t = t; self.syms = syms; self.frameLen = frameLen; self.nextRep = nextRep
    }
}

public final class LiveSender: Endpoint {
    let cfg: LiveConfig
    var nextFrame: UInt32 = 0
    var nextPn: UInt32 = 0
    var queue: [(Double, [UInt8])] = []
    var recent: [UInt32: SentFrame] = [:]
    var fec: Double
    var bitrate: Double
    var keyframeWanted = false
    public var nackRepairs = 0
    public var frames = 0

    public init(_ cfg: LiveConfig) { self.cfg = cfg; fec = cfg.fecRatio; bitrate = cfg.startBps }

    public var recommendedBitrate: Double { bitrate }
    public var fecRatio: Double { fec }
    public func takeKeyframeRequest() -> Bool { defer { keyframeWanted = false }; return keyframeWanted }

    func symPacket(_ frame: UInt32, _ k: Int, _ idx: UInt8, _ key: Bool, _ ts: UInt32, _ len: UInt32, _ payload: [UInt8]) -> [UInt8] {
        let pn = nextPn
        nextPn += 1
        return encodePacket(.sym(Sym(flags: key ? LXF.fKey : 0, xfer: cfg.stream, pn: pn, block: frame, k: UInt8(k), idx: idx,
                                     live: LiveHdr(frameLen: len, tsMs: ts, deadlineMs: cfg.deadlineMs), payload: payload)))
    }

    @discardableResult
    public func sendFrame(now: Double, data: [UInt8], key: Bool) -> UInt32 {
        let t = cfg.symLen
        let k = Swift.min(Swift.max((data.count + t - 1) / t, 1), 128)
        let syms: [[UInt8]] = (0..<k).map { i in
            var s = Array(data[Swift.min(i * t, data.count)..<Swift.min((i + 1) * t, data.count)])
            s += [UInt8](repeating: 0, count: t - s.count)
            return s
        }
        let frame = nextFrame
        nextFrame += 1
        frames += 1
        let ts = UInt32(truncatingIfNeeded: UInt64(now * 1000))
        let r = Swift.min(Int((Double(k) * fec).rounded(.up)), 127)
        var order: [(UInt8, [UInt8])] = syms.enumerated().map { (UInt8($0.offset), $0.element) }
        for j in 0..<r { order.append((GF.repairBase + UInt8(j), GF.encodeRepair(syms, UInt8(j)))) }
        let n = Double(k + r)
        for (i, (idx, p)) in order.enumerated() {
            queue.append((now + cfg.paceSpan * Double(i) / n, symPacket(frame, k, idx, key, ts, UInt32(data.count), p)))
        }
        recent[frame] = SentFrame(key: key, tsMs: ts, t: now, syms: syms, frameLen: UInt32(data.count), nextRep: UInt8(r))
        let horizon = 3.0 * Double(cfg.deadlineMs) / 1000 + 0.1
        recent = recent.filter { now - $0.value.t < horizon }
        return frame
    }

    public func pollTransmit(_ now: Double) -> [UInt8]? {
        guard let i = queue.firstIndex(where: { $0.0 <= now }) else { return nil }
        return queue.remove(at: i).1
    }

    public func onDatagram(_ now: Double, _ d: [UInt8]) {
        guard case .ctrl(let c)? = decodePacket(d) else { return }
        switch c {
        case .nack(_, let frame, let need):
            guard let f = recent[frame], now - f.t <= Double(cfg.deadlineMs) / 1000 else { return }
            var j = f.nextRep
            var pkts: [(UInt8, [UInt8])] = []
            for _ in 0..<Swift.min(Int(need), 64) {
                pkts.append((GF.repairBase + (j % 128), GF.encodeRepair(f.syms, j % 128)))
                j = j &+ 1
            }
            f.nextRep = j
            for (idx, p) in pkts {
                queue.insert((now, symPacket(frame, f.syms.count, idx, f.key, f.tsMs, f.frameLen, p)), at: 0)
                nackRepairs += 1
            }
        case .keyReq: keyframeWanted = true
        case .rate(_, let kbps, let fp, _):
            bitrate = Swift.min(Swift.max(Double(kbps) * 1000, cfg.minBps), cfg.maxBps)
            if cfg.adaptFec { fec = Swift.min(Swift.max(Double(fp) / 1000, 0), 1) }
        case .ping(let stream, let ts):
            queue.insert((now, encodePacket(.ctrl(.pong(stream: stream, ts: ts, peerMs: UInt32(truncatingIfNeeded: UInt64(now * 1000)))))), at: 0)
        case .pong: break
        }
    }

    public func nextWakeup(_ now: Double) -> Double? { queue.map { $0.0 }.min() }
    public func onTimeout(_ now: Double) {}
}

public enum LiveEvent: Equatable, Sendable {
    case frame(frame: UInt32, data: [UInt8], key: Bool, latencyMs: Double)
    case dropped(frame: UInt32, late: Bool)
}

struct RxFrame {
    var k: Int, key = false, len = 0, first: Double, deadlineAt: Double
    var syms: [(UInt8, [UInt8])] = []
    var nacks = 0
    var nextNack: Double
    var phantom = false
}

public struct LiveStats: Sendable {
    public var delivered = 0, droppedLate = 0, droppedLost = 0, nacksSent = 0, keyreqs = 0, symbols = 0, repairsUsed = 0
}

public final class LiveReceiver: Endpoint {
    let cfg: LiveConfig
    var frames: [UInt32: RxFrame] = [:]
    var resolved: Set<UInt32> = []
    var highest: UInt32?
    var events: [LiveEvent] = []
    var out: [[UInt8]] = []
    var rtt = RttEst()
    var refRx: Double?
    var refPeer: UInt32 = 0
    var bestRtt = Double.infinity
    var nextPing = 0.0
    var nextRate = 0.1
    var lastKeyreq = -10.0
    var media: MediaRate
    var loss = LossEst()
    var hiPn: UInt32?
    var seenPn = 0, expectedPn = 0
    var avgK = 16.0
    var jitter = 0.0
    var lastArr: Double?
    var prevTotal = 0, prevBad = 0
    var spread = 0.0
    public var stats = LiveStats()

    public init(_ cfg: LiveConfig) {
        self.cfg = cfg
        media = MediaRate(start: cfg.startBps * (1 + cfg.fecRatio), min: cfg.minBps, max: cfg.maxBps * 1.5)
    }

    public func popEvents() -> [LiveEvent] { defer { events = [] }; return events }
    public var recommendedBitrate: Double { media.targetBps }

    func sendTime(_ ts: UInt32) -> Double? { refRx.map { $0 + Double(Int32(bitPattern: ts &- refPeer)) / 1000 } }

    func resolve(_ f: UInt32) {
        resolved.insert(f)
        if resolved.count > 512, let m = resolved.min() { resolved.remove(m) }
    }

    func keyreq(_ now: Double, _ frame: UInt32) {
        if now - lastKeyreq >= 0.5 {
            lastKeyreq = now
            stats.keyreqs += 1
            out.append(encodePacket(.ctrl(.keyReq(stream: cfg.stream, frame: frame))))
        }
    }

    func dropFrame(_ now: Double, _ frame: UInt32, late: Bool) {
        frames[frame] = nil
        resolve(frame)
        if late { stats.droppedLate += 1 } else { stats.droppedLost += 1 }
        events.append(.dropped(frame: frame, late: late))
        keyreq(now, frame)
    }

    public func pollTransmit(_ now: Double) -> [UInt8]? {
        if now >= nextPing {
            nextPing = now + (refRx == nil ? 0.05 : 0.25)
            out.append(encodePacket(.ctrl(.ping(stream: cfg.stream, ts: UInt32(truncatingIfNeeded: UInt64(now * 1000))))))
        }
        if now >= nextRate && expectedPn > 20 {
            nextRate = now + 0.1
            let p = Swift.min(Swift.max(1 - Double(seenPn) / Double(expectedPn), 0), 1)
            let k = Swift.max(Int(avgK.rounded()), 1)
            let fec = Swift.max(fecRatioFor(k: k, p: Swift.max(p, loss.p), burst: loss.burstLen, target: 0.01), 0.02)
            let total = stats.delivered + stats.droppedLate + stats.droppedLost
            let bad = stats.droppedLate + stats.droppedLost
            let (dt, db) = (total - prevTotal, bad - prevBad)
            prevTotal = total
            prevBad = bad
            media.onLoss(now: now, lossAfterFec: dt > 0 ? Double(db) / Double(dt) : 0)
            out.append(encodePacket(.ctrl(.rate(stream: cfg.stream, kbps: UInt32(media.targetBps / (1 + fec) / 1000), fecPermille: UInt16(Swift.min(fec * 1000, 1000)), lossPpm: UInt32(p * 1e6)))))
            seenPn = 0
            expectedPn = 0
        }
        return out.isEmpty ? nil : out.removeFirst()
    }

    public func onDatagram(_ now: Double, _ d: [UInt8]) {
        switch decodePacket(d) {
        case .ctrl(.pong(_, let ts, let peerMs))?:
            let t1 = Double(ts) / 1000
            let r = Swift.max(now - t1, 1e-4)
            rtt.onSample(r)
            if r <= bestRtt * 1.2 || refRx == nil {
                bestRtt = Swift.min(bestRtt, r)
                refRx = t1 + r / 2
                refPeer = peerMs
            }
        case .sym(let s)?:
            guard let l = s.live, s.xfer == cfg.stream else { return }
            stats.symbols += 1
            media.onArrival(now: now, bytes: d.count + 28)
            if let h = hiPn {
                if s.pn > h {
                    if s.pn > h + 1 { for _ in (h + 1)..<s.pn { loss.onOutcome(lost: true) } }
                    loss.onOutcome(lost: false)
                    expectedPn += Int(s.pn - h)
                    hiPn = s.pn
                }
            } else {
                hiPn = s.pn
                expectedPn += 1
            }
            seenPn += 1
            if let la = lastArr { jitter += (abs(now - la) - jitter) / 16 }
            lastArr = now
            let f = s.block
            if resolved.contains(f) { return }
            if let h = highest, f > h + 1, f - h < 64 {
                for m in (h + 1)..<f where frames[m] == nil {
                    frames[m] = RxFrame(k: 0, first: now, deadlineAt: now + 0.3 * Double(l.deadlineMs) / 1000, nextNack: .infinity, phantom: true)
                }
            }
            if highest == nil || f > highest! { highest = f }
            let k = Int(s.k)
            let deadlineAt = sendTime(l.tsMs).map { $0 + Double(l.deadlineMs) / 1000 } ?? (now + Double(l.deadlineMs) / 1000 - 0.003)
            let wait = Swift.max(spread, cfg.paceSpan) * 1.25 + Swift.max(2 * jitter, 0.002)
            var e = frames[f] ?? RxFrame(k: k, first: now, deadlineAt: deadlineAt, nextNack: now + wait)
            if e.phantom { e = RxFrame(k: k, first: now, deadlineAt: deadlineAt, nextNack: now + wait) }
            e.k = k
            e.key = s.flags & LXF.fKey != 0
            e.len = Int(l.frameLen)
            if !e.syms.contains(where: { $0.0 == s.idx }) { e.syms.append((s.idx, s.payload)) }
            frames[f] = e
            if e.syms.count >= k, let src = GF.decode(k: k, e.syms.map { (idx: $0.0, sym: $0.1) }) {
                var data = Array(src.joined())
                data = Array(data.prefix(e.len))
                let usedRep = e.syms.filter { $0.0 >= GF.repairBase }.count
                avgK = 0.9 * avgK + 0.1 * Double(k)
                spread = 0.8 * spread + 0.2 * Swift.max(now - e.first, 0)
                frames[f] = nil
                resolve(f)
                if now <= e.deadlineAt {
                    stats.delivered += 1
                    stats.repairsUsed += usedRep
                    let sentAt = sendTime(l.tsMs) ?? e.first
                    media.onFrame(send: Double(l.tsMs) / 1000, arrive: now, bytes: data.count + 28 * k)
                    events.append(.frame(frame: f, data: data, key: e.key, latencyMs: (now - sentAt) * 1000))
                } else {
                    stats.droppedLate += 1
                    events.append(.dropped(frame: f, late: true))
                    keyreq(now, f)
                }
            }
        default: break
        }
    }

    public func nextWakeup(_ now: Double) -> Double? {
        var t: Double? = Swift.max(nextPing, now)
        func upd(_ x: Double) { t = t.map { Swift.min($0, x) } ?? x }
        if expectedPn > 20 { upd(nextRate) }
        for f in frames.values {
            upd(f.deadlineAt)
            if f.nextNack.isFinite { upd(f.nextNack) }
        }
        return t
    }

    public func onTimeout(_ now: Double) {
        for n in frames.keys.sorted() {
            guard let f = frames[n] else { continue }
            if now >= f.deadlineAt { dropFrame(now, n, late: false); continue }
            if f.phantom || !cfg.nack || now < f.nextNack || f.nacks >= 3 { continue }
            let needBack = Swift.max(rtt.srtt, Swift.min(bestRtt, 1)) + 2 * jitter + rtt.rttvar + 0.001
            if rtt.hasSample && now + needBack <= f.deadlineAt {
                let need = f.k - Swift.min(f.syms.count, f.k)
                if need > 0 {
                    let n8 = UInt8(Swift.min(need, 255))
                    out.append(encodePacket(.ctrl(.nack(stream: cfg.stream, frame: n, need: f.nacks > 0 ? (n8 == 255 ? 255 : n8 + 1) : n8))))
                    stats.nacksSent += 1
                }
                frames[n]!.nacks += 1
                frames[n]!.nextNack = now + needBack
            } else {
                frames[n]!.nextNack = .infinity
            }
        }
    }
}
