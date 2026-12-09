import Foundation

// TetherFS wire protocol, shared with the Windows host. Little-endian, u32-length strings,
// FILETIME times, 16-byte header ("TFS1", version, type, flags, payloadLen) then payload.
// tests/vectors/tetherfs_vectors.json pins the bytes.

public enum TFSMsgType: UInt16, Sendable {
    case reqEnumerate = 0x0001
    case reqStat = 0x0002
    case reqRead = 0x0003
    case reqEnumerateTree = 0x0004
    case reqDeviceInfo = 0x0005
    case reqCreate = 0x0006
    case reqWrite = 0x0007
    case reqTruncate = 0x0008
    case reqDelete = 0x0009
    case reqRename = 0x000A
    case reqSetAttr = 0x000B
    case reqIcon = 0x000C
    /// Cable only: how the PC can also reach this phone over Wi-Fi.
    case reqLinkInfo = 0x000D
    /// Long poll for changes. An app without it drops the connection and the PC keeps its 10 s refresh.
    case reqWatch = 0x000E
    case respEnumerate = 0x0081
    case respStat = 0x0082
    case respRead = 0x0083
    case respTreeChunk = 0x0084
    case respTreeEnd = 0x0085
    case respDeviceInfo = 0x0086
    case respWrite = 0x0087
    case respIcon = 0x0088
    case respLinkInfo = 0x0089
    case respWatch = 0x008A
    case respError = 0x00FF
}

public enum TFSWatchWire {
    /// Capability bit: changes are pushed.
    public static let capPush: UInt32 = 0x01
    /// More changed than listed; the PC re-lists every watched folder.
    public static let flagOverflow: UInt32 = 0x01
    public static let maxPaths = 512
    public static let maxWaitMs: UInt32 = 5000
    public static let kindFolder: UInt8 = 0
    public static let kindFile: UInt8 = 1
    public static let kindGone: UInt8 = 2
}

public enum TFSTreeFlags {
    /// Children were capped; the host keeps that directory on demand.
    public static let partial: UInt8 = 0x01
}

public enum TFSCreateFlags {
    public static let directory: UInt8 = 0x01
}

public enum TFSSetAttrFlags {
    public static let makeReadOnly: UInt8 = 0x01
    public static let makeWritable: UInt8 = 0x02
}

/// Mirrors the app's IconKind; the Windows side maps it to a bundled .ico.
public enum TFSIcon: UInt32, Sendable {
    case generic = 0, folder = 1, image = 2, video = 3, audio = 4, pdf = 5, text = 6, code = 7
    case archive = 8, word = 9, excel = 10, powerpoint = 11, font = 12, executable = 13, disk = 14
    case web = 15, data = 16, system = 17, contact = 18, calendar = 19, reminder = 20, clipboard = 21
    case libraries = 22, locations = 23, photos = 24, music = 25, contacts = 26, calendars = 27
    case device = 28, drive = 29, home = 30, link = 31, gallery = 32
}

public struct TFSDeviceInfo: Sendable, Equatable {
    public var name: String
    public var totalCapacity: UInt64
    public var freeCapacity: UInt64
    public init(name: String, totalCapacity: UInt64, freeCapacity: UInt64) {
        self.name = name
        self.totalCapacity = totalCapacity
        self.freeCapacity = freeCapacity
    }
    public static let empty = TFSDeviceInfo(name: "", totalCapacity: 0, freeCapacity: 0)
}

public enum TFSStatus: UInt32, Sendable {
    case ok = 0
    case notFound = 1
    case accessDenied = 2
    case notConnected = 3
    case io = 4
}

public struct TFSEntry: Equatable, Sendable {
    public var name: String
    public var isDir: Bool
    public var isSymlink: Bool
    public var readOnly: Bool
    public var hidden: Bool
    public var symlinkTarget: String
    public var size: UInt64
    public var created: UInt64
    public var modified: UInt64
    public var accessed: UInt64
    public var changed: UInt64

    public init(name: String, isDir: Bool = false, isSymlink: Bool = false, readOnly: Bool = false,
                hidden: Bool = false, symlinkTarget: String = "", size: UInt64 = 0,
                created: UInt64 = 0, modified: UInt64 = 0, accessed: UInt64 = 0, changed: UInt64 = 0) {
        self.name = name
        self.isDir = isDir
        self.isSymlink = isSymlink
        self.readOnly = readOnly
        self.hidden = hidden
        self.symlinkTarget = symlinkTarget
        self.size = size
        self.created = created
        self.modified = modified
        self.accessed = accessed
        self.changed = changed
    }

    /// bit0 isDir, bit1 isSymlink, bit2 readOnly, bit3 hidden (bits 4..7 reserved, 0).
    public var flags: UInt8 {
        (isDir ? 1 : 0) | (isSymlink ? 2 : 0) | (readOnly ? 4 : 0) | (hidden ? 8 : 0)
    }

    init(flags: UInt8, name: String, symlinkTarget: String, size: UInt64,
         created: UInt64, modified: UInt64, accessed: UInt64, changed: UInt64) {
        self.init(name: name, isDir: flags & 1 != 0, isSymlink: flags & 2 != 0,
                  readOnly: flags & 4 != 0, hidden: flags & 8 != 0, symlinkTarget: symlinkTarget,
                  size: size, created: created, modified: modified, accessed: accessed, changed: changed)
    }

    public static let zero = TFSEntry(name: "")
}

public struct TFSHeader: Equatable, Sendable {
    public var type: TFSMsgType
    public var payloadLen: UInt32
}

public enum TFSTime {
    public static let ticksPerSecond: UInt64 = 10_000_000
    public static let epochDeltaSeconds: Int64 = 11_644_473_600

    /// Exact integer conversion; pre-1601 values clamp to 0.
    public static func ticks(unixSeconds: Int64, nanoseconds: Int64) -> UInt64 {
        let secs = unixSeconds + epochDeltaSeconds
        if secs < 0 { return 0 }
        return UInt64(secs) * ticksPerSecond + UInt64(max(0, nanoseconds) / 100)
    }

    public static func ticks(from date: Date) -> UInt64 {
        let secs = date.timeIntervalSince1970
        let whole = secs.rounded(.down)
        let nsec = Int64(((secs - whole) * 1_000_000_000).rounded())
        return ticks(unixSeconds: Int64(whole), nanoseconds: nsec)
    }

    public static func date(fromTicks ticks: UInt64) -> Date {
        let whole = Int64(ticks / ticksPerSecond) - epochDeltaSeconds
        let frac = Double(ticks % ticksPerSecond) / Double(ticksPerSecond)
        return Date(timeIntervalSince1970: Double(whole) + frac)
    }
}

struct TFSWriter {
    var bytes: [UInt8] = []
    mutating func u8(_ v: UInt8) { bytes.append(v) }
    // one append per integer; a listing writes about 60 per entry
    mutating func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { bytes.append(contentsOf: $0) } }
    mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { bytes.append(contentsOf: $0) } }
    mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { bytes.append(contentsOf: $0) } }
    mutating func string(_ s: String) {
        var s = s
        s.withUTF8 { d in
            u32(UInt32(d.count))
            bytes.append(contentsOf: d)
        }
    }
    mutating func entry(_ e: TFSEntry) {
        string(e.name)
        u8(e.flags)
        string(e.symlinkTarget)
        u64(e.size)
        u64(e.created)
        u64(e.modified)
        u64(e.accessed)
        u64(e.changed)
    }
}

struct TFSReader {
    let bytes: [UInt8]
    var i: Int
    init(_ b: [UInt8]) { bytes = b; i = 0 }
    var remaining: Int { bytes.count - i }

    mutating func u8() -> UInt8? {
        guard remaining >= 1 else { return nil }
        defer { i += 1 }
        return bytes[i]
    }
    mutating func u16() -> UInt16? {
        guard remaining >= 2 else { return nil }
        var v: UInt16 = 0
        for k in 0..<2 { v |= UInt16(bytes[i + k]) << (8 * k) }
        i += 2
        return v
    }
    mutating func u32() -> UInt32? {
        guard remaining >= 4 else { return nil }
        var v: UInt32 = 0
        for k in 0..<4 { v |= UInt32(bytes[i + k]) << (8 * k) }
        i += 4
        return v
    }
    mutating func u64() -> UInt64? {
        guard remaining >= 8 else { return nil }
        var v: UInt64 = 0
        for k in 0..<8 { v |= UInt64(bytes[i + k]) << (8 * UInt64(k)) }
        i += 8
        return v
    }
    mutating func string() -> String? {
        guard let n = u32() else { return nil }
        let c = Int(n)
        guard remaining >= c else { return nil }
        let s = String(decoding: bytes[i..<i + c], as: UTF8.self)
        i += c
        return s
    }
    mutating func entry() -> TFSEntry? {
        guard let name = string(), let flags = u8(), let target = string(),
              let size = u64(), let created = u64(), let modified = u64(),
              let accessed = u64(), let changed = u64() else { return nil }
        return TFSEntry(flags: flags, name: name, symlinkTarget: target, size: size,
                        created: created, modified: modified, accessed: accessed, changed: changed)
    }
    mutating func take(_ n: Int) -> [UInt8]? {
        guard n >= 0, remaining >= n else { return nil }
        defer { i += n }
        return Array(bytes[i..<(i + n)])
    }
    mutating func rest() -> [UInt8] {
        let r = Array(bytes[i...])
        i = bytes.count
        return r
    }
}

public enum TetherFSProtocol {
    public static let magic: [UInt8] = [0x54, 0x46, 0x53, 0x31]   // "TFS1"
    public static let version: UInt16 = 1
    public static let headerSize = 16

    static func frame(_ type: TFSMsgType, _ payload: [UInt8]) -> [UInt8] {
        var w = TFSWriter()
        w.bytes.reserveCapacity(headerSize + payload.count)
        w.bytes.append(contentsOf: magic)
        w.u16(version)
        w.u16(type.rawValue)
        w.u32(0)                       // flags, reserved
        w.u32(UInt32(payload.count))
        w.bytes.append(contentsOf: payload)
        return w.bytes
    }


    public static func encodeEnumerateRequest(path: String) -> [UInt8] {
        var w = TFSWriter(); w.string(path); return frame(.reqEnumerate, w.bytes)
    }

    public static func encodeStatRequest(path: String) -> [UInt8] {
        var w = TFSWriter(); w.string(path); return frame(.reqStat, w.bytes)
    }

    public static func encodeReadRequest(path: String, offset: UInt64, length: UInt32) -> [UInt8] {
        var w = TFSWriter(); w.string(path); w.u64(offset); w.u32(length); return frame(.reqRead, w.bytes)
    }

    public static func encodeEnumerateTreeRequest(rootPath: String) -> [UInt8] {
        var w = TFSWriter(); w.string(rootPath); return frame(.reqEnumerateTree, w.bytes)
    }

    public static func encodeDeviceInfoRequest() -> [UInt8] { frame(.reqDeviceInfo, []) }

    public static func encodeLinkInfoRequest() -> [UInt8] { frame(.reqLinkInfo, []) }

    /// status u32, flags u8 (TFSLinkInfo flags), port u16, secret (u32 length + bytes),
    /// address count u32, then each address as a string.
    public static func encodeLinkInfoResponse(status: TFSStatus, info: TFSLinkInfo?) -> [UInt8] {
        var w = TFSWriter()
        w.u32(status.rawValue)
        let i = status == .ok ? info : nil
        w.u8(i?.flags ?? 0)
        w.u16(i?.port ?? 0)
        let secret = i?.secret ?? []
        w.u32(UInt32(secret.count))
        w.bytes.append(contentsOf: secret)
        let addrs = i?.addresses ?? []
        w.u32(UInt32(addrs.count))
        for a in addrs { w.string(a) }
        return frame(.respLinkInfo, w.bytes)
    }

    public static func decodeLinkInfoResponse(_ payload: [UInt8]) -> (status: TFSStatus, info: TFSLinkInfo)? {
        var r = TFSReader(payload)
        guard let s = r.u32(), let status = TFSStatus(rawValue: s), let flags = r.u8(), let port = r.u16(),
              let n = r.u32(), let secret = r.take(Int(n)), let count = r.u32() else { return nil }
        var addrs: [String] = []
        for _ in 0..<min(count, 64) { guard let a = r.string() else { return nil }; addrs.append(a) }
        return (status, TFSLinkInfo(flags: flags, port: port, secret: secret, addresses: addrs))
    }

    public static func encodeDeviceInfoResponse(status: TFSStatus, info: TFSDeviceInfo) -> [UInt8] {
        var w = TFSWriter()
        w.u32(status.rawValue)
        let i = status == .ok ? info : .empty
        w.string(i.name)
        w.u64(i.totalCapacity)
        w.u64(i.freeCapacity)
        return frame(.respDeviceInfo, w.bytes)
    }


    public static func encodeCreateRequest(path: String, directory: Bool) -> [UInt8] {
        var w = TFSWriter(); w.string(path); w.u8(directory ? TFSCreateFlags.directory : 0); return frame(.reqCreate, w.bytes)
    }

    public static func encodeWriteRequest(path: String, offset: UInt64, data: [UInt8]) -> [UInt8] {
        var w = TFSWriter(); w.string(path); w.u64(offset); w.u32(UInt32(data.count)); w.bytes.append(contentsOf: data); return frame(.reqWrite, w.bytes)
    }

    public static func encodeTruncateRequest(path: String, size: UInt64) -> [UInt8] {
        var w = TFSWriter(); w.string(path); w.u64(size); return frame(.reqTruncate, w.bytes)
    }

    public static func encodeDeleteRequest(path: String) -> [UInt8] {
        var w = TFSWriter(); w.string(path); return frame(.reqDelete, w.bytes)
    }

    public static func encodeRenameRequest(from: String, to: String) -> [UInt8] {
        var w = TFSWriter(); w.string(from); w.string(to); return frame(.reqRename, w.bytes)
    }

    public static func encodeSetAttrRequest(path: String, modified: UInt64, flags: UInt8) -> [UInt8] {
        var w = TFSWriter(); w.string(path); w.u64(modified); w.u8(flags); return frame(.reqSetAttr, w.bytes)
    }

    /// Shared by every write op: `value` is bytes written (Write), the new size (Truncate), else 0.
    public static func encodeWriteResponse(status: TFSStatus, value: UInt64) -> [UInt8] {
        var w = TFSWriter(); w.u32(status.rawValue); w.u64(value); return frame(.respWrite, w.bytes)
    }


    public static func encodeIconRequest(path: String) -> [UInt8] {
        var w = TFSWriter(); w.string(path); return frame(.reqIcon, w.bytes)
    }

    /// Empty `png` means use the icon class.
    public static func encodeIconResponse(status: TFSStatus, icon: TFSIcon, png: [UInt8]) -> [UInt8] {
        var w = TFSWriter()
        w.u32(status.rawValue)
        w.u32(icon.rawValue)
        let p = status == .ok ? png : []
        w.u32(UInt32(p.count))
        w.bytes.append(contentsOf: p)
        return frame(.respIcon, w.bytes)
    }

    public static func encodeTreeChunk(dirPath: String, chunkFlags: UInt8, entries: [TFSEntry]) -> [UInt8] {
        var w = TFSWriter()
        w.bytes.reserveCapacity(64 + entries.count * 80)
        w.string(dirPath)
        w.u8(chunkFlags)
        w.u32(UInt32(entries.count))
        for e in entries { w.entry(e) }
        return frame(.respTreeChunk, w.bytes)
    }

    public static func encodeTreeEnd(status: TFSStatus, endFlags: UInt8) -> [UInt8] {
        var w = TFSWriter(); w.u32(status.rawValue); w.u8(endFlags); return frame(.respTreeEnd, w.bytes)
    }

    public static func encodeEnumerateResponse(status: TFSStatus, entries: [TFSEntry]) -> [UInt8] {
        var w = TFSWriter()
        w.bytes.reserveCapacity(64 + entries.count * 80)
        w.u32(status.rawValue)
        let es = status == .ok ? entries : []   // no entries when status is not Ok
        w.u32(UInt32(es.count))
        for e in es { w.entry(e) }
        return frame(.respEnumerate, w.bytes)
    }

    public static func encodeStatResponse(status: TFSStatus, entry: TFSEntry?) -> [UInt8] {
        var w = TFSWriter()
        w.u32(status.rawValue)
        w.entry(status == .ok ? (entry ?? .zero) : .zero)   // a zeroed Entry when status is not Ok
        return frame(.respStat, w.bytes)
    }

    public static func encodeReadResponse(status: TFSStatus, data: [UInt8]) -> [UInt8] {
        // hot path: one allocation, one copy of the data
        let d = status == .ok ? data : []
        var w = TFSWriter()
        w.bytes.reserveCapacity(headerSize + 8 + d.count)
        w.bytes.append(contentsOf: magic)
        w.u16(version)
        w.u16(TFSMsgType.respRead.rawValue)
        w.u32(0)
        w.u32(UInt32(8 + d.count))
        w.u32(status.rawValue)
        w.u32(UInt32(d.count))
        w.bytes.append(contentsOf: d)
        return w.bytes
    }

    public static func encodeErrorResponse(status: TFSStatus) -> [UInt8] {
        var w = TFSWriter(); w.u32(status.rawValue); return frame(.respError, w.bytes)
    }


    public static func decodeHeader(_ bytes: [UInt8]) -> TFSHeader? {
        guard bytes.count >= headerSize else { return nil }
        guard bytes[0] == magic[0], bytes[1] == magic[1], bytes[2] == magic[2], bytes[3] == magic[3] else { return nil }
        let ver = UInt16(bytes[4]) | UInt16(bytes[5]) << 8
        guard ver == version else { return nil }
        guard let type = TFSMsgType(rawValue: UInt16(bytes[6]) | UInt16(bytes[7]) << 8) else { return nil }
        let payloadLen = UInt32(bytes[12]) | UInt32(bytes[13]) << 8
            | UInt32(bytes[14]) << 16 | UInt32(bytes[15]) << 24
        return TFSHeader(type: type, payloadLen: payloadLen)
    }

    public static func decodeMessage(_ bytes: [UInt8]) -> (header: TFSHeader, payload: [UInt8])? {
        guard let header = decodeHeader(bytes) else { return nil }
        let end = headerSize + Int(header.payloadLen)
        guard bytes.count >= end else { return nil }
        return (header, Array(bytes[headerSize..<end]))
    }

    public static func decodeEnumerateRequest(_ payload: [UInt8]) -> String? {
        var r = TFSReader(payload); return r.string()
    }

    public static func decodeStatRequest(_ payload: [UInt8]) -> String? {
        var r = TFSReader(payload); return r.string()
    }

    public static func decodeReadRequest(_ payload: [UInt8]) -> (path: String, offset: UInt64, length: UInt32)? {
        var r = TFSReader(payload)
        guard let p = r.string(), let o = r.u64(), let l = r.u32() else { return nil }
        return (p, o, l)
    }

    public static func decodeEnumerateTreeRequest(_ payload: [UInt8]) -> String? {
        var r = TFSReader(payload); return r.string()
    }

    public static func decodeDeviceInfoResponse(_ payload: [UInt8]) -> (status: TFSStatus, info: TFSDeviceInfo)? {
        var r = TFSReader(payload)
        guard let s = r.u32(), let status = TFSStatus(rawValue: s),
              let name = r.string(), let total = r.u64(), let free = r.u64() else { return nil }
        return (status, TFSDeviceInfo(name: name, totalCapacity: total, freeCapacity: free))
    }

    public static func decodeCreateRequest(_ payload: [UInt8]) -> (path: String, directory: Bool)? {
        var r = TFSReader(payload)
        guard let path = r.string(), let f = r.u8() else { return nil }
        return (path, f & TFSCreateFlags.directory != 0)
    }

    public static func decodeWriteRequest(_ payload: [UInt8]) -> (path: String, offset: UInt64, data: [UInt8])? {
        var r = TFSReader(payload)
        guard let path = r.string(), let o = r.u64(), let len = r.u32() else { return nil }
        guard let data = r.take(Int(len)) else { return nil }
        return (path, o, data)
    }

    public static func decodeTruncateRequest(_ payload: [UInt8]) -> (path: String, size: UInt64)? {
        var r = TFSReader(payload)
        guard let path = r.string(), let s = r.u64() else { return nil }
        return (path, s)
    }

    /// flags u32 (the PC's capabilities), waitMs u32, count u32, then count paths.
    public static func decodeWatchRequest(_ payload: [UInt8]) -> (flags: UInt32, waitMs: UInt32, paths: [String])? {
        var r = TFSReader(payload)
        guard let flags = r.u32(), let wait = r.u32(), let n = r.u32(), Int(n) <= TFSWatchWire.maxPaths else { return nil }
        var paths: [String] = []
        paths.reserveCapacity(Int(n))
        for _ in 0..<Int(n) {
            guard let p = r.string() else { return nil }
            paths.append(p)
        }
        return (flags, wait, paths)
    }

    public static func encodeWatchRequest(flags: UInt32, waitMs: UInt32, paths: [String]) -> [UInt8] {
        var w = TFSWriter()
        w.u32(flags)
        w.u32(waitMs)
        let list = Array(paths.prefix(TFSWatchWire.maxPaths))
        w.u32(UInt32(list.count))
        for p in list { w.string(p) }
        return frame(.reqWatch, w.bytes)
    }

    /// status u32, caps u32, flags u32, count u32, then count of (kind u8, path).
    public static func encodeWatchResponse(status: TFSStatus, caps: UInt32, flags: UInt32,
                                           changes: [(kind: UInt8, path: String)]) -> [UInt8] {
        var w = TFSWriter()
        w.u32(status.rawValue)
        w.u32(caps)
        w.u32(flags)
        let list = Array(changes.prefix(TFSWatchWire.maxPaths))
        w.u32(UInt32(list.count))
        for c in list {
            w.u8(c.kind)
            w.string(c.path)
        }
        return frame(.respWatch, w.bytes)
    }

    public static func decodeDeleteRequest(_ payload: [UInt8]) -> String? {
        var r = TFSReader(payload); return r.string()
    }

    public static func decodeRenameRequest(_ payload: [UInt8]) -> (from: String, to: String)? {
        var r = TFSReader(payload)
        guard let a = r.string(), let b = r.string() else { return nil }
        return (a, b)
    }

    public static func decodeSetAttrRequest(_ payload: [UInt8]) -> (path: String, modified: UInt64, flags: UInt8)? {
        var r = TFSReader(payload)
        guard let path = r.string(), let m = r.u64(), let f = r.u8() else { return nil }
        return (path, m, f)
    }

    public static func decodeWriteResponse(_ payload: [UInt8]) -> (status: TFSStatus, value: UInt64)? {
        var r = TFSReader(payload)
        guard let s = r.u32(), let status = TFSStatus(rawValue: s), let v = r.u64() else { return nil }
        return (status, v)
    }

    public static func decodeIconRequest(_ payload: [UInt8]) -> String? {
        var r = TFSReader(payload); return r.string()
    }

    public static func decodeIconResponse(_ payload: [UInt8]) -> (status: TFSStatus, icon: TFSIcon, png: [UInt8])? {
        var r = TFSReader(payload)
        guard let s = r.u32(), let status = TFSStatus(rawValue: s),
              let k = r.u32(), let icon = TFSIcon(rawValue: k), let len = r.u32() else { return nil }
        guard r.remaining >= Int(len) else { return nil }
        return (status, icon, Array(r.rest().prefix(Int(len))))
    }

    public static func decodeTreeChunk(_ payload: [UInt8]) -> (dirPath: String, chunkFlags: UInt8, entries: [TFSEntry])? {
        var r = TFSReader(payload)
        guard let dir = r.string(), let flags = r.u8(), let count = r.u32() else { return nil }
        var entries: [TFSEntry] = []
        for _ in 0..<count {
            guard let e = r.entry() else { return nil }
            entries.append(e)
        }
        return (dir, flags, entries)
    }

    public static func decodeTreeEnd(_ payload: [UInt8]) -> (status: TFSStatus, endFlags: UInt8)? {
        var r = TFSReader(payload)
        guard let s = r.u32(), let status = TFSStatus(rawValue: s), let flags = r.u8() else { return nil }
        return (status, flags)
    }

    public static func decodeEnumerateResponse(_ payload: [UInt8]) -> (status: TFSStatus, entries: [TFSEntry])? {
        var r = TFSReader(payload)
        guard let s = r.u32(), let status = TFSStatus(rawValue: s), let count = r.u32() else { return nil }
        var entries: [TFSEntry] = []
        for _ in 0..<count {
            guard let e = r.entry() else { return nil }
            entries.append(e)
        }
        return (status, entries)
    }

    public static func decodeStatResponse(_ payload: [UInt8]) -> (status: TFSStatus, entry: TFSEntry)? {
        var r = TFSReader(payload)
        guard let s = r.u32(), let status = TFSStatus(rawValue: s), let e = r.entry() else { return nil }
        return (status, e)
    }

    public static func decodeReadResponse(_ payload: [UInt8]) -> (status: TFSStatus, data: [UInt8])? {
        var r = TFSReader(payload)
        guard let s = r.u32(), let status = TFSStatus(rawValue: s), let len = r.u32() else { return nil }
        guard r.remaining >= Int(len) else { return nil }
        return (status, Array(r.rest().prefix(Int(len))))
    }

    public static func decodeErrorResponse(_ payload: [UInt8]) -> TFSStatus? {
        var r = TFSReader(payload)
        guard let s = r.u32() else { return nil }
        return TFSStatus(rawValue: s)
    }
}

extension TFSIcon {
    public static func from(_ kind: IconKind) -> TFSIcon {
        switch kind {
        case .folder: return .folder
        case .image: return .image
        case .video: return .video
        case .audio: return .audio
        case .pdf: return .pdf
        case .text: return .text
        case .code: return .code
        case .archive: return .archive
        case .word: return .word
        case .excel: return .excel
        case .powerpoint: return .powerpoint
        case .font: return .font
        case .executable: return .executable
        case .disk: return .disk
        case .web: return .web
        case .data: return .data
        case .system: return .system
        case .contact: return .contact
        case .calendar: return .calendar
        case .generic: return .generic
        case .link: return .link
        case .device: return .device
        case .drive: return .drive
        case .home: return .home
        case .gallery: return .gallery
        case .libraries: return .libraries
        case .libraryPhotos: return .photos
        case .libraryMusic: return .music
        case .libraryContacts: return .contacts
        case .libraryCalendars: return .calendars
        case .libraryReminders: return .reminder
        case .libraryClipboard: return .clipboard
        case .libraryDiagnostics: return .data
        }
    }
}

public struct TFSLinkInfo: Sendable, Equatable {
    public static let preferWireless: UInt8 = 0x01  // the user picked Wireless while wired
    public static let wirelessOn: UInt8 = 0x02      // the wireless listener is up
    public var flags: UInt8
    public var port: UInt16
    public var secret: [UInt8]  // given to the PC only over the cable
    public var addresses: [String]
    public init(flags: UInt8, port: UInt16, secret: [UInt8], addresses: [String]) {
        self.flags = flags; self.port = port; self.secret = secret; self.addresses = addresses
    }
}
