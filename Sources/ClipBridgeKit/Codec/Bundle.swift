import Foundation

public enum BundleEncoder {
    public static func frames(for items: [ClipItem]) -> [Frame] {
        frames(for: items, manifest: BundleManifest(items: items))
    }

    static func frames(for items: [ClipItem], manifest: BundleManifest) -> [Frame] {
        let items = normalized(items)
        let count = UInt16(truncatingIfNeeded: items.count)
        var out: [Frame] = [.manifest(manifest)]
        let total = items.reduce(0) { $0 + $1.representations.count }
        var k = 0
        for (i, item) in items.enumerated() {
            for rep in item.representations {
                k += 1
                out.append(.item(rep, index: UInt16(truncatingIfNeeded: i), count: count, last: k == total))
            }
        }
        out.append(.end(count: count))
        return out
    }

    public static func encode(_ items: [ClipItem]) -> Data { FrameCodec.encode(frames(for: items)) }

    /// Drops items without reps and empties the payload of Windows entries whose status is not ok.
    static func normalized(_ items: [ClipItem]) -> [ClipItem] {
        items.compactMap { item in
            guard !item.representations.isEmpty else { return nil }
            return ClipItem(item.representations.map { r in
                var r = r
                if r.desc.count >= WinFormatDescriptor.headerSize, r.desc[r.desc.startIndex + 2] != 0 { r.data = Data() }
                return r
            })
        }
    }

    /// Throws TOO_LARGE.
    public static func check(_ items: [ClipItem], limits: FrameLimits = .standard) throws(ProtocolError) {
        let m = BundleManifest(items: items)
        try BundleAssembler.checkLimits(m, limits: limits)
    }
}

public struct BundleAssembler: Sendable {
    public let limits: FrameLimits
    public private(set) var manifest: BundleManifest?
    public private(set) var items: [ClipItem] = []
    public private(set) var isComplete = false
    private var next = 0
    private var seen: Set<RepKey> = []

    private struct RepKey: Hashable { var uti: String; var desc: Data }

    public init(limits: FrameLimits = .standard) { self.limits = limits }

    /// Consumes one frame; returns true when END was reached. Rule violations are SEQUENCE, limits TOO_LARGE.
    @discardableResult
    public mutating func consume(_ f: Frame) throws(ProtocolError) -> Bool {
        let seq = { (m: String) in ProtocolError(.sequence, m) }
        guard !isComplete else { throw seq("frame after END") }
        switch f.type {
        case .bundleManifest:
            guard manifest == nil else { throw seq("second manifest") }
            let m = try BundleManifest(decoding: f.payload)
            try Self.checkLimits(m, limits: limits)
            try Self.checkOrder(m)
            manifest = m
            return false
        case .item:
            guard let m = manifest else { throw seq("ITEM before manifest") }
            guard next < m.reps.count else { throw seq("more ITEMs than the manifest") }
            let e = m.reps[next]
            let status: UInt8 = f.desc.count > 2 ? f.desc[f.desc.startIndex + 2] : 0
            guard f.index == e.index, f.uti == e.uti, f.name == e.name,
                  UInt64(f.payload.count) == e.payloadLength,
                  f.flags.contains(.derived) == e.derived, status == e.status else {
                throw seq("ITEM does not match the manifest")
            }
            guard f.flags.contains(.last) == (next == m.reps.count - 1) else { throw seq("LAST flag misplaced") }
            // the ITEM count field is informational, not checked (same as the C# codec)
            if Int(f.index) == items.count {
                items.append(ClipItem([]))
                seen = []
            }
            let key = RepKey(uti: f.uti, desc: f.desc)
            guard seen.insert(key).inserted else { throw seq("duplicate representation") }
            items[items.count - 1].representations.append(f.representation)
            next += 1
            return false
        case .end:
            guard let m = manifest else { throw seq("END before manifest") }
            guard next == m.reps.count else { throw seq("END before all ITEMs") }
            guard Int(f.count) == m.itemCount, items.count == m.itemCount else { throw seq("END count mismatch") }
            isComplete = true
            return true
        default:
            throw seq("unexpected frame in bundle")
        }
    }

    static func checkLimits(_ m: BundleManifest, limits: FrameLimits) throws(ProtocolError) {
        let big = ProtocolError(.tooLarge, "bundle too large")
        guard m.itemCount <= limits.maxItems, m.reps.count <= limits.maxRepresentationsPerSession,
              m.totalBytes <= limits.maxSession,
              m.reps.allSatisfy({ $0.payloadLength <= limits.maxPayload }) else { throw big }
        var perItem: [UInt16: Int] = [:]
        for e in m.reps {
            perItem[e.index, default: 0] += 1
            if perItem[e.index]! > limits.maxRepresentationsPerItem { throw big }
        }
    }

    static func checkOrder(_ m: BundleManifest) throws(ProtocolError) {
        var expected = 0
        var items = 0
        for e in m.reps {
            if e.status != 0 && e.payloadLength != 0 { throw ProtocolError(.sequence, "payload on failed entry") }
            let i = Int(e.index)
            if i == expected { expected += 1; items += 1 } else if i != expected - 1 {
                throw ProtocolError(.sequence, "manifest index out of order")
            }
        }
        guard items == m.itemCount else { throw ProtocolError(.sequence, "manifest item count mismatch") }
    }
}
