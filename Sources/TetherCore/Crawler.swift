import Foundation

public struct ScanFile: Codable, Hashable, Sendable {
    public var path: String
    public var size: Int64
    public var modified: Int64
}

public struct TypeStat: Codable, Hashable, Sendable {
    public var count: Int
    public var bytes: Int64
}

public struct DeniedPath: Codable, Hashable, Sendable {
    public var path: String
    public var errno: Int32
    public var reason: String
}

public struct ScanSummary: Codable, Sendable {
    public var roots: [String] = []
    public var started: Date = Date()
    public var finished: Date?
    public var cancelled = false
    public var files = 0
    public var folders = 0
    public var symlinks = 0
    public var other = 0
    public var bytes: Int64 = 0
    public var largest: [ScanFile] = []
    public var byType: [String: TypeStat] = [:]
    public var denied: [DeniedPath] = []
    public var readableRoots: [String] = []

    public init() {}

    public var typesBySize: [(ext: String, stat: TypeStat)] {
        byType.map { ($0.key, $0.value) }.sorted { $0.stat.bytes != $1.stat.bytes ? $0.stat.bytes > $1.stat.bytes : $0.ext < $1.ext }
    }
}

public struct ScanProgress: Sendable {
    public var files: Int
    public var folders: Int
    public var denied: Int
    public var bytes: Int64
    public var current: String
}

/// Symlinks are recorded, not followed. Directories are deduped by device and inode (/var vs /private/var).
public final class Crawler: @unchecked Sendable {
    public let roots: [String]
    public var largestCount = 200
    public var maxDenied = 5000
    public var progressEvery = 400

    public init(roots: [String]) {
        self.roots = roots
    }

    /// `visit` gets every non-directory item; `cancelled` is polled between directories.
    public func run(progress: (ScanProgress) -> Void,
                    visit: ((_ path: String, _ kind: String, _ size: Int64, _ mtime: Int64) -> Void)? = nil,
                    cancelled: () -> Bool = { false }) -> ScanSummary {
        var summary = ScanSummary()
        summary.roots = roots
        var seen = Set<String>()
        var stack: [String] = []
        for root in roots.reversed() {
            stack.append(PathUtil.standardize(root))
        }
        var tick = 0
        var isRoot = Set(stack)

        while let dir = stack.popLast() {
            if cancelled() { summary.cancelled = true; break }
            let follow = isRoot.contains(dir)
            isRoot.remove(dir)
            let (st, err) = StatInfo.get(dir, follow: follow)
            guard let st else {
                record(&summary, dir, err)
                continue
            }
            guard st.isDirectory else { continue }
            let key = "\(st.dev):\(st.ino)"
            if seen.contains(key) { continue }
            seen.insert(key)
            let (names, lerr) = DirReader.names(dir)
            if lerr != 0 {
                record(&summary, dir, lerr)
                continue
            }
            if follow { summary.readableRoots.append(dir) }
            summary.folders += 1
            visit?(dir, "folder", 0, st.mtime)
            var subdirs: [String] = []
            for name in names {
                let path = dir == "/" ? "/" + name : dir + "/" + name
                let (cs, cerr) = StatInfo.get(path, follow: false)
                guard let cs else {
                    record(&summary, path, cerr)
                    continue
                }
                if cs.isDirectory {
                    subdirs.append(path)
                } else if cs.isSymlink {
                    summary.symlinks += 1
                    visit?(path, "link", 0, cs.mtime)
                } else {
                    if cs.isRegular { summary.files += 1 } else { summary.other += 1 }
                    summary.bytes += cs.size
                    let ext = FileTypes.fileExtension(name)
                    let k = ext.isEmpty ? "(none)" : ext
                    var t = summary.byType[k] ?? TypeStat(count: 0, bytes: 0)
                    t.count += 1
                    t.bytes += cs.size
                    summary.byType[k] = t
                    noteLargest(&summary, ScanFile(path: path, size: cs.size, modified: cs.mtime))
                    visit?(path, cs.isRegular ? "file" : "special", cs.size, cs.mtime)
                }
                tick += 1
                if tick % progressEvery == 0 {
                    progress(ScanProgress(files: summary.files, folders: summary.folders,
                                          denied: summary.denied.count, bytes: summary.bytes, current: path))
                }
            }
            stack.append(contentsOf: subdirs.sorted().reversed())
        }
        summary.finished = Date()
        progress(ScanProgress(files: summary.files, folders: summary.folders, denied: summary.denied.count,
                              bytes: summary.bytes, current: ""))
        return summary
    }

    private func record(_ s: inout ScanSummary, _ path: String, _ err: Int32) {
        guard s.denied.count < maxDenied else { return }
        s.denied.append(DeniedPath(path: path, errno: err, reason: Errno.describe(err)))
    }

    private func noteLargest(_ s: inout ScanSummary, _ f: ScanFile) {
        if s.largest.count >= largestCount, let last = s.largest.last, last.size >= f.size { return }
        let idx = s.largest.firstIndex { $0.size < f.size } ?? s.largest.count
        s.largest.insert(f, at: idx)
        if s.largest.count > largestCount { s.largest.removeLast() }
    }
}

public final class CSVIndexWriter: @unchecked Sendable {
    private let handle: FileHandle
    private var buffer = Data()
    public private(set) var rows = 0

    public init(url: URL) throws {
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
        append("path,kind,size,modified_utc\n")
    }

    public func write(path: String, kind: String, size: Int64, mtime: Int64) {
        let date = ISO8601DateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(mtime)),
                                               timeZone: TimeZone(identifier: "UTC")!,
                                               formatOptions: [.withInternetDateTime])
        append("\(CSVIndexWriter.field(path)),\(kind),\(size),\(date)\n")
        rows += 1
    }

    public func close() {
        flush()
        try? handle.close()
    }

    private func append(_ s: String) {
        buffer.append(contentsOf: Array(s.utf8))
        if buffer.count > 256 * 1024 { flush() }
    }

    private func flush() {
        if buffer.isEmpty { return }
        handle.write(buffer)
        buffer.removeAll(keepingCapacity: true)
    }

    public static func field(_ s: String) -> String {
        if s.contains(",") || s.contains("\"") || s.contains("\n") || s.contains("\r") {
            return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return s
    }
}
