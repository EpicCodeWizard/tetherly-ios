// Chunk-hash integrity over a reliable byte stream (TCP, QUIC stream, WebSocket) and the stale-frame
// queue for live media on a stream. Twin of tetherly's src-tauri/crates/linkxfer/src/stream.rs.
// Frame: u8 type, u32 length, body (big endian).

import Foundation

public enum StreamType {
    public static let offer: UInt8 = 1, have: UInt8 = 2, chunk: UInt8 = 3, bad: UInt8 = 4, done: UInt8 = 5, live: UInt8 = 6
}
public let defaultStreamChunk = 256 * 1024
let maxStreamFrame = 64 << 20

public func streamFrame(_ t: UInt8, _ body: [UInt8]) -> [UInt8] {
    var o: [UInt8] = [t]
    let n = UInt32(body.count)
    o += [UInt8(n >> 24), UInt8((n >> 16) & 255), UInt8((n >> 8) & 255), UInt8(n & 255)]
    return o + body
}

func be32(_ b: [UInt8], _ o: Int) -> UInt32 { (0..<4).reduce(0) { $0 << 8 | UInt32(b[o + $1]) } }
func be64(_ b: [UInt8], _ o: Int) -> UInt64 { (0..<8).reduce(0) { $0 << 8 | UInt64(b[o + $1]) } }
func putBe32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255)] }

public struct FrameBuf {
    var buf: [UInt8] = []
    public init() {}
    public mutating func push(_ d: [UInt8]) { buf += d }
    /// The next whole frame; throws on a length beyond the limit (the stream is broken).
    public mutating func next() throws -> (UInt8, [UInt8])? {
        if buf.count < 5 { return nil }
        let len = Int(be32(buf, 1))
        if len > maxStreamFrame { throw StreamError.badLength }
        if buf.count < 5 + len { return nil }
        let t = buf[0]
        let body = Array(buf[5..<5 + len])
        buf.removeFirst(5 + len)
        return (t, body)
    }
}

public enum StreamError: Error { case badLength }

public final class StreamSender {
    let xfer: UInt32
    let data: [UInt8]
    let chunk: Int
    var hashes: [[UInt8]] = []
    var have: [Bool]
    var queue: [UInt32] = []
    var started = false, offered = false
    var fb = FrameBuf()
    public private(set) var complete = false
    public private(set) var resent = 0

    public init(xfer: UInt32, data: [UInt8], chunk: Int = defaultStreamChunk) {
        self.xfer = xfer; self.data = data; self.chunk = chunk
        let n = nChunks(UInt64(data.count), UInt64(chunk))
        for c in 0..<n { hashes.append(chunkHash(data[c * chunk..<Swift.min((c + 1) * chunk, data.count)])) }
        have = [Bool](repeating: false, count: n)
    }

    public func onBytes(_ d: [UInt8]) {
        fb.push(d)
        while let (t, b) = try? fb.next() {
            switch t {
            case StreamType.have where b.count >= 4:
                let n = Int(be32(b, 0))
                for i in 0..<n {
                    let o = 4 + i * 8
                    if b.count < o + 8 { break }
                    let (s, l) = (be32(b, o), be32(b, o + 4))
                    var c = s
                    while c < s &+ l && Int(c) < have.count { have[Int(c)] = true; c += 1 }
                }
                queue = (0..<have.count).filter { !have[$0] }.map { UInt32($0) }
                started = true
            case StreamType.bad where b.count >= 4:
                let c = be32(b, 0)
                if Int(c) < have.count { queue.append(c); resent += 1 }
            case StreamType.done: complete = true
            default: break
            }
        }
    }

    /// Up to about `max` bytes to write now (whole frames).
    public func pollBytes(max: Int) -> [UInt8] {
        var out: [UInt8] = []
        if !offered {
            offered = true
            var b = putBe32(xfer)
            for s in stride(from: 56, through: 0, by: -8) { b.append(UInt8((UInt64(data.count) >> UInt64(s)) & 255)) }
            b += putBe32(UInt32(chunk))
            b += rootOf(hashes)
            out += streamFrame(StreamType.offer, b)
        }
        while started && out.count < max && !queue.isEmpty {
            let c = Int(queue.removeFirst())
            var b = putBe32(UInt32(c))
            b += data[c * chunk..<Swift.min((c + 1) * chunk, data.count)]
            b += hashes[c]
            out += streamFrame(StreamType.chunk, b)
        }
        return out
    }
}

public final class StreamReceiver {
    var fb = FrameBuf()
    var total: UInt64 = 0
    var chunk = 0
    var root: [UInt8] = []
    var xfer: UInt32 = 0
    public private(set) var hashes: [[UInt8]?]
    var outQ: [UInt8] = []
    var chunks: [(UInt32, [UInt8])] = []
    public private(set) var complete = false
    public private(set) var failed = false
    public private(set) var badChunks = 0

    public init(have: [[UInt8]?]? = nil) { hashes = have ?? [] }

    public func popChunks() -> [(UInt32, [UInt8])] { defer { chunks = [] }; return chunks }
    public func pollBytes() -> [UInt8] { defer { outQ = [] }; return outQ }

    public func onBytes(_ d: [UInt8]) {
        fb.push(d)
        while true {
            let f: (UInt8, [UInt8])?
            do { f = try fb.next() } catch { failed = true; return }
            guard let (t, b) = f else { break }
            if t == StreamType.offer && b.count >= 48 {
                xfer = be32(b, 0)
                total = be64(b, 4)
                chunk = Int(be32(b, 12))
                root = Array(b[16..<48])
                let n = nChunks(total, UInt64(chunk))
                if hashes.count != n { hashes = [[UInt8]?](repeating: nil, count: n) }
                var have: [(UInt32, UInt32)] = []
                for (i, h) in hashes.enumerated() where h != nil {
                    if let l = have.last, l.0 + l.1 == UInt32(i) { have[have.count - 1].1 += 1 } else { have.append((UInt32(i), 1)) }
                }
                var body = putBe32(UInt32(have.count))
                for (s, l) in have { body += putBe32(s) + putBe32(l) }
                outQ += streamFrame(StreamType.have, body)
                checkDone()
            } else if t == StreamType.chunk && b.count >= 4 + hashLen {
                let c = Int(be32(b, 0))
                let data = Array(b[4..<b.count - hashLen])
                let tr = Array(b[(b.count - hashLen)...])
                if c < hashes.count && chunkHash(data) == tr && data.count == Swift.min(Int(total) - c * chunk, chunk) {
                    if hashes[c] == nil {
                        hashes[c] = tr
                        chunks.append((UInt32(c), data))
                    }
                    checkDone()
                } else if c < hashes.count {
                    badChunks += 1
                    outQ += streamFrame(StreamType.bad, putBe32(UInt32(c)))
                }
            }
        }
    }

    func checkDone() {
        if !complete && !hashes.isEmpty && hashes.allSatisfy({ $0 != nil }) {
            if rootOf(hashes.map { $0! }) == root {
                complete = true
                outQ += streamFrame(StreamType.done, putBe32(xfer))
            } else {
                failed = true
            }
        }
    }
}

/// Live frames on a stream: a bounded queue that drops what can no longer be useful (older than
/// the deadline, or beyond the byte budget), oldest non-key frames first.
public final class StaleQueue {
    var q: [(Double, Bool, [UInt8])] = []
    var bytes = 0
    public var maxBytes: Int
    public var deadline: Double
    public private(set) var dropped = 0

    public init(maxBytes: Int, deadline: Double) { self.maxBytes = maxBytes; self.deadline = deadline }

    public func push(now: Double, key: Bool, data: [UInt8]) {
        bytes += data.count
        q.append((now, key, data))
        while bytes > maxBytes && q.count > 1 {
            let i = q.firstIndex { !$0.1 } ?? 0
            if i == q.count - 1 { break }
            bytes -= q.remove(at: i).2.count
            dropped += 1
        }
    }

    public func pop(now: Double) -> (Bool, [UInt8])? {
        while !q.isEmpty {
            let f = q.removeFirst()
            bytes -= f.2.count
            if now - f.0 <= deadline || (f.1 && q.isEmpty) { return (f.1, f.2) }
            dropped += 1
        }
        return nil
    }

    public var count: Int { q.count }
}
