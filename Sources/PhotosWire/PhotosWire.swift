import Foundation

// The "photos" service's bytes inside a data link channel. The Rust crate `photos-windows`
// (tetherly's src-tauri/crates/photos/windows/src/wire.rs) is the other end.
//
// Frame: type u8, length u32 BE, payload. Type 1 is one JSON object, type 2 is raw bytes that
// belong to the JSON message before it (a thumbnail, or a chunk of the part being streamed).

public enum PhotosWire {
    public static let service = "photos"
    /// 2: `info`, `favorite`, `create_album`, album covers. Older PCs never send the new ops.
    public static let version = 2
    public static let json: UInt8 = 1
    public static let data: UInt8 = 2
    public static let headerSize = 5
    /// bigger is a broken peer; data chunks are 256 KiB at most
    public static let maxPayload = 4 << 20
    /// streamed data chunk size
    public static let chunk = 256 * 1024
    /// Bluetooth: small chunks keep a thumbnail from waiting behind a long one on the carrier
    public static let chunkLow = 16 * 1024

    public static func frame(_ type: UInt8, _ payload: Data) -> Data {
        var d = Data(capacity: headerSize + payload.count)
        d.append(type)
        var n = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &n) { d.append(contentsOf: $0) }
        d.append(payload)
        return d
    }

    public static func jsonFrame(_ obj: [String: Any]) -> Data {
        let body = (try? JSONSerialization.data(withJSONObject: obj, options: [])) ?? Data("{}".utf8)
        return frame(json, body)
    }
}

public enum PhotosWireError: Error, Equatable {
    case tooBig(Int)
    case badType(UInt8)
    case badJSON
}

/// One decoded frame.
public enum PhotosFrame {
    case message([String: Any])
    case bytes(Data)
}

/// Accumulates channel chunks and yields whole frames.
public struct PhotosFrameReader {
    private var buf = Data()

    public init() {}

    public mutating func push(_ chunk: Data) { buf.append(chunk) }

    /// The next whole frame, nil when more bytes are needed.
    public mutating func next() throws -> PhotosFrame? {
        guard buf.count >= PhotosWire.headerSize else { return nil }
        let s = buf.startIndex
        let type = buf[s]
        let len = Int(buf[s + 1]) << 24 | Int(buf[s + 2]) << 16 | Int(buf[s + 3]) << 8 | Int(buf[s + 4])
        guard len <= PhotosWire.maxPayload else { throw PhotosWireError.tooBig(len) }
        guard buf.count >= PhotosWire.headerSize + len else { return nil }
        let payload = buf.subdata(in: (s + PhotosWire.headerSize)..<(s + PhotosWire.headerSize + len))
        buf.removeSubrange(s..<(s + PhotosWire.headerSize + len))
        // keep indices at zero so the next header read stays cheap
        if buf.isEmpty { buf = Data() }
        switch type {
        case PhotosWire.json:
            guard let obj = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else { throw PhotosWireError.badJSON }
            return .message(obj)
        case PhotosWire.data:
            return .bytes(payload)
        default:
            throw PhotosWireError.badType(type)
        }
    }
}

/// Thumbnail sizes the PC asks for (long edge, pixels); anything else snaps to the next one up.
public enum ThumbSize {
    public static let all = [128, 256, 512, 1024]
    /// on Bluetooth
    public static let lowCap = 256

    public static func snap(_ px: Int, low: Bool) -> Int {
        let s = all.first { $0 >= px } ?? all[all.count - 1]
        return low ? min(s, lowCap) : s
    }
}

/// Thumbnail work in the order the PC needs it: visible before prefetch, newest request first
/// within a tier (the user scrolled there last). Pure, so it is tested on the host.
public struct ThumbQueue<T> {
    public enum Tier: Int { case visible = 0, prefetch = 1 }
    private var tiers: [[(rid: Int, item: T)]] = [[], []]

    public init() {}

    public var count: Int { tiers[0].count + tiers[1].count }

    public mutating func push(_ rid: Int, _ item: T, tier: Tier) { tiers[tier.rawValue].append((rid, item)) }

    /// Returns the cancelled item when it was still queued.
    @discardableResult
    public mutating func cancel(_ rid: Int) -> T? {
        for t in 0..<tiers.count {
            if let i = tiers[t].firstIndex(where: { $0.rid == rid }) { return tiers[t].remove(at: i).item }
        }
        return nil
    }

    public mutating func pop() -> (rid: Int, item: T)? {
        for t in 0..<tiers.count where !tiers[t].isEmpty { return tiers[t].removeLast() }
        return nil
    }
}
