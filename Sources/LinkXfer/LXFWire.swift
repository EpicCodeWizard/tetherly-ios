// LXF1 datagram wire format (big endian). Twin of crates/linkxfer/src/wire.rs; the byte layouts are
// in app/docs/setup-architecture.md, "Route model and transport".

import Foundation

public enum LXF {
    public static let ver: UInt8 = 1
    public static let tSym: UInt8 = 1, tAck: UInt8 = 2, tOffer: UInt8 = 3, tCtrl: UInt8 = 5
    public static let maxSack = 16, maxDone = 24, maxBad = 8
    public static let fLive: UInt8 = 1, fKey: UInt8 = 2
    public static let aOfferSeen: UInt8 = 1, aComplete: UInt8 = 2
}

public struct LiveHdr: Equatable, Sendable {
    public var frameLen: UInt32, tsMs: UInt32, deadlineMs: UInt16
    public init(frameLen: UInt32, tsMs: UInt32, deadlineMs: UInt16) { self.frameLen = frameLen; self.tsMs = tsMs; self.deadlineMs = deadlineMs }
}

public struct Sym: Equatable, Sendable {
    public var flags: UInt8, xfer: UInt32, pn: UInt32, block: UInt32, k: UInt8, idx: UInt8
    public var live: LiveHdr?
    public var payload: [UInt8]
    public init(flags: UInt8, xfer: UInt32, pn: UInt32, block: UInt32, k: UInt8, idx: UInt8, live: LiveHdr?, payload: [UInt8]) {
        self.flags = flags; self.xfer = xfer; self.pn = pn; self.block = block; self.k = k; self.idx = idx; self.live = live; self.payload = payload
    }
}

public struct Ack: Equatable, Sendable {
    public var flags: UInt8 = 0, xfer: UInt32 = 0, largest: UInt32 = 0, delayUs: UInt32 = 0
    public var sack: [(UInt32, UInt16)] = []
    public var done: [(UInt32, UInt32)] = []
    public var bad: [UInt32] = []
    public init() {}
    public static func == (a: Ack, b: Ack) -> Bool {
        a.flags == b.flags && a.xfer == b.xfer && a.largest == b.largest && a.delayUs == b.delayUs && a.bad == b.bad
            && a.sack.map { [$0.0, UInt32($0.1)] } == b.sack.map { [$0.0, UInt32($0.1)] } && a.done.map { [$0.0, $0.1] } == b.done.map { [$0.0, $0.1] }
    }
}

public struct Offer: Equatable, Sendable {
    public var epoch: UInt8, xfer: UInt32, totalLen: UInt64, chunkBytes: UInt32, symLen: UInt16, root: [UInt8]
    public init(epoch: UInt8, xfer: UInt32, totalLen: UInt64, chunkBytes: UInt32, symLen: UInt16, root: [UInt8]) {
        self.epoch = epoch; self.xfer = xfer; self.totalLen = totalLen; self.chunkBytes = chunkBytes; self.symLen = symLen; self.root = root
    }
}

public enum Ctrl: Equatable, Sendable {
    case nack(stream: UInt32, frame: UInt32, need: UInt8)
    case keyReq(stream: UInt32, frame: UInt32)
    case rate(stream: UInt32, kbps: UInt32, fecPermille: UInt16, lossPpm: UInt32)
    case ping(stream: UInt32, ts: UInt32)
    case pong(stream: UInt32, ts: UInt32, peerMs: UInt32)
}

public enum Packet: Equatable, Sendable {
    case sym(Sym), ack(Ack), offer(Offer), ctrl(Ctrl)
}

struct Writer {
    var o: [UInt8] = []
    mutating func u8(_ v: UInt8) { o.append(v) }
    mutating func u16(_ v: UInt16) { o.append(UInt8(v >> 8)); o.append(UInt8(v & 255)) }
    mutating func u32(_ v: UInt32) { for s in [24, 16, 8, 0] { o.append(UInt8((v >> UInt32(s)) & 255)) } }
    mutating func u64(_ v: UInt64) { for s in stride(from: 56, through: 0, by: -8) { o.append(UInt8((v >> UInt64(s)) & 255)) } }
}

struct Reader {
    let d: [UInt8]
    var i = 0
    init(_ d: [UInt8]) { self.d = d }
    mutating func u8() -> UInt8? { guard i < d.count else { return nil }; defer { i += 1 }; return d[i] }
    mutating func u16() -> UInt16? { guard i + 2 <= d.count else { return nil }; defer { i += 2 }; return UInt16(d[i]) << 8 | UInt16(d[i + 1]) }
    mutating func u32() -> UInt32? {
        guard i + 4 <= d.count else { return nil }
        defer { i += 4 }
        return (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(d[i + $1]) }
    }
    mutating func u64() -> UInt64? {
        guard i + 8 <= d.count else { return nil }
        defer { i += 8 }
        return (0..<8).reduce(UInt64(0)) { $0 << 8 | UInt64(d[i + $1]) }
    }
}

public func encodePacket(_ p: Packet) -> [UInt8] {
    var w = Writer()
    switch p {
    case .sym(let s):
        w.u8(LXF.ver << 4 | LXF.tSym)
        w.u8(s.flags & ~LXF.fLive | (s.live != nil ? LXF.fLive : 0))
        w.u32(s.xfer); w.u32(s.pn); w.u32(s.block); w.u8(s.k); w.u8(s.idx)
        if let l = s.live { w.u32(l.frameLen); w.u32(l.tsMs); w.u16(l.deadlineMs) }
        w.o += s.payload
    case .ack(let a):
        w.u8(LXF.ver << 4 | LXF.tAck); w.u8(a.flags); w.u32(a.xfer); w.u32(a.largest); w.u32(a.delayUs)
        let sack = a.sack.prefix(LXF.maxSack)
        w.u8(UInt8(sack.count))
        for (s, l) in sack { w.u32(s); w.u16(l) }
        let done = a.done.prefix(LXF.maxDone)
        w.u8(UInt8(done.count))
        for (s, l) in done { w.u32(s); w.u32(l) }
        let bad = a.bad.prefix(LXF.maxBad)
        w.u8(UInt8(bad.count))
        for b in bad { w.u32(b) }
    case .offer(let f):
        w.u8(LXF.ver << 4 | LXF.tOffer); w.u8(f.epoch); w.u32(f.xfer); w.u64(f.totalLen); w.u32(f.chunkBytes); w.u16(f.symLen)
        w.o += f.root
    case .ctrl(let c):
        w.u8(LXF.ver << 4 | LXF.tCtrl)
        switch c {
        case .nack(let s, let f, let n): w.u8(1); w.u32(s); w.u32(f); w.u8(n)
        case .keyReq(let s, let f): w.u8(2); w.u32(s); w.u32(f)
        case .rate(let s, let k, let fp, let l): w.u8(3); w.u32(s); w.u32(k); w.u16(fp); w.u32(l)
        case .ping(let s, let t): w.u8(4); w.u32(s); w.u32(t)
        case .pong(let s, let t, let p): w.u8(5); w.u32(s); w.u32(t); w.u32(p)
        }
    }
    return w.o
}

public func decodePacket(_ d: [UInt8]) -> Packet? {
    var r = Reader(d)
    guard let b = r.u8(), b >> 4 == LXF.ver else { return nil }
    switch b & 15 {
    case LXF.tSym:
        guard let flags = r.u8(), let xfer = r.u32(), let pn = r.u32(), let block = r.u32(), let k = r.u8(), let idx = r.u8() else { return nil }
        var live: LiveHdr?
        if flags & LXF.fLive != 0 {
            guard let fl = r.u32(), let ts = r.u32(), let dl = r.u16() else { return nil }
            live = LiveHdr(frameLen: fl, tsMs: ts, deadlineMs: dl)
        }
        return .sym(Sym(flags: flags, xfer: xfer, pn: pn, block: block, k: k, idx: idx, live: live, payload: Array(d[r.i...])))
    case LXF.tAck:
        var a = Ack()
        guard let fl = r.u8(), let x = r.u32(), let l = r.u32(), let dl = r.u32(), let n = r.u8().map(Int.init), n <= LXF.maxSack else { return nil }
        a.flags = fl; a.xfer = x; a.largest = l; a.delayUs = dl
        for _ in 0..<n { guard let s = r.u32(), let len = r.u16() else { return nil }; a.sack.append((s, len)) }
        guard let n2 = r.u8().map(Int.init), n2 <= LXF.maxDone else { return nil }
        for _ in 0..<n2 { guard let s = r.u32(), let len = r.u32() else { return nil }; a.done.append((s, len)) }
        guard let n3 = r.u8().map(Int.init), n3 <= LXF.maxBad else { return nil }
        for _ in 0..<n3 { guard let v = r.u32() else { return nil }; a.bad.append(v) }
        return .ack(a)
    case LXF.tOffer:
        guard let ep = r.u8(), let x = r.u32(), let tl = r.u64(), let cb = r.u32(), let sl = r.u16(), r.i + 32 <= d.count else { return nil }
        return .offer(Offer(epoch: ep, xfer: x, totalLen: tl, chunkBytes: cb, symLen: sl, root: Array(d[r.i..<r.i + 32])))
    case LXF.tCtrl:
        guard let kind = r.u8(), let s = r.u32() else { return nil }
        switch kind {
        case 1: guard let f = r.u32(), let n = r.u8() else { return nil }; return .ctrl(.nack(stream: s, frame: f, need: n))
        case 2: guard let f = r.u32() else { return nil }; return .ctrl(.keyReq(stream: s, frame: f))
        case 3: guard let k = r.u32(), let fp = r.u16(), let l = r.u32() else { return nil }; return .ctrl(.rate(stream: s, kbps: k, fecPermille: fp, lossPpm: l))
        case 4: guard let t = r.u32() else { return nil }; return .ctrl(.ping(stream: s, ts: t))
        case 5: guard let t = r.u32(), let p = r.u32() else { return nil }; return .ctrl(.pong(stream: s, ts: t, peerMs: p))
        default: return nil
        }
    default: return nil
    }
}
