import Foundation

public enum UTI {
    public static let plainText = "public.utf8-plain-text"
    public static let url = "public.url"
    public static let html = "public.html"
    public static let rtf = "public.rtf"
    public static let png = "public.png"
    public static let jpeg = "public.jpeg"
    public static let data = "public.data"
    public static let windowsPrefix = "com.clipbridge.win."
}

public enum Limits {
    public static let maxPayload: UInt64 = 64 * 1024 * 1024
    public static let maxRepresentations = 512
    public static let maxRepresentationsPerSession = 1024
    public static let maxItems = 64
    public static let maxSession: UInt64 = 256 * 1024 * 1024
    public static let maxUTI = 1024
    public static let maxName = 255
    public static let maxErrorMessage = 512
    public static let maxStatusReply = 4096
}

public enum BridgeMode: String, Sendable, Codable { case wired, wireless }

public struct ClipRepresentation: Sendable, Equatable {
    public var uti: String
    /// Non-nil means the item is a file.
    public var name: String?
    public var data: Data
    /// Encoded Windows format descriptor; empty for native reps.
    public var desc: Data
    public var derived: Bool

    public init(uti: String, name: String? = nil, data: Data, desc: Data = Data(), derived: Bool = false) {
        self.uti = uti
        self.name = (name?.isEmpty ?? true) ? nil : name
        self.data = data
        self.desc = desc
        self.derived = derived
    }

    public var isWindowsEntry: Bool { uti.hasPrefix(UTI.windowsPrefix) }
}

/// One clipboard item: representations, most faithful first.
public struct ClipItem: Sendable, Equatable {
    public var representations: [ClipRepresentation]
    public init(_ representations: [ClipRepresentation]) { self.representations = representations }
    public func first(_ uti: String) -> ClipRepresentation? { representations.first { $0.uti == uti } }
}

public enum ErrorCode: UInt16, Sendable {
    case badMagic = 1, badVersion = 2, badFrame = 3, tooLarge = 4, timeout = 5, auth = 6
    case unsupported = 7, empty = 8, busy = 9, sequence = 10, internalError = 99
}

/// A protocol violation. `code == nil` means the stream ended mid-frame (TRUNCATED).
public struct ProtocolError: Error, Sendable, Equatable {
    public var code: ErrorCode?
    public var message: String
    public init(_ code: ErrorCode?, _ message: String) { self.code = code; self.message = message }
    public var isTruncated: Bool { code == nil }
}

public enum Intent: UInt8, Sendable { case send = 1, receive = 2, status = 3 }
