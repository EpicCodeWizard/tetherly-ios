import Foundation

public struct FrameDecoder: Sendable {
    public let limits: FrameLimits
    private var buffer: [UInt8] = []
    private var start = 0
    private var header: FrameHeader?
    private var failure: ProtocolError?
    /// A large payload being collected straight into its own buffer (one copy instead of two).
    private var big: Big?
    public private(set) var framesDecoded = 0

    private struct Big: Sendable {
        var header: FrameHeader
        var uti: [UInt8], name: [UInt8], desc: [UInt8]
        var payload: Data
        var need: Int
    }

    /// Payloads at least this large skip the shared buffer.
    static let directPayload = 64 * 1024

    public init(limits: FrameLimits = .standard) { self.limits = limits }

    public var bufferedByteCount: Int {
        let b = big.map { FrameCodec.headerSize + $0.uti.count + $0.name.count + $0.desc.count + $0.payload.count } ?? 0
        return buffer.count - start + b
    }

    public var pendingPayloadLength: UInt64? { header?.payloadLength ?? big?.header.payloadLength }

    public mutating func append(_ d: Data) {
        guard failure == nil, !d.isEmpty else { return }
        var rest = d[...]
        if big != nil {
            let take = min(big!.need, rest.count)
            big!.payload.append(rest.prefix(take))
            big!.need -= take
            rest = rest.dropFirst(take)
            if rest.isEmpty { return }
        }
        if start > 0 && (start == buffer.count || start >= 1 << 20) {
            buffer.removeFirst(start)
            start = 0
        }
        buffer.append(contentsOf: rest)
    }

    /// The next complete frame, or nil if more bytes are needed. After an error, rethrows it forever.
    public mutating func next() throws(ProtocolError) -> Frame? {
        if let failure { throw failure }
        do {
            return try decodeNext()
        } catch {
            failure = error
            throw error
        }
    }

    /// Throws TRUNCATED if the stream ended inside a frame, or the earlier decode error.
    public func finish() throws(ProtocolError) {
        if let failure { throw failure }
        if bufferedByteCount > 0 { throw ProtocolError(nil, "stream ended mid-frame") }
    }

    private mutating func decodeNext() throws(ProtocolError) -> Frame? {
        if let b = big {
            guard b.need == 0 else { return nil }
            big = nil
            let frame = try b.header.makeFrame(uti: b.uti, name: b.name, desc: b.desc, payload: b.payload)
            framesDecoded += 1
            return frame
        }
        if header == nil {
            guard bufferedByteCount >= FrameCodec.headerSize else { return nil }
            header = try FrameHeader.parse(buffer, at: start, limits: limits)
        }
        guard let h = header else { return nil }
        let headBytes = h.utiLength + h.nameLength + h.descLength
        let available = buffer.count - start
        if h.payloadLength >= UInt64(Self.directPayload), available >= FrameCodec.headerSize + headBytes {
            var p = start + FrameCodec.headerSize
            let uti = Array(buffer[p..<(p + h.utiLength)]); p += h.utiLength
            let name = Array(buffer[p..<(p + h.nameLength)]); p += h.nameLength
            let desc = Array(buffer[p..<(p + h.descLength)]); p += h.descLength
            let plen = Int(h.payloadLength)
            let have = min(plen, buffer.count - p)
            var payload = Data()
            payload.reserveCapacity(min(plen, 16 << 20))
            payload.append(contentsOf: buffer[p..<(p + have)])
            start = p + have
            header = nil
            big = Big(header: h, uti: uti, name: name, desc: desc, payload: payload, need: plen - have)
            return try decodeNext()
        }
        let total = UInt64(FrameCodec.headerSize) + h.bodyLength
        guard UInt64(available) >= total else { return nil }
        var p = start + FrameCodec.headerSize
        let uti = Array(buffer[p..<(p + h.utiLength)]); p += h.utiLength
        let name = Array(buffer[p..<(p + h.nameLength)]); p += h.nameLength
        let desc = Array(buffer[p..<(p + h.descLength)]); p += h.descLength
        let plen = Int(h.payloadLength)
        let payload = Data(buffer[p..<(p + plen)]); p += plen
        let frame = try h.makeFrame(uti: uti, name: name, desc: desc, payload: payload)
        start = p
        header = nil
        framesDecoded += 1
        return frame
    }

    public static func decodeAll(_ data: Data, limits: FrameLimits = .standard) throws(ProtocolError) -> [Frame] {
        var d = FrameDecoder(limits: limits)
        d.append(data)
        var out: [Frame] = []
        while let f = try d.next() { out.append(f) }
        try d.finish()
        return out
    }
}
