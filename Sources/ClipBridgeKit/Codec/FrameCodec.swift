import Foundation

/// Encoding does not validate; the decoder does.
public enum FrameCodec {
    public static let magic: [UInt8] = [0x43, 0x4C, 0x42, 0x31]
    public static let headerSize = 28

    public static func encode(_ f: Frame) -> Data {
        var out = Data()
        out.reserveCapacity(headLength(f) + f.payload.count)
        appendHead(f, to: &out)
        out.append(f.payload)
        return out
    }

    public static func encode(_ frames: [Frame]) -> Data {
        var out = Data()
        out.reserveCapacity(frames.reduce(0) { $0 + headLength($1) + $1.payload.count })
        for f in frames {
            appendHead(f, to: &out)
            out.append(f.payload)
        }
        return out
    }

    static func headLength(_ f: Frame) -> Int {
        headerSize + f.uti.utf8.count + (f.name?.utf8.count ?? 0) + f.desc.count
    }

    /// Appends everything but the payload, so a large payload can go to the socket as it is (no copy).
    static func appendHead(_ f: Frame, to out: inout Data) {
        let ul = f.uti.utf8.count, nl = f.name?.utf8.count ?? 0
        // built in place instead of one append per byte
        var h: (UInt64, UInt64, UInt64, UInt32) = (0, 0, 0, 0)
        withUnsafeMutableBytes(of: &h) { b in
            b[0] = 0x43; b[1] = 0x4C; b[2] = 0x42; b[3] = 0x31
            b[4] = ClipBridgeProtocol.version; b[5] = f.type.rawValue; b[6] = f.flags.rawValue; b[7] = 0
            func put16(_ o: Int, _ v: UInt16) { b[o] = UInt8(v >> 8); b[o + 1] = UInt8(truncatingIfNeeded: v) }
            put16(8, f.index); put16(10, f.count)
            put16(12, UInt16(truncatingIfNeeded: ul)); put16(14, UInt16(truncatingIfNeeded: nl))
            put16(16, UInt16(truncatingIfNeeded: f.desc.count)); put16(18, 0)
            let pl = UInt64(f.payload.count)
            for i in 0..<8 { b[20 + i] = UInt8(truncatingIfNeeded: pl >> (56 - 8 * UInt64(i))) }
            out.append(b.baseAddress!.assumingMemoryBound(to: UInt8.self), count: headerSize)
        }
        if ul > 0 { out.append(contentsOf: f.uti.utf8) }
        if nl > 0, let n = f.name { out.append(contentsOf: n.utf8) }
        if !f.desc.isEmpty { out.append(f.desc) }
    }
}

public struct FrameHeader: Sendable, Equatable {
    public var type: FrameType
    public var flags: FrameFlags
    public var index: UInt16
    public var count: UInt16
    public var utiLength: Int
    public var nameLength: Int
    public var descLength: Int
    public var payloadLength: UInt64

    public var bodyLength: UInt64 { UInt64(utiLength + nameLength + descLength) + payloadLength }

    /// Validates a header from its 28 bytes alone, so a hostile length never allocates.
    public static func parse(_ data: Data, limits: FrameLimits = .standard) throws(ProtocolError) -> FrameHeader {
        guard data.count >= FrameCodec.headerSize else { throw ProtocolError(nil, "truncated header") }
        return try parse([UInt8](data.prefix(FrameCodec.headerSize)), at: 0, limits: limits)
    }

    static func parse(_ b: [UInt8], at o: Int, limits: FrameLimits) throws(ProtocolError) -> FrameHeader {
        let bad = { (m: String) in ProtocolError(.badFrame, m) }
        guard b[o] == 0x43, b[o + 1] == 0x4C, b[o + 2] == 0x42, b[o + 3] == 0x31 else {
            throw ProtocolError(.badMagic, "bad magic")
        }
        guard b[o + 4] == ClipBridgeProtocol.version else { throw ProtocolError(.badVersion, "bad version") }
        guard let type = FrameType(rawValue: b[o + 5]) else { throw bad("unknown frame type") }
        let flags = FrameFlags(rawValue: b[o + 6])
        guard b[o + 7] == 0, BigEndian.u16(b, o + 18) == 0 else { throw bad("reserved field set") }
        guard FrameFlags.known.isSuperset(of: flags) else { throw bad("unknown flag") }
        let index = BigEndian.u16(b, o + 8), count = BigEndian.u16(b, o + 10)
        let ul = Int(BigEndian.u16(b, o + 12)), nl = Int(BigEndian.u16(b, o + 14)), dl = Int(BigEndian.u16(b, o + 16))
        let pl = BigEndian.u64(b, o + 20)
        let isItem = type == .item
        if !isItem {
            guard flags.isEmpty else { throw bad("flag on non-ITEM frame") }
            // a non-zero index on other frames is tolerated, as in the C# codec
            guard ul == 0, nl == 0, dl == 0 else { throw bad("field not allowed for type") }
        } else {
            guard ul >= 1, ul <= Limits.maxUTI else { throw bad("bad uti length") }
            guard nl <= Limits.maxName else { throw bad("bad name length") }
            guard dl == 0 || (dl >= WinFormatDescriptor.headerSize && dl <= WinFormatDescriptor.maxSize) else {
                throw bad("bad desc length")
            }
        }
        let tooLarge = ProtocolError(.tooLarge, "payload too large")
        switch type {
        case .item: guard pl <= limits.maxPayload else { throw tooLarge }
        case .end, .ack, .statusRequest: guard pl == 0 else { throw bad("payload not allowed") }
        case .error:
            guard pl >= 2 else { throw bad("short ERROR") }
            guard pl <= UInt64(2 + Limits.maxErrorMessage) else { throw tooLarge }
        case .hello: guard pl == UInt64(Hello.size) else { throw bad("bad HELLO length") }
        case .statusReply: guard pl <= UInt64(Limits.maxStatusReply) else { throw tooLarge }
        case .bundleManifest:
            guard pl >= UInt64(BundleManifest.headerSize) else { throw bad("short manifest") }
            guard pl <= limits.maxManifestBytes else { throw tooLarge }
        }
        return FrameHeader(type: type, flags: flags, index: index, count: count, utiLength: ul, nameLength: nl,
                           descLength: dl, payloadLength: pl)
    }

    func makeFrame(uti: [UInt8], name: [UInt8], desc: [UInt8], payload: Data) throws(ProtocolError) -> Frame {
        let bad = { (m: String) in ProtocolError(.badFrame, m) }
        var frame = Frame(type: type, flags: flags, index: index, count: count, payload: payload)
        switch type {
        case .item:
            guard let u = WireText.uti(uti) else { throw bad("uti not ASCII") }
            guard let n = WireText.name(name) else { throw bad("bad file name") }
            frame.uti = u
            frame.name = n
            if !desc.isEmpty {
                let d = Data(desc)
                let wd = try WinFormatDescriptor(decoding: d)
                guard wd.uti == u else { throw bad("uti does not match descriptor") }
                frame.desc = d
            }
        case .hello:
            _ = try Hello(decoding: payload)
        case .error:
            guard WireText.utf8([UInt8](payload.dropFirst(2))) != nil else { throw bad("ERROR message not UTF-8") }
        case .statusReply:
            guard WireText.utf8([UInt8](payload)) != nil else { throw bad("STATUS_REPLY not UTF-8") }
        case .bundleManifest:
            _ = try BundleManifest(decoding: payload)
        case .end, .ack, .statusRequest:
            break
        }
        return frame
    }
}
