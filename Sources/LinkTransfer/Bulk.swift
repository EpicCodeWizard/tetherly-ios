// Bulk transfer over a datagram path: selective ARQ with SACK ranges, systematic Cauchy
// Reed-Solomon repair per chunk, BBR-style pacing, BLAKE3 chunk hashes, selective refetch and
// resume. Sans-IO twin of tetherly's src-tauri/crates/linkxfer/src/bulk.rs: the caller moves datagrams and the clock.

import Foundation

public let hashLen = 16
public let defaultSym = 1160
public let defaultK = 64

public protocol Endpoint: AnyObject {
    func pollTransmit(_ now: Double) -> [UInt8]?
    func onDatagram(_ now: Double, _ d: [UInt8])
    func nextWakeup(_ now: Double) -> Double?
    func onTimeout(_ now: Double)
}

public func chunkHash(_ data: ArraySlice<UInt8>) -> [UInt8] { Array(Blake3.hash(Array(data))[0..<hashLen]) }
public func chunkHash(_ data: [UInt8]) -> [UInt8] { chunkHash(data[...]) }

public func rootOf(_ hashes: [[UInt8]]) -> [UInt8] { Blake3.hash(hashes.flatMap { $0 }) }

public func nChunks(_ total: UInt64, _ chunkBytes: UInt64) -> Int { Int((total + Swift.max(chunkBytes, 1) - 1) / Swift.max(chunkBytes, 1)) }

func chunkLen(_ total: UInt64, _ chunkBytes: UInt64, _ c: Int) -> Int {
    let start = UInt64(c) * chunkBytes
    return Int(Swift.min(total - start, chunkBytes))
}

func kOf(_ len: Int, _ sym: Int) -> Int { (len + hashLen + sym - 1) / sym }

public struct BulkParams: Sendable {
    public var symLen = defaultSym
    public var k = defaultK
    public var fecRatio = 0.02
    public var maxRate = Double.infinity
    public var autoFec = true
    public init() {}
    public var chunkBytes: Int { k * symLen - hashLen }
}

public struct BulkStats: Sendable {
    public var packetsSent = 0, repairSent = 0, bytesSent = 0, lost = 0, timeouts = 0, badChunks = 0
    public var srttMs = 0.0, rateMbps = 0.0, loss = 0.0, burst = 0.0, fecRatio = 0.0
}

struct TxChunk {
    var k: UInt8 = 0
    var done = false
    var acked: UInt16 = 0
    var mask: [UInt64] = [0, 0, 0, 0]
    var inflight: UInt16 = 0
    var nextSrc: UInt8 = 0
    var nextRep: UInt8 = 0
    var proactiveLeft: UInt8 = 0
    var started = false
}

struct Sent {
    var chunk: UInt32, idx: UInt8, size: Int, t: Double, delivered: UInt64, deliveredT: Double
}

public final class BulkSender: Endpoint {
    public let xfer: UInt32
    var epoch: UInt8 = 0
    let data: [UInt8]
    let p: BulkParams
    var chunks: [TxChunk] = []
    var hashes: [[UInt8]] = []
    public private(set) var offer: Offer
    var offerAcked = false
    var offerSent: Double?
    var nextPn: UInt32 = 0
    var inflight: [UInt32: Sent] = [:]
    var inflightBytes = 0
    var repairQ: [UInt32] = []
    var cursor = 0
    var doneChunks = 0
    var rtt = RttEst()
    var bbr: Bbr
    var loss = LossEst()
    var delivered: UInt64 = 0
    var deliveredT = 0.0
    var nextSend = 0.0
    var lastProgress = 0.0
    var largestAcked: UInt32?
    public private(set) var isComplete = false
    var fec: Double
    public var stats = BulkStats()

    public init(xfer: UInt32, data: [UInt8], params p: BulkParams = BulkParams()) {
        self.xfer = xfer; self.data = data; self.p = p
        let cb = p.chunkBytes
        let total = UInt64(data.count)
        let n = nChunks(total, UInt64(cb))
        for c in 0..<n {
            let len = chunkLen(total, UInt64(cb), c)
            let s = c * cb
            hashes.append(chunkHash(data[s..<s + len]))
            var ch = TxChunk()
            ch.k = UInt8(kOf(len, p.symLen))
            chunks.append(ch)
        }
        offer = Offer(epoch: 0, xfer: xfer, totalLen: total, chunkBytes: UInt32(cb), symLen: UInt16(p.symLen), root: rootOf(hashes))
        bbr = Bbr(cap: p.maxRate)
        fec = p.fecRatio
    }

    public var progress: (done: Int, total: Int) { (doneChunks, chunks.count) }

    public func doneRanges() -> [(UInt32, UInt32)] { rangesOf(chunks.map { $0.done }) }

    /// The transfer moves to a new path: packets in flight are forgotten without counting as loss,
    /// the rate controller restarts, the epoch changes. Chunk state and the packet number
    /// sequence continue.
    public func pathChanged(now: Double, newCap: Double) {
        for (_, s) in inflight {
            chunks[Int(s.chunk)].inflight = chunks[Int(s.chunk)].inflight &- (chunks[Int(s.chunk)].inflight > 0 ? 1 : 0)
            if !chunks[Int(s.chunk)].done { repairQ.append(s.chunk) }
        }
        inflight = [:]
        inflightBytes = 0
        epoch = epoch &+ 1
        offer.epoch = epoch
        offerAcked = false
        offerSent = nil
        largestAcked = nil
        rtt = RttEst()
        bbr = Bbr(cap: newCap)
        nextSend = now
        lastProgress = now
    }

    public func applyDone(_ ranges: [(UInt32, UInt32)]) {
        for (s, l) in ranges { for c in s..<(s &+ l) where Int(c) < chunks.count { markDone(Int(c)) } }
    }

    func markDone(_ c: Int) {
        if c < chunks.count && !chunks[c].done {
            chunks[c].done = true
            doneChunks += 1
        }
    }

    var pacing: Double { Swift.min(bbr.pacingRate, p.maxRate) }

    func pick() -> (UInt32, UInt8, Bool)? {
        while !repairQ.isEmpty {
            let c = repairQ.removeFirst()
            let ch = chunks[Int(c)]
            if ch.done || Int(ch.acked) + Int(ch.inflight) >= Int(ch.k) { continue }
            let j = chunks[Int(c)].nextRep
            chunks[Int(c)].nextRep = (chunks[Int(c)].nextRep &+ 1) % 128
            return (c, GF.repairBase + j, true)
        }
        while cursor < chunks.count {
            if chunks[cursor].done { cursor += 1; continue }
            if !chunks[cursor].started {
                chunks[cursor].started = true
                chunks[cursor].proactiveLeft = UInt8(Swift.min((Double(chunks[cursor].k) * fec).rounded(.up), 127))
            }
            let c = UInt32(cursor)
            if chunks[cursor].nextSrc < chunks[cursor].k {
                let i = chunks[cursor].nextSrc
                chunks[cursor].nextSrc += 1
                return (c, i, false)
            }
            if chunks[cursor].proactiveLeft > 0 {
                chunks[cursor].proactiveLeft -= 1
                let j = chunks[cursor].nextRep
                chunks[cursor].nextRep = (chunks[cursor].nextRep &+ 1) % 128
                cursor += 1
                return (c, GF.repairBase + j, true)
            }
            cursor += 1
        }
        for i in 0..<chunks.count {
            let ch = chunks[i]
            if !ch.done && ch.started && Int(ch.acked) + Int(ch.inflight) < Int(ch.k) {
                let j = chunks[i].nextRep
                chunks[i].nextRep = (chunks[i].nextRep &+ 1) % 128
                return (UInt32(i), GF.repairBase + j, true)
            }
        }
        return nil
    }

    func build(_ c: UInt32, _ idx: UInt8, _ pn: UInt32) -> [UInt8] {
        let cb = p.chunkBytes
        let t = p.symLen
        let len = chunkLen(UInt64(data.count), UInt64(cb), Int(c))
        let k = Int(chunks[Int(c)].k)
        let start = Int(c) * cb
        func byte(_ off: Int) -> UInt8 {
            if off < len { return data[start + off] }
            if off < len + hashLen { return hashes[Int(c)][off - len] }
            return 0
        }
        func sym(_ i: Int) -> [UInt8] { (0..<t).map { byte(i * t + $0) } }
        let payload: [UInt8]
        if Int(idx) < k {
            payload = sym(Int(idx))
        } else {
            payload = GF.encodeRepair((0..<k).map(sym), idx - GF.repairBase)
        }
        return encodePacket(.sym(Sym(flags: 0, xfer: xfer, pn: pn, block: c, k: UInt8(k), idx: idx, live: nil, payload: payload)))
    }

    func lose(_ pn: UInt32) {
        guard let s = inflight.removeValue(forKey: pn) else { return }
        inflightBytes -= s.size
        stats.lost += 1
        loss.onOutcome(lost: true)
        let ci = Int(s.chunk)
        if chunks[ci].inflight > 0 { chunks[ci].inflight -= 1 }
        if !chunks[ci].done && Int(chunks[ci].acked) + Int(chunks[ci].inflight) < Int(chunks[ci].k) { repairQ.append(s.chunk) }
    }

    func detectLoss(_ now: Double) {
        guard let la = largestAcked else { return }
        let thresh = 1.125 * Swift.max(rtt.srtt, rtt.latest)
        let lost = inflight.filter { $0.key < la && ($0.key &+ 3 <= la || now - $0.value.t >= thresh + 0.002) }.keys.sorted()
        for pn in lost { lose(pn) }
    }

    public func pollTransmit(_ now: Double) -> [UInt8]? {
        if isComplete { return nil }
        if !offerAcked {
            let due = offerSent.map { now - $0 >= Swift.max(rtt.rto, 0.05) } ?? true
            if due {
                offerSent = now
                lastProgress = now
                return encodePacket(.offer(offer))
            }
            return nil
        }
        if now < nextSend || Double(inflightBytes) >= bbr.cwnd { return nil }
        guard let (c, idx, repair) = pick() else { return nil }
        let pn = nextPn
        nextPn += 1
        let d = build(c, idx, pn)
        if inflight.isEmpty { lastProgress = now }
        inflight[pn] = Sent(chunk: c, idx: idx, size: d.count, t: now, delivered: delivered, deliveredT: Swift.max(deliveredT, 0))
        inflightBytes += d.count
        chunks[Int(c)].inflight += 1
        stats.packetsSent += 1
        stats.bytesSent += d.count
        if repair { stats.repairSent += 1 }
        nextSend = Swift.max(nextSend, now - 0.002) + Double(d.count) / pacing
        return d
    }

    public func onDatagram(_ now: Double, _ d: [UInt8]) {
        guard case .ack(let a)? = decodePacket(d), a.xfer == xfer, !isComplete else { return }
        if a.flags & LXF.aOfferSeen != 0 { offerAcked = true }
        var progressed = false
        var newly: [(UInt32, Sent)] = []
        for (start, len) in a.sack {
            let end = start &+ UInt32(len)
            for pn in inflight.keys.filter({ $0 >= start && $0 < end }).sorted() {
                if let s = inflight.removeValue(forKey: pn) { newly.append((pn, s)) }
            }
        }
        for (pn, s) in newly {
            inflightBytes -= s.size
            delivered += UInt64(s.size)
            deliveredT = now
            loss.onOutcome(lost: false)
            let ci = Int(s.chunk)
            if chunks[ci].inflight > 0 { chunks[ci].inflight -= 1 }
            let bit = Int(s.idx)
            if chunks[ci].mask[bit / 64] >> UInt64(bit % 64) & 1 == 0 {
                chunks[ci].mask[bit / 64] |= 1 << UInt64(bit % 64)
                chunks[ci].acked += 1
            }
            if largestAcked == nil || pn > largestAcked! { largestAcked = pn }
            let dt = Swift.max(now - Swift.max(s.deliveredT, s.t), 1e-4)
            let rate = Double(delivered - s.delivered) / dt
            if rtt.hasSample || rate > 0 {
                let scale = bbr.queueSmall ? 1.0 / (1.0 - Swift.min(loss.p, 0.8)) : 1.0
                bbr.onSample(now: now, rate: Swift.min(rate * scale, p.maxRate * 1.5), rtt: Swift.max(now - s.t, 1e-4))
            }
            progressed = true
        }
        if let (_, s) = newly.max(by: { $0.0 < $1.0 }) {
            rtt.onSample(Swift.max((now - s.t) - Double(a.delayUs) / 1e6, 1e-4))
        }
        for (s, l) in a.done {
            var c = s
            let end = Swift.min(s &+ l, UInt32(chunks.count))
            while c < end {
                if !chunks[Int(c)].done { markDone(Int(c)); progressed = true }
                c += 1
            }
        }
        for b in a.bad where Int(b) < chunks.count {
            if !chunks[Int(b)].done || chunks[Int(b)].acked > 0 {
                chunks[Int(b)].done = false
                chunks[Int(b)].acked = 0
                chunks[Int(b)].mask = [0, 0, 0, 0]
                stats.badChunks += 1
                for _ in 0..<chunks[Int(b)].k { repairQ.append(b) }
            }
        }
        if a.flags & LXF.aComplete != 0 { isComplete = true }
        if progressed { lastProgress = now }
        detectLoss(now)
        if p.autoFec && loss.p > 0 {
            let want = Swift.min(fecRatioFor(k: p.k, p: loss.p, burst: loss.burstLen, target: 0.05), 1)
            fec = 0.5 * fec + 0.5 * Swift.max(want, Swift.min(p.fecRatio, 0.02))
        }
        stats.srttMs = rtt.srtt * 1000
        stats.rateMbps = pacing * 8 / 1e6
        stats.loss = loss.p
        stats.burst = loss.burstLen
        stats.fecRatio = fec
    }

    public func nextWakeup(_ now: Double) -> Double? {
        if isComplete { return nil }
        if !offerAcked { return (offerSent.map { $0 + Swift.max(rtt.rto, 0.05) }) ?? now }
        var t: Double?
        func upd(_ x: Double) { t = t.map { Swift.min($0, x) } ?? x }
        if !inflight.isEmpty {
            upd(lastProgress + rtt.rto)
            if let la = largestAcked, let m = inflight.filter({ $0.key < la }).min(by: { $0.key < $1.key }) {
                upd(m.value.t + 1.125 * Swift.max(rtt.srtt, rtt.latest) + 0.002)
            }
        }
        if Double(inflightBytes) < bbr.cwnd && (!repairQ.isEmpty || cursor < chunks.count || doneChunks < chunks.count) {
            upd(Swift.max(nextSend, now))
        }
        return t
    }

    public func onTimeout(_ now: Double) {
        if isComplete { return }
        if largestAcked != nil { detectLoss(Swift.max(now, 0)) }
        if !inflight.isEmpty && now - lastProgress >= rtt.rto {
            stats.timeouts += 1
            for pn in inflight.keys.sorted().prefix(32) { lose(pn) }
            rtt.backOff()
            lastProgress = now
            largestAcked = largestAcked ?? 0
        }
    }
}

func rangesOf(_ it: [Bool]) -> [(UInt32, UInt32)] {
    var out: [(UInt32, UInt32)] = []
    for (i, d) in it.enumerated() where d {
        if let l = out.last, l.0 + l.1 == UInt32(i) { out[out.count - 1].1 += 1 } else { out.append((UInt32(i), 1)) }
    }
    return out
}

struct RxChunk {
    var done = false
    var syms: [(UInt8, [UInt8])] = []
}

public struct ResumeState: Sendable {
    public var xfer: UInt32
    public var root: [UInt8]
    public var hashes: [[UInt8]?]
}

public final class BulkReceiver: Endpoint {
    var offer: Offer?
    var epoch: UInt8 = 0
    var chunks: [RxChunk] = []
    var hashes: [[UInt8]?] = []
    var ranges: [(UInt32, UInt32)] = []
    var largest: (UInt32, Double)?
    var unacked = 0
    var firstUnackedAt = 0.0
    var ackNow = false
    var out: [(UInt32, [UInt8])] = []
    var bad: [UInt32] = []
    var saved: ResumeState?
    var doneChunks = 0
    public private(set) var isComplete = false
    public private(set) var failed = false
    public var symbolsReceived = 0
    public var duplicateSymbols = 0
    static let ackDelay = 0.004

    public init() {}
    public init(resume: ResumeState) { saved = resume }

    public func exportState() -> ResumeState? {
        guard let o = offer else { return nil }
        return ResumeState(xfer: o.xfer, root: o.root, hashes: hashes)
    }

    public var progress: (done: Int, total: Int) { (doneChunks, chunks.count) }

    /// Verified chunks since the last call: (chunk index, bytes).
    public func popChunks() -> [(UInt32, [UInt8])] { defer { out = [] }; return out }

    func chunkK(_ c: Int) -> Int {
        let o = offer!
        return kOf(chunkLen(o.totalLen, UInt64(o.chunkBytes), c), Int(o.symLen))
    }

    func onOffer(_ o: Offer) {
        let fresh = offer.map { $0.xfer != o.xfer || $0.root != o.root } ?? true
        if fresh {
            let n = nChunks(o.totalLen, UInt64(o.chunkBytes))
            chunks = (0..<n).map { _ in RxChunk() }
            hashes = [[UInt8]?](repeating: nil, count: n)
            doneChunks = 0
            isComplete = false
            if let s = saved, s.xfer == o.xfer, s.root == o.root, s.hashes.count == n {
                for (i, h) in s.hashes.enumerated() where h != nil {
                    chunks[i].done = true
                    hashes[i] = h
                    doneChunks += 1
                }
            }
            saved = nil
            offer = o
            epoch = o.epoch
            ranges = []
            largest = nil
        } else if o.epoch != epoch {
            epoch = o.epoch
            ranges = []
            largest = nil
        }
        ackNow = true
    }

    func notePn(_ pn: UInt32, _ now: Double) {
        var i = ranges.firstIndex { $0.0 + $0.1 >= pn } ?? ranges.count
        if i < ranges.count && ranges[i].0 <= pn && pn < ranges[i].0 + ranges[i].1 { return }
        if i < ranges.count && ranges[i].0 + ranges[i].1 == pn {
            ranges[i].1 += 1
            if i + 1 < ranges.count && ranges[i + 1].0 == pn + 1 {
                ranges[i].1 += ranges[i + 1].1
                ranges.remove(at: i + 1)
            }
        } else if i < ranges.count && ranges[i].0 == pn + 1 {
            ranges[i].0 = pn
            ranges[i].1 += 1
        } else {
            ranges.insert((pn, 1), at: i)
        }
        i = 0
        if ranges.count > 64 { ranges.removeFirst() }
        if largest == nil || pn > largest!.0 { largest = (pn, now) }
    }

    func tryDecode(_ c: Int) {
        let o = offer!
        let k = chunkK(c)
        if chunks[c].syms.count < k { return }
        guard let src = GF.decode(k: k, chunks[c].syms.map { (idx: $0.0, sym: $0.1) }) else { return }
        let len = chunkLen(o.totalLen, UInt64(o.chunkBytes), c)
        var block = Array(src.joined())
        block = Array(block.prefix(len + hashLen))
        let data = Array(block[0..<len])
        let tr = Array(block[len...])
        if chunkHash(data) == tr {
            hashes[c] = tr
            chunks[c].done = true
            chunks[c].syms = []
            doneChunks += 1
            out.append((UInt32(c), data))
            if doneChunks == chunks.count {
                let hs = hashes.map { $0! }
                if rootOf(hs) == o.root { isComplete = true } else { failed = true }
            }
            ackNow = true
        } else {
            chunks[c].syms = []
            bad.append(UInt32(c))
            ackNow = true
        }
    }

    func buildAck(_ now: Double) -> [UInt8] {
        let o = offer!
        var done = rangesOf(chunks.map { $0.done })
        if done.count > LXF.maxDone {
            let tail = Array(done.suffix(LXF.maxDone / 2))
            done = Array(done.prefix(LXF.maxDone / 2)) + tail
        }
        var a = Ack()
        a.flags = LXF.aOfferSeen | (isComplete ? LXF.aComplete : 0)
        a.xfer = o.xfer
        let (largest, lt) = self.largest ?? (0, now)
        a.largest = largest
        a.delayUs = UInt32(Swift.max(now - lt, 0) * 1e6)
        a.sack = ranges.reversed().prefix(LXF.maxSack).map { ($0.0, UInt16(Swift.min($0.1, UInt32(UInt16.max)))) }
        a.done = done
        a.bad = Array(bad.prefix(LXF.maxBad))
        bad = []
        unacked = 0
        ackNow = false
        return encodePacket(.ack(a))
    }

    public func pollTransmit(_ now: Double) -> [UInt8]? {
        guard offer != nil else { return nil }
        let due = ackNow || unacked >= 2 || (unacked > 0 && now >= firstUnackedAt + BulkReceiver.ackDelay)
        return due ? buildAck(now) : nil
    }

    public func onDatagram(_ now: Double, _ d: [UInt8]) {
        switch decodePacket(d) {
        case .offer(let o)?: onOffer(o)
        case .sym(let s)?:
            guard let o = offer, s.xfer == o.xfer, s.live == nil else { return }
            let c = Int(s.block)
            if c >= chunks.count || s.payload.count != Int(o.symLen) { return }
            notePn(s.pn, now)
            if unacked == 0 { firstUnackedAt = now }
            unacked += 1
            symbolsReceived += 1
            if chunks[c].done || chunks[c].syms.contains(where: { $0.0 == s.idx }) {
                duplicateSymbols += 1
                if chunks[c].done { ackNow = true }
                return
            }
            chunks[c].syms.append((s.idx, s.payload))
            tryDecode(c)
        default: break
        }
    }

    public func nextWakeup(_ now: Double) -> Double? { unacked > 0 ? firstUnackedAt + BulkReceiver.ackDelay : nil }
    public func onTimeout(_ now: Double) {}
}
