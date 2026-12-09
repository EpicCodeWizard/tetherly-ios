import Foundation

/// Opt-in per-exchange trace files with the exact bytes. Nothing is written while disabled.
public final class TraceStore: @unchecked Sendable {
    public static let shared = TraceStore()
    public static let maxFiles = 500

    private let lock = NSLock()
    private var _enabled = false
    private var _directory: URL?
    private var seq = 0

    public init() {}

    public var directory: URL? { lock.withLock { _directory } }
    public var enabled: Bool { lock.withLock { _enabled && _directory != nil } }

    public func configure(directory: URL, enabled: Bool) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        lock.withLock {
            _directory = directory
            _enabled = enabled
            seq = Self.highestSequence(in: directory)
        }
    }

    public func setEnabled(_ on: Bool) { lock.withLock { _enabled = on } }

    public func clear() {
        guard let dir = directory else { return }
        for url in files() { try? FileManager.default.removeItem(at: url) }
        _ = dir
    }

    public func files() -> [URL] {
        guard let dir = directory,
              let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        return names.filter { $0.hasSuffix(".txt") }.sorted().map { dir.appendingPathComponent($0) }
    }

    /// Starts a trace for one connection, or nil when disabled.
    public func begin() -> RequestTrace? {
        guard enabled, let dir = directory else { return nil }
        let n = lock.withLock { () -> Int in seq += 1; return seq }
        return RequestTrace(directory: dir, sequence: n, store: self)
    }

    public func writeItems(_ items: [ClipItem], title: String) {
        guard enabled, let dir = directory else { return }
        let n = lock.withLock { () -> Int in seq += 1; return seq }
        var out = Data(Self.banner(title).utf8)
        for (i, item) in items.enumerated() {
            for rep in item.representations {
                var info = "\(rep.data.count) bytes"
                if let name = rep.name { info += ", file \(name)" }
                if rep.derived { info += ", derived" }
                if !rep.desc.isEmpty { info += ", windows entry" }
                out.append(Data("\n----- item \(i) \(rep.uti) (\(info)) -----\n".utf8))
                out.append(rep.data)
                out.append(Data("\n".utf8))
            }
        }
        if items.isEmpty { out.append(Data("\n(no items)\n".utf8)) }
        let name = Self.fileName(n, label: title)
        try? out.write(to: dir.appendingPathComponent(name))
        prune()
    }

    func prune() {
        let all = files()
        guard all.count > Self.maxFiles else { return }
        for url in all.prefix(all.count - Self.maxFiles) { try? FileManager.default.removeItem(at: url) }
    }

    static func banner(_ title: String) -> String {
        "ClipBridge trace\ntime: \(ISO8601DateFormatter.full.string(from: Date()))\nwhat: \(title)\n"
    }

    /// "0007 22.50.01.123 POST send 200.txt": sorts by sequence, readable in the Files app.
    static func fileName(_ n: Int, label: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH.mm.ss.SSS"
        let safe = label.map { "/\\:".contains($0) ? " " : $0 }
        let trimmed = String(safe).split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        return String(format: "%05d", n) + " " + f.string(from: Date()) + " " + String(trimmed.prefix(80)) + ".txt"
    }

    static func highestSequence(in dir: URL) -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.compactMap { Int($0.prefix(5)) }.max() ?? 0
    }
}

/// Used from a single queue (the connection's).
public final class RequestTrace: @unchecked Sendable {
    private let pendingURL: URL
    private let directory: URL
    private let sequence: Int
    private let store: TraceStore
    private var handle: FileHandle?
    private var wroteResponseHeader = false

    init?(directory: URL, sequence: Int, store: TraceStore) {
        self.directory = directory
        self.sequence = sequence
        self.store = store
        pendingURL = directory.appendingPathComponent(String(format: "%05d", sequence) + " in progress.txt")
        guard FileManager.default.createFile(atPath: pendingURL.path, contents: nil),
              let h = try? FileHandle(forWritingTo: pendingURL) else { return nil }
        handle = h
        write(Data((TraceStore.banner("control API request") + "\n===== request: exact bytes as received =====\n").utf8))
    }

    public func request(_ data: Data) { write(data) }

    public func response(_ data: Data) {
        if !wroteResponseHeader {
            wroteResponseHeader = true
            write(Data("\n\n===== response: exact bytes sent =====\n".utf8))
        }
        write(data)
    }

    public func finish(method: String?, path: String?, status: Int?) {
        guard let h = handle else { return }
        try? h.close()
        handle = nil
        // reading the logs (GET /debug/...) would only add noise
        if path?.hasPrefix("/debug") == true {
            try? FileManager.default.removeItem(at: pendingURL)
            return
        }
        var label = [method, path.map { String($0.dropFirst(path?.hasPrefix("/") == true ? 1 : 0)) }].compactMap { $0 }
            .joined(separator: " ")
        if label.isEmpty { label = "unreadable request" }
        if let status { label += " \(status)" }
        let final = directory.appendingPathComponent(TraceStore.fileName(sequence, label: label))
        try? FileManager.default.moveItem(at: pendingURL, to: final)
        store.prune()
    }

    private func write(_ data: Data) {
        guard let h = handle, !data.isEmpty else { return }
        try? h.write(contentsOf: data)
    }
}

extension ISO8601DateFormatter {
    /// A new formatter per call: ISO8601DateFormatter isn't Sendable on Darwin.
    static var full: ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }
}
