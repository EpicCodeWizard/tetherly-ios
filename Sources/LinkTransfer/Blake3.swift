// BLAKE3 (unkeyed, 32 byte output), the portable reference algorithm. Chunk hashes of the bulk
// transfer are the first 16 bytes; the transfer root is the hash of the concatenated chunk hashes.
// Checked against the Rust `blake3` crate through protocol/test-vectors/linkxfer.

import Foundation

public enum Blake3 {
    static let iv: [UInt32] = [0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, 0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19]
    static let perm: [Int] = [2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8]
    static let chunkStart: UInt32 = 1, chunkEnd: UInt32 = 2, parent: UInt32 = 4, root: UInt32 = 8

    @inline(__always) static func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }

    @inline(__always) static func g(_ s: inout [UInt32], _ a: Int, _ b: Int, _ c: Int, _ d: Int, _ mx: UInt32, _ my: UInt32) {
        s[a] = s[a] &+ s[b] &+ mx
        s[d] = rotr(s[d] ^ s[a], 16)
        s[c] = s[c] &+ s[d]
        s[b] = rotr(s[b] ^ s[c], 12)
        s[a] = s[a] &+ s[b] &+ my
        s[d] = rotr(s[d] ^ s[a], 8)
        s[c] = s[c] &+ s[d]
        s[b] = rotr(s[b] ^ s[c], 7)
    }

    static func round(_ s: inout [UInt32], _ m: [UInt32]) {
        g(&s, 0, 4, 8, 12, m[0], m[1]); g(&s, 1, 5, 9, 13, m[2], m[3])
        g(&s, 2, 6, 10, 14, m[4], m[5]); g(&s, 3, 7, 11, 15, m[6], m[7])
        g(&s, 0, 5, 10, 15, m[8], m[9]); g(&s, 1, 6, 11, 12, m[10], m[11])
        g(&s, 2, 7, 8, 13, m[12], m[13]); g(&s, 3, 4, 9, 14, m[14], m[15])
    }

    static func compress(_ cv: [UInt32], _ block: [UInt32], _ counter: UInt64, _ blockLen: UInt32, _ flags: UInt32) -> [UInt32] {
        var s: [UInt32] = [cv[0], cv[1], cv[2], cv[3], cv[4], cv[5], cv[6], cv[7], iv[0], iv[1], iv[2], iv[3],
                           UInt32(truncatingIfNeeded: counter), UInt32(truncatingIfNeeded: counter >> 32), blockLen, flags]
        var m = block
        for r in 0..<7 {
            round(&s, m)
            if r < 6 { m = perm.map { m[$0] } }
        }
        for i in 0..<8 { s[i] ^= s[i + 8]; s[i + 8] ^= cv[i] }
        return s
    }

    static func words(_ b: ArraySlice<UInt8>) -> [UInt32] {
        var w = [UInt32](repeating: 0, count: 16)
        var padded = Array(b)
        padded += [UInt8](repeating: 0, count: 64 - padded.count)
        for i in 0..<16 { w[i] = UInt32(padded[4 * i]) | UInt32(padded[4 * i + 1]) << 8 | UInt32(padded[4 * i + 2]) << 16 | UInt32(padded[4 * i + 3]) << 24 }
        return w
    }

    struct Output {
        var cv: [UInt32], block: [UInt32], counter: UInt64, blockLen: UInt32, flags: UInt32
        func chainingValue() -> [UInt32] { Array(Blake3.compress(cv, block, counter, blockLen, flags)[0..<8]) }
        func rootBytes() -> [UInt8] {
            let w = Blake3.compress(cv, block, 0, blockLen, flags | Blake3.root)
            var out: [UInt8] = []
            for i in 0..<8 { for s in [0, 8, 16, 24] { out.append(UInt8((w[i] >> UInt32(s)) & 255)) } }
            return out
        }
    }

    static func chunkOutput(_ d: ArraySlice<UInt8>, _ counter: UInt64) -> Output {
        var cv = iv
        let n = d.count
        let blocks = Swift.max((n + 63) / 64, 1)
        var out = Output(cv: cv, block: [], counter: counter, blockLen: 0, flags: 0)
        for b in 0..<blocks {
            let s = d.startIndex + b * 64
            let e = Swift.min(s + 64, d.endIndex)
            let blk = words(d[s..<e])
            var fl: UInt32 = b == 0 ? chunkStart : 0
            if b == blocks - 1 { fl |= chunkEnd }
            out = Output(cv: cv, block: blk, counter: counter, blockLen: UInt32(e - s), flags: fl)
            if b < blocks - 1 { cv = out.chainingValue() }
        }
        return out
    }

    static func parentOutput(_ l: [UInt32], _ r: [UInt32]) -> Output { Output(cv: iv, block: l + r, counter: 0, blockLen: 64, flags: parent) }

    public static func hash(_ data: [UInt8]) -> [UInt8] {
        let n = data.count
        let chunks = Swift.max((n + 1023) / 1024, 1)
        var stack: [[UInt32]] = []
        var last = chunkOutput(data[0..<Swift.min(1024, n)], 0)
        for c in 1..<Swift.max(chunks, 1) where chunks > 1 {
            // push the previous chunk's chaining value, merging completed subtrees
            var cv = last.chainingValue()
            var total = c
            while total & 1 == 0 {
                let l = stack.removeLast()
                cv = parentOutput(l, cv).chainingValue()
                total >>= 1
            }
            stack.append(cv)
            let s = c * 1024
            last = chunkOutput(data[s..<Swift.min(s + 1024, n)], UInt64(c))
        }
        var out = last
        var remaining = stack.count
        while remaining > 0 {
            remaining -= 1
            out = parentOutput(stack[remaining], out.chainingValue())
        }
        return out.rootBytes()
    }
}
