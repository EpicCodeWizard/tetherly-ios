import Foundation

public enum FrameType: UInt8, Sendable, CaseIterable {
    case item = 1, end = 2, ack = 3, error = 4, hello = 5, statusRequest = 6, statusReply = 7, bundleManifest = 8
}

/// Only valid on ITEM.
public struct FrameFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let last = FrameFlags(rawValue: 0x01)
    public static let derived = FrameFlags(rawValue: 0x02)
    static let known: FrameFlags = [.last, .derived]
}

/// Defaults are the protocol limits.
public struct FrameLimits: Sendable, Equatable {
    public var maxPayload: UInt64 = Limits.maxPayload
    public var maxSession: UInt64 = Limits.maxSession
    public var maxItems: Int = Limits.maxItems
    public var maxRepresentationsPerItem: Int = Limits.maxRepresentations
    public var maxRepresentationsPerSession: Int = Limits.maxRepresentationsPerSession

    public init() {}

    public static let standard = FrameLimits()

    public var maxManifestBytes: UInt64 {
        16 + UInt64(maxRepresentationsPerSession) * UInt64(16 + Limits.maxUTI + Limits.maxName)
    }
}

public struct Frame: Sendable, Equatable {
    public var type: FrameType
    public var flags: FrameFlags
    public var index: UInt16
    public var count: UInt16
    public var uti: String
    public var name: String?
    public var desc: Data
    public var payload: Data

    public init(type: FrameType, flags: FrameFlags = [], index: UInt16 = 0, count: UInt16 = 0, uti: String = "",
                name: String? = nil, desc: Data = Data(), payload: Data = Data()) {
        self.type = type; self.flags = flags; self.index = index; self.count = count; self.uti = uti
        self.name = (name?.isEmpty ?? true) ? nil : name
        self.desc = desc; self.payload = payload
    }

    public static func item(_ rep: ClipRepresentation, index: UInt16, count: UInt16, last: Bool) -> Frame {
        var flags: FrameFlags = []
        if last { flags.insert(.last) }
        if rep.derived { flags.insert(.derived) }
        return Frame(type: .item, flags: flags, index: index, count: count, uti: rep.uti, name: rep.name,
                     desc: rep.desc, payload: rep.data)
    }

    public static func end(count: UInt16) -> Frame { Frame(type: .end, count: count) }
    public static let ack = Frame(type: .ack)
    public static let statusRequest = Frame(type: .statusRequest)
    public static func hello(_ h: Hello) -> Frame { Frame(type: .hello, payload: h.encode()) }
    public static func manifest(_ m: BundleManifest) -> Frame { Frame(type: .bundleManifest, payload: m.encode()) }
    public static func statusReply(_ json: Data) -> Frame { Frame(type: .statusReply, payload: json) }

    /// ERROR frame; the message is cut to 512 bytes on a UTF-8 boundary.
    public static func error(_ code: ErrorCode, _ message: String) -> Frame {
        error(rawCode: code.rawValue, message)
    }

    public static func error(rawCode: UInt16, _ message: String) -> Frame {
        var w = ByteWriter()
        w.u16(rawCode)
        var bytes = Array(message.utf8)
        if bytes.count > Limits.maxErrorMessage {
            var end = Limits.maxErrorMessage
            while end > 0 && bytes[end] & 0xC0 == 0x80 { end -= 1 }
            bytes = Array(bytes[0..<end])
        }
        w.bytes(bytes)
        return Frame(type: .error, payload: w.data)
    }

    public var errorInfo: (code: UInt16, message: String)? {
        guard type == .error, payload.count >= 2 else { return nil }
        let b = [UInt8](payload)
        return (BigEndian.u16(b, 0), String(decoding: b[2...], as: UTF8.self))
    }

    public var representation: ClipRepresentation {
        ClipRepresentation(uti: uti, name: name, data: payload, desc: desc, derived: flags.contains(.derived))
    }
}
