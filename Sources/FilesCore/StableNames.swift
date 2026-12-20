import Foundation

/// Order-independent unique file names: colliding bases get a suffix from the id, so a READ by
/// name always resolves to the item ENUMERATE sized.
public enum StableNames {
    public static func assign(_ items: [(id: String, base: String)], ext: String) -> [String: String] {
        var counts: [String: Int] = [:]
        for it in items { counts[it.base, default: 0] += 1 }
        var out: [String: String] = [:]
        for it in items {
            if counts[it.base] == 1 {
                out[it.id] = it.base + "." + ext
            } else {
                out[it.id] = it.base + " (" + token(it.id) + ")." + ext
            }
        }
        return out
    }

    /// 12 hex digits of a 64-bit FNV-1a hash.
    public static func token(_ s: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01b3 }
        return String(format: "%012llx", h & 0xffff_ffff_ffff)
    }
}
