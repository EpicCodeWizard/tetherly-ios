import Foundation

public struct BundleManifest: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public var index: UInt16
        public var derived: Bool
        /// Descriptor status byte, 0 for native reps.
        public var status: UInt8
        public var uti: String
        public var name: String?
        public var payloadLength: UInt64

        public init(index: UInt16, derived: Bool, status: UInt8, uti: String, name: String?, payloadLength: UInt64) {
            self.index = index; self.derived = derived; self.status = status; self.uti = uti
            self.name = (name?.isEmpty ?? true) ? nil : name
            self.payloadLength = payloadLength
        }

        public var isWindowsEntry: Bool { uti.hasPrefix(UTI.windowsPrefix) }
    }

    public struct Flags: OptionSet, Sendable, Hashable {
        public let rawValue: UInt16
        public init(rawValue: UInt16) { self.rawValue = rawValue }
        public static let needsForeground = Flags(rawValue: 0x0001)
        public static let hasWindowsEntries = Flags(rawValue: 0x0002)
        static let known: Flags = [.needsForeground, .hasWindowsEntries]
    }

    public static let headerSize = 16
    public static let empty = BundleManifest(itemCount: 0, reps: [], mflags: [])

    public var itemCount: Int
    public var reps: [Entry]
    public var mflags: Flags

    public init(itemCount: Int, reps: [Entry], mflags: Flags) {
        self.itemCount = itemCount; self.reps = reps; self.mflags = mflags
    }

    /// Items without reps are skipped.
    public init(items: [ClipItem]) {
        let items = BundleEncoder.normalized(items)
        var reps: [Entry] = []
        var flags: Flags = []
        for (i, item) in items.enumerated() {
            var native = 0
            for r in item.representations {
                if !r.isWindowsEntry { native += 1 }
                if !r.desc.isEmpty { flags.insert(.hasWindowsEntries) }
                reps.append(Entry(index: UInt16(truncatingIfNeeded: i), derived: r.derived,
                                  status: r.desc.count > 2 ? r.desc[r.desc.startIndex + 2] : 0,
                                  uti: r.uti, name: r.name, payloadLength: UInt64(r.data.count)))
            }
            if native >= 2 { flags.insert(.needsForeground) }
        }
        self.init(itemCount: items.count, reps: reps, mflags: flags)
    }

    public var needsForeground: Bool { mflags.contains(.needsForeground) }
    public var hasWindowsEntries: Bool { mflags.contains(.hasWindowsEntries) }
    public var totalBytes: UInt64 { reps.reduce(0) { $0 &+ $1.payloadLength } }
    public var isEmpty: Bool { itemCount == 0 }

    public func encode() -> Data {
        var w = ByteWriter(capacity: 16 + reps.count * 48)
        w.u16(UInt16(truncatingIfNeeded: itemCount)); w.u16(UInt16(truncatingIfNeeded: reps.count))
        w.u16(mflags.rawValue); w.u16(0); w.u64(totalBytes)
        for e in reps {
            let u = Array(e.uti.utf8), n = Array((e.name ?? "").utf8)
            w.u16(e.index); w.u8(e.derived ? FrameFlags.derived.rawValue : 0); w.u8(e.status)
            w.u16(UInt16(truncatingIfNeeded: u.count)); w.u16(UInt16(truncatingIfNeeded: n.count))
            w.u64(e.payloadLength); w.bytes(u); w.bytes(n)
        }
        return w.data
    }

    /// Layout errors are BAD_FRAME; a rep over the payload limit is TOO_LARGE.
    /// Index order and counts are session rules, checked by `BundleAssembler`.
    public init(decoding data: Data) throws(ProtocolError) {
        let bad = ProtocolError(.badFrame, "bad manifest")
        var r = ByteReader(data, shortError: bad)
        let itemCount = Int(try r.u16()), repCount = Int(try r.u16())
        let flags = Flags(rawValue: try r.u16())
        guard try r.u16() == 0, Flags.known.isSuperset(of: flags) else { throw bad }
        let total = try r.u64()
        var reps: [Entry] = []
        reps.reserveCapacity(min(repCount, 1024))
        var sum: UInt64 = 0
        for _ in 0..<repCount {
            let index = try r.u16(), rflags = try r.u8(), status = try r.u8()
            let ul = Int(try r.u16()), nl = Int(try r.u16())
            let plen = try r.u64()
            guard rflags & ~FrameFlags.derived.rawValue == 0, status <= 3,
                  ul >= 1, ul <= Limits.maxUTI, nl <= Limits.maxName else { throw bad }
            guard plen <= Limits.maxPayload else { throw ProtocolError(.tooLarge, "representation too large") }
            guard let uti = WireText.uti(try r.take(ul)), let name = WireText.name(try r.take(nl)) else { throw bad }
            sum += plen
            reps.append(Entry(index: index, derived: rflags != 0, status: status, uti: uti, name: name,
                              payloadLength: plen))
        }
        guard r.remaining == 0, sum == total else { throw bad }
        self.init(itemCount: itemCount, reps: reps, mflags: flags)
    }
}
