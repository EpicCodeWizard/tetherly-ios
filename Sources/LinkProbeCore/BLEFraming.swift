import Foundation

/// The Bluetooth LE byte pipe of the coordination channel. The newline JSON protocol is the same
/// as over the cable; only the bytes travel differently. Platform-free (no CoreBluetooth) so the
/// framing is host-tested; `Sources/LinkProbe/BLEPeripheral.swift` carries the bytes.
///
/// GATT layout (the phone is the peripheral, the PC the central):
///   service         8B1F5A00-6C2D-4E37-9A41-7D5E0C3B2F10
///   PC -> phone     8B1F5A01-...  write with response, encryption required
///   phone -> PC     8B1F5A02-...  notify, encryption required
///
/// Framing: a stream segment is `[len_hi, len_lo] + payload` (`len` 1...65535, big endian). A
/// segment is cut into chunks of at most `ATT_MTU - 3` bytes (20 at the default MTU 23, 182 at
/// 185); each chunk is one write or one notification. The receiver feeds every chunk to a
/// `BLEReassembler`, which hands back the payloads in order. A payload is any piece of the
/// byte stream (a part of a line or several lines): the stream is rebuilt by concatenation.
public enum BLEWire {
    public static let serviceUUID = "8B1F5A00-6C2D-4E37-9A41-7D5E0C3B2F10"
    public static let pcToPhoneUUID = "8B1F5A01-6C2D-4E37-9A41-7D5E0C3B2F10"
    public static let phoneToPCUUID = "8B1F5A02-6C2D-4E37-9A41-7D5E0C3B2F10"
    /// ATT default MTU; the usable payload per write or notification is `mtu - 3`.
    public static let minMTU = 23
    public static let maxSegment = 8192
    public static let attOverhead = 3

    public static func chunkSize(forMTU mtu: Int) -> Int { max(minMTU, mtu) - attOverhead }
}

/// Splits a byte stream into framed chunks.
public enum BLEFramer {
    /// Frames `bytes` (cut into segments of at most `BLEWire.maxSegment`) and cuts the result into
    /// chunks of at most `chunkSize` bytes. Concatenated, the chunks are the framed stream.
    public static func chunks(for bytes: [UInt8], chunkSize: Int) -> [[UInt8]] {
        precondition(chunkSize >= 1)
        var framed: [UInt8] = []
        var i = 0
        while i < bytes.count {
            let n = min(BLEWire.maxSegment, bytes.count - i)
            framed.append(UInt8(n >> 8)); framed.append(UInt8(n & 0xFF))
            framed.append(contentsOf: bytes[i..<i + n])
            i += n
        }
        var out: [[UInt8]] = []
        var j = 0
        while j < framed.count {
            let n = min(chunkSize, framed.count - j)
            out.append(Array(framed[j..<j + n]))
            j += n
        }
        return out
    }
}

/// Rebuilds segments from chunks, in arrival order.
public struct BLEReassembler {
    private var buf: [UInt8] = []
    public init() {}

    /// Appends a chunk; returns every payload that is complete. A zero-length segment is a
    /// protocol error and resets the buffer (returns nothing for it).
    public mutating func push(_ chunk: [UInt8]) -> [[UInt8]] {
        buf.append(contentsOf: chunk)
        var out: [[UInt8]] = []
        while buf.count >= 2 {
            let n = Int(buf[0]) << 8 | Int(buf[1])
            if n == 0 { buf.removeAll(); break }
            if buf.count < 2 + n { break }
            out.append(Array(buf[2..<2 + n]))
            buf.removeFirst(2 + n)
        }
        return out
    }

    /// Bytes held back, waiting for the rest of a segment.
    public var pending: Int { buf.count }
    public mutating func reset() { buf.removeAll() }
}

/// The sending side's queue: chunks go out one at a time, and a chunk the radio refuses (the
/// transmit queue is full: `updateValue` returned false) stays at the front until the manager
/// says it is ready again (`peripheralManagerIsReady(toUpdateSubscribers:)`).
public struct BLESendQueue {
    private var queue: [[UInt8]] = []
    public private(set) var chunkSize: Int
    public init(mtu: Int = BLEWire.minMTU) { chunkSize = BLEWire.chunkSize(forMTU: mtu) }

    public mutating func setMTU(_ mtu: Int) { chunkSize = BLEWire.chunkSize(forMTU: mtu) }
    public var isEmpty: Bool { queue.isEmpty }
    public var count: Int { queue.count }

    public mutating func enqueue(_ bytes: [UInt8]) { queue.append(contentsOf: BLEFramer.chunks(for: bytes, chunkSize: chunkSize)) }

    /// Offers chunks to `send` until it returns false (back pressure) or the queue is empty.
    /// Returns true when everything was sent.
    @discardableResult
    public mutating func drain(_ send: ([UInt8]) -> Bool) -> Bool {
        while let c = queue.first {
            if !send(c) { return false }
            queue.removeFirst()
        }
        return true
    }

    public mutating func clear() { queue.removeAll() }
}
