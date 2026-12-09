import Foundation

struct ByteWriter {
    var data = Data()

    init(capacity: Int = 0) { data.reserveCapacity(capacity) }

    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u16(_ v: UInt16) { data.append(UInt8(v >> 8)); data.append(UInt8(truncatingIfNeeded: v)) }
    mutating func u32(_ v: UInt32) {
        data.append(UInt8(truncatingIfNeeded: v >> 24)); data.append(UInt8(truncatingIfNeeded: v >> 16))
        data.append(UInt8(truncatingIfNeeded: v >> 8)); data.append(UInt8(truncatingIfNeeded: v))
    }
    mutating func u64(_ v: UInt64) { u32(UInt32(truncatingIfNeeded: v >> 32)); u32(UInt32(truncatingIfNeeded: v)) }
    mutating func bytes(_ d: Data) { data.append(d) }
    mutating func bytes(_ b: [UInt8]) { data.append(contentsOf: b) }
}

/// Big-endian reader over a byte array. Every short read throws the error given at init.
struct ByteReader {
    let bytes: [UInt8]
    var pos = 0
    let shortError: ProtocolError

    init(_ data: Data, shortError: ProtocolError) { bytes = [UInt8](data); self.shortError = shortError }
    init(_ bytes: [UInt8], shortError: ProtocolError) { self.bytes = bytes; self.shortError = shortError }

    var remaining: Int { bytes.count - pos }

    mutating func u8() throws(ProtocolError) -> UInt8 {
        guard remaining >= 1 else { throw shortError }
        defer { pos += 1 }
        return bytes[pos]
    }
    mutating func u16() throws(ProtocolError) -> UInt16 {
        guard remaining >= 2 else { throw shortError }
        defer { pos += 2 }
        return UInt16(bytes[pos]) << 8 | UInt16(bytes[pos + 1])
    }
    mutating func u32() throws(ProtocolError) -> UInt32 {
        guard remaining >= 4 else { throw shortError }
        defer { pos += 4 }
        return BigEndian.u32(bytes, pos)
    }
    mutating func u64() throws(ProtocolError) -> UInt64 {
        let hi = try u32(), lo = try u32()
        return UInt64(hi) << 32 | UInt64(lo)
    }
    mutating func take(_ n: Int) throws(ProtocolError) -> [UInt8] {
        guard n >= 0, remaining >= n else { throw shortError }
        defer { pos += n }
        return Array(bytes[pos..<(pos + n)])
    }
}

/// Big-endian loads from a byte array at an offset (caller checks bounds).
enum BigEndian {
    static func u16(_ b: [UInt8], _ o: Int) -> UInt16 { UInt16(b[o]) << 8 | UInt16(b[o + 1]) }
    static func u32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) << 24 | UInt32(b[o + 1]) << 16 | UInt32(b[o + 2]) << 8 | UInt32(b[o + 3])
    }
    static func u64(_ b: [UInt8], _ o: Int) -> UInt64 { UInt64(u32(b, o)) << 32 | UInt64(u32(b, o + 4)) }
}

enum WireText {
    /// UTIs are printable ASCII without spaces.
    static func uti(_ bytes: [UInt8]) -> String? {
        guard !bytes.isEmpty, bytes.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// File names: valid UTF-8 without `/`, `\` or NUL. Empty means no name.
    static func name(_ bytes: [UInt8]) -> String?? {
        if bytes.isEmpty { return .some(nil) }
        guard !bytes.contains(where: { $0 == 0x2F || $0 == 0x5C || $0 == 0 }),
              let s = utf8(bytes) else { return nil }
        return .some(s)
    }

    // String(validating:as:) is iOS 18+; invalid input decodes to U+FFFD, so a round trip that
    // changes the bytes means it was not valid UTF-8
    static func utf8(_ bytes: [UInt8]) -> String? {
        let s = String(decoding: bytes, as: UTF8.self)
        return s.utf8.elementsEqual(bytes) ? s : nil
    }

    static func isValidName(_ s: String) -> Bool {
        !s.utf8.contains(where: { $0 == 0x2F || $0 == 0x5C || $0 == 0 })
    }
}

enum Hex {
    private static let digits = Array("0123456789abcdef".utf8)
    static func lower(_ bytes: [UInt8]) -> String {
        var out = [UInt8]()
        out.reserveCapacity(bytes.count * 2)
        for b in bytes { out.append(digits[Int(b >> 4)]); out.append(digits[Int(b & 15)]) }
        return String(decoding: out, as: UTF8.self)
    }
}
