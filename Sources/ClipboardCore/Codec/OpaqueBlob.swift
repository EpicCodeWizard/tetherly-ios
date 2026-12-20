import Foundation

/// Pasteboard blob for a Windows entry: "CBW2", desc_len u16, desc, payload.
public enum OpaqueBlob {
    public static let magic: [UInt8] = [0x43, 0x42, 0x57, 0x32]

    public static func wrap(desc: Data, payload: Data) -> Data {
        var w = ByteWriter(capacity: 6 + desc.count + payload.count)
        w.bytes(magic); w.u16(UInt16(truncatingIfNeeded: desc.count)); w.bytes(desc); w.bytes(payload)
        return w.data
    }

    public static func wrap(_ rep: ClipRepresentation) -> Data { wrap(desc: rep.desc, payload: rep.data) }

    /// Checks magic, length and the descriptor. Errors are BAD_FRAME.
    public static func unwrap(_ d: Data) throws -> (desc: Data, payload: Data) {
        let bad = ProtocolError(.badFrame, "bad Windows entry blob")
        let b = [UInt8](d.prefix(6))
        guard b.count == 6, Array(b[0..<4]) == magic else { throw bad }
        let dl = Int(BigEndian.u16(b, 4))
        guard d.count >= 6 + dl else { throw bad }
        let desc = Data(d.dropFirst(6).prefix(dl))
        let wd = try WinFormatDescriptor(decoding: desc)
        let payload = Data(d.dropFirst(6 + dl))
        guard wd.status == .ok || payload.isEmpty else { throw bad }
        return (desc, payload)
    }

    /// The UTI comes from the descriptor.
    public static func representation(from d: Data) throws -> ClipRepresentation {
        let (desc, payload) = try unwrap(d)
        let wd = try WinFormatDescriptor(decoding: desc)
        return ClipRepresentation(uti: wd.uti, data: payload, desc: desc)
    }
}
