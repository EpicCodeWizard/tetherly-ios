import Foundation

public struct WinFormatDescriptor: Sendable, Equatable, Hashable {
    public enum Kind: UInt8, Sendable { case standard = 1, registered = 2, privateFormat = 3, gdiObject = 4, display = 5 }
    public enum Source: UInt8, Sendable { case win32 = 1, ole = 2 }
    /// Capture status; anything but `ok` carries an empty payload.
    public enum Status: UInt8, Sendable { case ok = 0, unavailable = 1, tooLarge = 2, timeout = 3 }
    public struct Flags: OptionSet, Sendable, Hashable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        public static let synthesized = Flags(rawValue: 0x01)
        public static let behavior = Flags(rawValue: 0x02)
        public static let historyFlag = Flags(rawValue: 0x04)
        static let known: Flags = [.synthesized, .behavior, .historyFlag]
    }

    public static let headerSize = 20
    public static let maxSize = 275
    public static let validTymed: Set<UInt32> = [1, 4, 8, 16, 32, 64]

    public var kind: Kind
    public var source: Source
    public var status: Status
    public var dflags: Flags
    public var formatID: UInt32
    public var tymed: UInt32
    public var aspect: UInt32
    public var lindex: Int32
    public var name: String

    public init(kind: Kind, source: Source = .win32, status: Status = .ok, dflags: Flags = [], formatID: UInt32,
                tymed: UInt32 = 1, aspect: UInt32 = 1, lindex: Int32 = -1, name: String = "") {
        self.kind = kind; self.source = source; self.status = status; self.dflags = dflags
        self.formatID = formatID; self.tymed = tymed; self.aspect = aspect; self.lindex = lindex; self.name = name
    }

    public func encode() -> Data {
        var w = ByteWriter(capacity: 20 + name.utf8.count)
        w.u8(kind.rawValue); w.u8(source.rawValue); w.u8(status.rawValue); w.u8(dflags.rawValue)
        w.u32(formatID); w.u32(tymed); w.u32(aspect); w.u32(UInt32(bitPattern: lindex))
        w.bytes(Array(name.utf8))
        return w.data
    }

    /// Strict decode: 20..275 bytes, known kind/source/status/flags, valid TYMED, UTF-8 name. Errors are BAD_FRAME.
    public init(decoding data: Data) throws(ProtocolError) {
        let bad = ProtocolError(.badFrame, "bad format descriptor")
        guard data.count >= Self.headerSize, data.count <= Self.maxSize else { throw bad }
        var r = ByteReader(data, shortError: bad)
        guard let kind = Kind(rawValue: try r.u8()), let source = Source(rawValue: try r.u8()),
              let status = Status(rawValue: try r.u8()) else { throw bad }
        let flags = Flags(rawValue: try r.u8())
        guard Flags.known.isSuperset(of: flags) else { throw bad }
        let fid = try r.u32(), tymed = try r.u32(), aspect = try r.u32(), lindex = Int32(bitPattern: try r.u32())
        guard Self.validTymed.contains(tymed) else { throw bad }
        guard let name = WireText.utf8(try r.take(r.remaining)), !name.utf8.contains(0) else { throw bad }
        if kind == .registered && name.isEmpty { throw bad }
        self.init(kind: kind, source: source, status: status, dflags: flags, formatID: fid, tymed: tymed,
                  aspect: aspect, lindex: lindex, name: name)
    }

    public var uti: String {
        var key: String
        switch kind {
        case .registered: key = "r." + Hex.lower(Array(name.utf8))
        case .standard: key = "s.\(formatID)"
        case .privateFormat: key = "p.\(formatID)"
        case .gdiObject: key = "g.\(formatID)"
        case .display: key = "d.\(formatID)"
        }
        if source == .ole { key += ".ole.a\(aspect).l\(lindex).t\(tymed)" }
        return UTI.windowsPrefix + key
    }
}
