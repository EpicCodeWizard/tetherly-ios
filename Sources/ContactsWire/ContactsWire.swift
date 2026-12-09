import Foundation

/// Frames of the "contacts" data link service. Twin of `contacts_ios::wire` on the PC; the
/// protocol is described there. Frame: `type u8, flags u8, length u32 BE, payload`; flag bit 0
/// is raw deflate (done in ContactsFeature, Compression is not on Linux).
public enum ContactsWire {
    public static let service = "contacts"
    public static let version = 1
    public static let headerLength = 6
    public static let maxPayload = 8 << 20
    public static let flagDeflate: UInt8 = 1

    // PC to phone
    public static let hello: UInt8 = 1
    public static let photos: UInt8 = 2
    // phone to PC
    public static let begin: UInt8 = 16
    public static let records: UInt8 = 17
    public static let deleted: UInt8 = 18
    public static let photo: UInt8 = 19
    public static let synced: UInt8 = 20
    public static let error: UInt8 = 21

    public static func frame(_ type: UInt8, _ payload: Data, flags: UInt8 = 0) -> Data {
        var d = Data(capacity: headerLength + payload.count)
        d.append(type)
        d.append(flags)
        let n = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: n) { d.append(contentsOf: $0) }
        d.append(payload)
        return d
    }

    public static func json(_ type: UInt8, _ object: Any) -> Data {
        frame(type, (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8))
    }

    /// `u16 BE id length, id, u64 BE hash, image bytes` (no bytes: the photo was removed).
    public static func photoPayload(id: String, hash: UInt64, bytes: Data) -> Data {
        let idb = Data(id.utf8)
        var d = Data(capacity: 10 + idb.count + bytes.count)
        withUnsafeBytes(of: UInt16(idb.count).bigEndian) { d.append(contentsOf: $0) }
        d.append(idb)
        withUnsafeBytes(of: hash.bigEndian) { d.append(contentsOf: $0) }
        d.append(bytes)
        return d
    }

    /// FNV-1a 64, the same on the PC.
    public static func fnv64(_ d: Data) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in d {
            h ^= UInt64(b)
            h = h &* 0x0000_0100_0000_01b3
        }
        return h
    }

    /// `_$!<Mobile>!$_` -> `Mobile`; custom labels unchanged.
    public static func cleanLabel(_ label: String?) -> String {
        guard let l = label else { return "" }
        if l.hasPrefix("_$!<"), l.hasSuffix(">!$_"), l.count >= 8 {
            return String(l.dropFirst(4).dropLast(4))
        }
        return l
    }

    /// `YYYY-MM-DD`, or `--MM-DD` when the year is not set.
    public static func birthday(year: Int?, month: Int?, day: Int?) -> String {
        guard let m = month, let d = day, (1...12).contains(m), (1...31).contains(d) else { return "" }
        let md = String(format: "%02d-%02d", m, d)
        if let y = year, y > 0, y < 10000 { return String(format: "%04d-", y) + md }
        return "--" + md
    }
}

/// What the PC already has.
public struct ContactsToken: Equatable, Sendable {
    public var epoch: String?
    public var gen: UInt64
    public init(epoch: String?, gen: UInt64) { self.epoch = epoch; self.gen = gen }

    /// From a `hello` or `photos` payload `{v, e, g}`.
    public init(json: Data) {
        let o = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
        epoch = o["e"] as? String
        gen = (o["g"] as? NSNumber)?.uint64Value ?? 0
    }

    public var json: [String: Any] { ["e": epoch ?? NSNull(), "g": gen] }
}

/// Cuts the channel's byte chunks into frames.
public struct ContactsFrameReader {
    private var buf = Data()
    public init() {}

    public mutating func push(_ d: Data) { buf.append(d) }

    /// The next whole frame, or nil when more bytes are needed. Throws on an oversized frame.
    public mutating func next() throws -> (type: UInt8, flags: UInt8, payload: Data)? {
        guard buf.count >= ContactsWire.headerLength else { return nil }
        let b = [UInt8](buf.prefix(ContactsWire.headerLength))
        let n = Int(b[2]) << 24 | Int(b[3]) << 16 | Int(b[4]) << 8 | Int(b[5])
        guard n <= ContactsWire.maxPayload else { throw ContactsWireError.tooLarge(n) }
        guard buf.count >= ContactsWire.headerLength + n else { return nil }
        let start = buf.startIndex + ContactsWire.headerLength
        let payload = Data(buf[start..<start + n])
        buf = Data(buf[(start + n)...])
        return (b[0], b[1], payload)
    }
}

public enum ContactsWireError: Error {
    case tooLarge(Int)
}
