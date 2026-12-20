import Foundation

public struct DebugField: Sendable, Codable, Equatable {
    public var name: String
    public var info: String
    public var preview: String

    public init(name: String, info: String, preview: String) {
        self.name = name; self.info = info; self.preview = preview
    }
}

public struct DebugEntry: Sendable, Codable, Equatable, Identifiable {
    public var id: Int
    public var at: Date
    /// "request", "sent", "received", "pasteboard read", "pasteboard write"
    public var source: String
    public var title: String
    public var fields: [DebugField]
}

/// Opt-in: keeps request bodies and clipboard contents, records nothing while off.
public actor DebugLog {
    public static let maxEntries = 100
    /// Text previews are cut after this many UTF-8 bytes; binary previews after `maxHexBytes`.
    public static let maxTextBytes = 16 * 1024
    public static let maxHexBytes = 256

    public private(set) var enabled: Bool {
        didSet { flag.set(enabled) }
    }
    /// `enabled` readable without an actor hop, so the transfer path skips the log while it is off.
    private nonisolated let flag: EnabledFlag
    private var entries: [DebugEntry] = []
    private var nextID = 1
    private let onChange: @Sendable ([DebugEntry]) -> Void

    public init(enabled: Bool = false, onChange: @escaping @Sendable ([DebugEntry]) -> Void = { _ in }) {
        self.enabled = enabled
        self.flag = EnabledFlag(enabled)
        self.onChange = onChange
    }

    public nonisolated var isEnabled: Bool { flag.get() }

    final class EnabledFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool
        init(_ v: Bool) { value = v }
        func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set(_ v: Bool) { lock.lock(); value = v; lock.unlock() }
    }

    public func setEnabled(_ on: Bool) {
        enabled = on
        if !on { clear() }
    }

    public func clear() {
        entries.removeAll()
        onChange(entries)
    }

    /// Newest last.
    public func snapshot() -> [DebugEntry] { entries }

    public func record(source: String, title: String, fields: [DebugField]) {
        guard enabled else { return }
        entries.append(DebugEntry(id: nextID, at: Date(), source: source, title: title, fields: fields))
        nextID += 1
        if entries.count > Self.maxEntries { entries.removeFirst(entries.count - Self.maxEntries) }
        onChange(entries)
    }

    public func record(request: ControlRequest) {
        guard enabled else { return }
        record(source: "request", title: "\(request.method) \(request.path)", fields: Self.fields(for: request))
    }

    public func record(items: [ClipItem], source: String, title: String) {
        guard enabled else { return }
        record(source: source, title: title, fields: Self.fields(for: items))
    }

    // MARK: formatting

    public static func fields(for request: ControlRequest) -> [DebugField] {
        var out = request.headers.map { DebugField(name: "header \($0.0)", info: "", preview: $0.1) }
        if !request.query.isEmpty {
            let q = request.query.keys.sorted().map { "\($0)=\(request.query[$0] ?? "")" }.joined(separator: "&")
            out.append(DebugField(name: "query", info: "", preview: q))
        }
        for (i, p) in request.parts.enumerated() {
            var info = "\(p.body.size) bytes"
            if let ct = p.contentType { info += ", \(ct)" }
            if let fn = p.filename { info += ", filename \(fn)" }
            out.append(DebugField(name: "field \(i) \(p.name ?? "?")", info: info, preview: preview(of: p.body)))
        }
        if request.rawBodySize > 0 {
            // exactly what arrived on the socket, before form parsing
            out.append(DebugField(name: "raw body",
                                  info: "\(request.rawBodySize) bytes, \(request.contentType ?? "no Content-Type")",
                                  preview: rawPreview(request.rawBody, total: request.rawBodySize)))
        } else if request.parts.isEmpty, !request.body.isEmpty {
            out.append(DebugField(name: "body", info: "\(request.body.count) bytes, \(request.contentType ?? "no type")",
                                  preview: preview(request.body, total: UInt64(request.body.count))))
        }
        return out
    }

    public static func fields(for items: [ClipItem]) -> [DebugField] {
        var out: [DebugField] = []
        for (i, item) in items.enumerated() {
            for rep in item.representations {
                var info = "\(rep.data.count) bytes"
                if let n = rep.name { info += ", file \(n)" }
                if rep.derived { info += ", derived" }
                if !rep.desc.isEmpty { info += ", windows entry" }
                out.append(DebugField(name: "item \(i) \(rep.uti)", info: info,
                                      preview: preview(rep.data, total: UInt64(rep.data.count))))
            }
        }
        if out.isEmpty { out.append(DebugField(name: "items", info: "0 items", preview: "")) }
        return out
    }

    static func preview(of body: PartBody) -> String {
        switch body {
        case let .data(d): return preview(d, total: UInt64(d.count))
        case let .file(url, size):
            guard let h = try? FileHandle(forReadingFrom: url) else { return "(unreadable temp file)" }
            defer { try? h.close() }
            let head = (try? h.read(upToCount: maxTextBytes)) ?? Data()
            return preview(head, total: size)
        }
    }

    public static func preview(_ data: Data, total: UInt64) -> String {
        if data.isEmpty { return "(empty)" }
        let textSlice = data.prefix(maxTextBytes)
        if let s = decodeUTF8Prefix(textSlice) {
            let shown = UInt64(s.utf8.count)
            return total > shown ? s + "\n... (\(total - shown) more bytes)" : s
        }
        let bytes = data.prefix(maxHexBytes)
        var lines: [String] = []
        var i = 0
        while i < bytes.count {
            let row = bytes[bytes.startIndex + i ..< bytes.startIndex + min(i + 16, bytes.count)]
            lines.append(row.map { String(format: "%02x", $0) }.joined(separator: " "))
            i += 16
        }
        let more = total > UInt64(bytes.count) ? "\n... (\(total - UInt64(bytes.count)) more bytes)" : ""
        return "hex:\n" + lines.joined(separator: "\n") + more
    }

    /// CR shown as \r so CRLF framing is visible.
    static func rawPreview(_ data: Data, total: UInt64) -> String {
        if let s = String(data: data, encoding: .utf8) ?? decodeUTF8Prefix(data) {
            let shown = s.replacingOccurrences(of: "\r", with: "\\r")
            let rest = total > UInt64(data.count) ? "\n... (\(total - UInt64(data.count)) more bytes)" : ""
            return shown + rest
        }
        return preview(data, total: total)
    }

    /// Decodes UTF-8, tolerating a multi-byte character cut at the end of the slice.
    private static func decodeUTF8Prefix(_ d: Data) -> String? {
        for cut in 0...min(3, d.count - 1) {
            if let s = String(data: d.prefix(d.count - cut), encoding: .utf8),
               !s.unicodeScalars.contains(where: { $0.value < 0x20 && $0 != "\n" && $0 != "\r" && $0 != "\t" }) {
                return s
            }
        }
        return nil
    }

    public static func export(_ entries: [DebugEntry]) -> String {
        let f = ISO8601DateFormatter()
        return entries.map { e in
            var s = "#\(e.id) \(f.string(from: e.at)) [\(e.source)] \(e.title)\n"
            for fld in e.fields {
                s += "  \(fld.name)\(fld.info.isEmpty ? "" : " (\(fld.info))"):\n"
                s += fld.preview.split(separator: "\n", omittingEmptySubsequences: false).map { "    \($0)" }
                    .joined(separator: "\n") + "\n"
            }
            return s
        }.joined(separator: "\n")
    }
}
