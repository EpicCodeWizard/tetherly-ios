// GF(256) and the systematic Cauchy Reed-Solomon erasure code. Twin of tetherly's src-tauri/crates/linkxfer/src/gf.rs.
// A block has k <= 128 source symbols (index 0..k-1); repair j (0..127) has wire index 128 + j and
// is the sum of c(j, i) * source_i with c(j, i) = 1 / (j xor (255 - i)). Any k distinct symbols of a
// block rebuild it.

import Foundation

public enum GF {
    public static let maxK = 128
    public static let repairBase: UInt8 = 128

    static let tables: (exp: [UInt8], log: [UInt8]) = {
        var exp = [UInt8](repeating: 0, count: 512)
        var log = [UInt8](repeating: 0, count: 256)
        var x: UInt16 = 1
        for i in 0..<255 {
            exp[i] = UInt8(x)
            log[Int(x)] = UInt8(i)
            x <<= 1
            if x & 0x100 != 0 { x ^= 0x11d }
        }
        for j in 255..<512 { exp[j] = exp[j - 255] }
        return (exp, log)
    }()

    @inline(__always) public static func mul(_ a: UInt8, _ b: UInt8) -> UInt8 {
        if a == 0 || b == 0 { return 0 }
        return tables.exp[Int(tables.log[Int(a)]) + Int(tables.log[Int(b)])]
    }

    public static func inv(_ a: UInt8) -> UInt8 { tables.exp[255 - Int(tables.log[Int(a)])] }

    public static func coeff(_ j: UInt8, _ i: Int) -> UInt8 { inv(j ^ (255 - UInt8(i))) }

    static func row(_ c: UInt8) -> [UInt8] { (0..<256).map { mul(c, UInt8($0)) } }

    /// dst ^= c * src
    public static func axpy(_ dst: inout [UInt8], _ c: UInt8, _ src: [UInt8]) {
        if c == 0 { return }
        if c == 1 {
            for i in 0..<Swift.min(dst.count, src.count) { dst[i] ^= src[i] }
            return
        }
        let r = row(c)
        for i in 0..<Swift.min(dst.count, src.count) { dst[i] ^= r[Int(src[i])] }
    }

    static func scale(_ dst: inout [UInt8], _ c: UInt8) {
        let r = row(c)
        for i in 0..<dst.count { dst[i] = r[Int(dst[i])] }
    }

    public static func encodeRepair(_ src: [[UInt8]], _ j: UInt8) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: src.first?.count ?? 0)
        for (i, s) in src.enumerated() { axpy(&out, coeff(j, i), s) }
        return out
    }

    /// The k source symbols from received (wire index, symbol) pairs, or nil with fewer than k distinct.
    public static func decode(k: Int, _ rx: [(idx: UInt8, sym: [UInt8])]) -> [[UInt8]]? {
        if k == 0 || k > maxK { return nil }
        guard let t = rx.first?.sym.count else { return nil }
        var src = [[UInt8]?](repeating: nil, count: k)
        var reps: [(UInt8, [UInt8])] = []
        var seenRep = [Bool](repeating: false, count: 128)
        for (idx, s) in rx {
            if s.count != t { return nil }
            if Int(idx) < k {
                if src[Int(idx)] == nil { src[Int(idx)] = s }
            } else if idx >= repairBase && !seenRep[Int(idx - repairBase)] {
                seenRep[Int(idx - repairBase)] = true
                reps.append((idx - repairBase, s))
            }
        }
        let missing = (0..<k).filter { src[$0] == nil }
        let m = missing.count
        if m > reps.count { return nil }
        if m > 0 {
            var a: [[UInt8]] = []
            var b: [[UInt8]] = []
            for (j, r) in reps.prefix(m) {
                var rhs = r
                for i in 0..<k { if let s = src[i] { axpy(&rhs, coeff(j, i), s) } }
                a.append(missing.map { coeff(j, $0) })
                b.append(rhs)
            }
            for col in 0..<m {
                guard let piv = (col..<m).first(where: { a[$0][col] != 0 }) else { return nil }
                a.swapAt(col, piv); b.swapAt(col, piv)
                let ip = inv(a[col][col])
                for x in 0..<a[col].count { a[col][x] = mul(a[col][x], ip) }
                scale(&b[col], ip)
                for r in 0..<m where r != col && a[r][col] != 0 {
                    let f = a[r][col]
                    for x in 0..<a[r].count { a[r][x] ^= mul(f, a[col][x]) }
                    let bc = b[col]
                    axpy(&b[r], f, bc)
                }
            }
            for (n, i) in missing.enumerated() { src[i] = b[n] }
        }
        return src.map { $0! }
    }
}
