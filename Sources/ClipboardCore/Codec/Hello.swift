import Foundation

public struct Hello: Sendable, Equatable {
    public static let size = 36
    public static let rolePhone: UInt8 = 1
    public static let rolePC: UInt8 = 2
    /// bit0: full fidelity.
    public static let featureFullFidelity: UInt16 = 0x0001
    /// bit1: Windows format entries understood.
    public static let featureWindowsEntries: UInt16 = 0x0002
    /// bit2, STATUS only: ask the PC to hold this connection; a PC that agrees lists `capabilityHold`.
    public static let featureHold: UInt16 = 0x0004
    public static let allFeatures: UInt16 = 0x0003
    public static let zeroHash = Data(count: 32)

    public var intent: Intent
    public var role: UInt8
    public var features: UInt16
    public var tokenHash: Data

    public init(intent: Intent, role: UInt8 = Hello.rolePhone, features: UInt16 = Hello.allFeatures,
                tokenHash: Data = Hello.zeroHash) {
        self.intent = intent; self.role = role; self.features = features
        self.tokenHash = tokenHash.count == 32 ? tokenHash : Hello.zeroHash
    }

    /// SHA-256 of the UTF-8 token, or 32 zero bytes for nil or empty.
    public static func hash(token: String?) -> Data {
        guard let token, !token.isEmpty else { return zeroHash }
        return lastHash.withLock { last in
            if let v = last, v.token == token { return v.hash }
            let h = SHA256.hash(Data(token.utf8))
            last = (token, h)
            return h
        }
    }

    /// The token rarely changes, so its hash is kept between transfers.
    private static let lastHash = HashMemo()

    private final class HashMemo: @unchecked Sendable {
        private let lock = NSLock()
        private var value: (token: String, hash: Data)?
        func withLock<T>(_ body: (inout (token: String, hash: Data)?) -> T) -> T {
            lock.lock(); defer { lock.unlock() }
            return body(&value)
        }
    }

    public var isUnpaired: Bool { tokenHash == Hello.zeroHash }

    public func encode() -> Data {
        var w = ByteWriter(capacity: Hello.size)
        w.u8(intent.rawValue); w.u8(role); w.u16(features); w.bytes(tokenHash)
        return w.data
    }

    /// Strict decode: exactly 36 bytes, intent 1..3, role 1..2. Errors are BAD_FRAME.
    public init(decoding data: Data) throws(ProtocolError) {
        let bad = ProtocolError(.badFrame, "bad HELLO")
        guard data.count == Hello.size else { throw bad }
        var r = ByteReader(data, shortError: bad)
        guard let intent = Intent(rawValue: try r.u8()) else { throw bad }
        let role = try r.u8()
        guard role == Hello.rolePhone || role == Hello.rolePC else { throw bad }
        // unknown feature bits are tolerated (as in the C# codec) so newer peers can add features
        let features = try r.u16()
        self.intent = intent; self.role = role; self.features = features
        self.tokenHash = Data(try r.take(32))
    }
}
