import Foundation

// The drive's root holds only the roots a source names: library folders (Photos) the source
// serves itself, and real folders (picked locations) whose subtrees the real backend serves
// under their real path. Nothing else of the phone's file system is reachable.

/// `handle` is opaque to the router; only the source understands it.
public struct TFSVirtualNode: Sendable, Equatable {
    public var name: String
    public var isDir: Bool
    public var isSymlink: Bool
    public var symlinkTarget: String
    public var size: UInt64
    public var created: UInt64
    public var modified: UInt64
    public var accessed: UInt64
    public var changed: UInt64
    public var hidden: Bool
    public var icon: TFSIcon
    public var handle: String
    /// roots only: a real folder, everything below it served from this real path
    public var realPath: String
    /// roots only: a location whose bookmark no longer resolves; listed, never opened
    public var unavailable: Bool

    public init(name: String, isDir: Bool, isSymlink: Bool = false, symlinkTarget: String = "",
                size: UInt64 = 0, created: UInt64 = 0, modified: UInt64 = 0,
                accessed: UInt64 = 0, changed: UInt64 = 0, hidden: Bool = false,
                icon: TFSIcon = .generic, handle: String = "", realPath: String = "", unavailable: Bool = false) {
        self.name = name
        self.isDir = isDir
        self.isSymlink = isSymlink
        self.symlinkTarget = symlinkTarget
        self.size = size
        self.created = created
        self.modified = modified
        self.accessed = accessed
        self.changed = changed
        self.hidden = hidden
        self.icon = icon
        self.handle = handle
        self.realPath = realPath
        self.unavailable = unavailable
    }

    public var entry: TFSEntry {
        TFSEntry(name: name, isDir: isDir, isSymlink: isSymlink, readOnly: true, hidden: hidden,
                 symlinkTarget: symlinkTarget, size: isDir ? 0 : size,
                 created: created, modified: modified, accessed: accessed, changed: changed)
    }

    var isReal: Bool { !realPath.isEmpty && !unavailable }
}

/// Root names on a case-insensitive drive: a clash gets " (2)", " (3)" in list order, and a
/// path separator in a name becomes "-".
public enum TFSRootNames {
    public static func unique(_ names: [String]) -> [String] {
        var taken = Set<String>()
        var out: [String] = []
        out.reserveCapacity(names.count)
        for raw in names {
            var base = raw.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: "\\", with: "-")
            if base.isEmpty || base == "." || base == ".." { base = "-" }
            var name = base
            var n = 2
            while taken.contains(name.lowercased()) {
                name = "\(base) (\(n))"
                n += 1
            }
            taken.insert(name.lowercased())
            out.append(name)
        }
        return out
    }
}

public protocol FilesVirtualSource: Sendable {
    /// The drive's root, in order. Names must be unique ignoring case (`TFSRootNames`).
    func roots() -> [TFSVirtualNode]
    func children(of handle: String) -> (TFSStatus, [TFSVirtualNode])
    func readLeaf(_ handle: String, offset: UInt64, length: UInt32) -> (TFSStatus, [UInt8])
    /// Exact size of a leaf listed as 0 (an iCloud-only photo). May fetch the content, so only asked
    /// on STAT or READ, never while listing.
    func leafSize(_ handle: String) -> UInt64?
}

extension FilesVirtualSource {
    public func leafSize(_ handle: String) -> UInt64? { nil }
}

public final class FilesRouter: FilesBackend, @unchecked Sendable {
    private let real: FilesBackend
    private let virtual: FilesVirtualSource
    // the link benchmark's scratch folder: reachable by its real path, never listed
    private let bench = FilesServer.benchScratchReal

    public init(real: FilesBackend, virtual: FilesVirtualSource) {
        self.real = real
        self.virtual = virtual
    }

    // Resolved virtual path -> node. Without it every READ re-listed each folder on the way down.
    // Handles are stable, so a cached node stays valid; a removed item just fails its read.
    private let nodeLock = NSLock()
    private var nodes: [String: TFSVirtualNode] = [:]
    private static let maxCachedNodes = 200_000

    private func cacheChildren(_ parent: String, _ kids: [TFSVirtualNode]) {
        nodeLock.lock()
        if nodes.count + kids.count > Self.maxCachedNodes { nodes.removeAll(keepingCapacity: true) }
        let base = parent == "/" ? "" : parent
        for k in kids { nodes[base + "/" + k.name] = k }
        nodeLock.unlock()
    }

    private func cachedNode(_ path: String) -> TFSVirtualNode? {
        nodeLock.lock(); defer { nodeLock.unlock() }
        return nodes[path]
    }

    private func segments(_ path: String) -> [String] { path.split(separator: "/").map(String.init) }

    /// Exact name first, then ignoring case (Windows paths are case-insensitive).
    private func rootNode(_ name: String, in roots: [TFSVirtualNode]) -> TFSVirtualNode? {
        if let hit = roots.first(where: { $0.name == name }) { return hit }
        let folded = name.lowercased()
        return roots.first { $0.name.lowercased() == folded }
    }

    private enum Target {
        case top
        case root(TFSVirtualNode)
        case real(String)
        case virtual(TFSVirtualNode, [String])
        case none
    }

    private func resolve(_ path: String) -> Target {
        let segs = segments(path)
        guard let first = segs.first else { return .top }
        // a location never reaches above its own folder
        if segs.contains(where: { $0 == "." || $0 == ".." }) { return .none }
        guard let node = rootNode(first, in: virtual.roots()) else {
            let p = PathUtil.standardize(path)
            if p == bench || p.hasPrefix(bench + "/") { return .real(p) }
            return .none
        }
        let rest = Array(segs.dropFirst())
        if rest.isEmpty { return .root(node) }
        if node.unavailable { return .none }
        if node.isReal { return .real(Self.joinReal(node.realPath, rest)) }
        return .virtual(node, rest)
    }

    private static func joinReal(_ base: String, _ rest: [String]) -> String {
        (base == "/" ? "" : base) + "/" + rest.joined(separator: "/")
    }

    /// A real root shows its folder's own times and writability, under its root name.
    private func rootEntry(_ node: TFSVirtualNode) -> TFSEntry {
        guard node.isReal, case (.ok, var e?) = real.stat(node.realPath) else { return node.entry }
        e.name = node.name
        e.isDir = true
        e.isSymlink = false
        e.symlinkTarget = ""
        e.hidden = false
        e.size = 0
        return e
    }

    /// An absolute link target inside a root is rewritten to the drive's path; one outside every
    /// root is served as the item it points at (the phone follows it).
    private func presentLink(_ e: TFSEntry, roots: [TFSVirtualNode]) -> TFSEntry {
        guard e.isSymlink, e.symlinkTarget.hasPrefix("/") else { return e }
        var out = e
        let target = PathUtil.canonical(e.symlinkTarget)
        for r in roots where r.isReal {
            let base = PathUtil.canonical(r.realPath)
            if target == base { out.symlinkTarget = "/" + r.name; return out }
            let prefix = base == "/" ? "/" : base + "/"
            if target.hasPrefix(prefix) {
                out.symlinkTarget = "/" + r.name + "/" + target.dropFirst(prefix.count)
                return out
            }
        }
        out.isSymlink = false
        out.symlinkTarget = ""
        return out
    }

    private enum Step { case folder(TFSVirtualNode), leaf(TFSVirtualNode), notFound }

    private func walk(root: TFSVirtualNode, rest: [String]) -> Step {
        var node = root
        var i = 0
        var prefix = "/" + root.name
        if !rest.isEmpty {
            for depth in stride(from: rest.count, through: 1, by: -1) {
                let candidate = prefix + "/" + rest[0..<depth].joined(separator: "/")
                if let hit = cachedNode(candidate) {
                    node = hit
                    i = depth
                    prefix = candidate
                    break
                }
            }
        }
        while i < rest.count {
            guard node.isDir else { return .notFound }
            let (status, kids) = virtual.children(of: node.handle)
            guard status == .ok else { return .notFound }
            cacheChildren(prefix, kids)
            guard let child = kids.first(where: { $0.name == rest[i] }) else { return .notFound }
            node = child
            prefix += "/" + rest[i]
            i += 1
        }
        return node.isDir ? .folder(node) : .leaf(node)
    }

    private func listVirtual(_ node: TFSVirtualNode, at path: String) -> (TFSStatus, [TFSEntry]) {
        let (status, kids) = virtual.children(of: node.handle)
        if status == .ok { cacheChildren(path, kids) }
        return (status, status == .ok ? kids.map(\.entry) : [])
    }

    private func listReal(_ realPath: String) -> (TFSStatus, [TFSEntry]) {
        let (status, entries) = real.enumerate(realPath)
        guard status == .ok, entries.contains(where: \.isSymlink) else { return (status, entries) }
        let roots = virtual.roots()
        return (status, entries.map { presentLink($0, roots: roots) })
    }

    public func enumerate(_ path: String) -> (TFSStatus, [TFSEntry]) {
        switch resolve(path) {
        case .top:
            return (.ok, virtual.roots().map(rootEntry))
        case .root(let node):
            if node.unavailable { return (.accessDenied, []) }
            if node.isReal { return listReal(node.realPath) }
            return listVirtual(node, at: "/" + node.name)
        case .real(let p):
            return listReal(p)
        case .virtual(let root, let rest):
            switch walk(root: root, rest: rest) {
            case .notFound, .leaf: return (.notFound, [])
            case .folder(let node): return listVirtual(node, at: "/" + ([root.name] + rest).joined(separator: "/"))
            }
        case .none:
            return (.notFound, [])
        }
    }

    public func stat(_ path: String) -> (TFSStatus, TFSEntry?) {
        switch resolve(path) {
        case .top:
            return (.ok, TFSEntry(name: "/", isDir: true, readOnly: true))
        case .root(let node):
            return (.ok, rootEntry(node))
        case .real(let p):
            let (status, e) = real.stat(p)
            return (status, e.map { presentLink($0, roots: virtual.roots()) })
        case .virtual(let root, let rest):
            switch walk(root: root, rest: rest) {
            case .notFound: return (.notFound, nil)
            case .folder(let n): return (.ok, n.entry)
            case .leaf(let n):
                var e = n.entry
                // unknown listing size: ask for the exact one so the PC does not open an empty file
                if n.size == 0, let exact = virtual.leafSize(n.handle) { e.size = exact }
                return (.ok, e)
            }
        case .none:
            return (.notFound, nil)
        }
    }

    public func read(_ path: String, offset: UInt64, length: UInt32) -> (TFSStatus, [UInt8]) {
        switch resolve(path) {
        case .top, .root: return (.accessDenied, [])
        case .real(let p): return real.read(p, offset: offset, length: length)
        case .none: return (.notFound, [])
        case .virtual(let root, let rest):
            switch walk(root: root, rest: rest) {
            case .notFound: return (.notFound, [])
            case .folder: return (.accessDenied, [])
            case .leaf(let n):
                let (status, bytes) = virtual.readLeaf(n.handle, offset: offset, length: length)
                guard status == .ok else { return (status, []) }
                // cfapi rejects a read longer than the placeholder's declared size: never over-return
                let size = n.size == 0 ? (virtual.leafSize(n.handle) ?? 0) : n.size
                if offset >= size { return (.ok, []) }
                let allowed = Int(min(UInt64(bytes.count), size - offset))
                return (.ok, allowed == bytes.count ? bytes : Array(bytes.prefix(allowed)))
            }
        }
    }

    /// The real path behind a drive path, for streamed reads and watches; nil for library items.
    public func streamPath(_ path: String) -> String? {
        switch resolve(path) {
        case .root(let node) where node.isReal: return real.streamPath(node.realPath)
        case .real(let p): return real.streamPath(p)
        default: return nil
        }
    }

    public func deviceInfo() -> TFSDeviceInfo? { real.deviceInfo() }

    /// Writes reach only paths below a real root. The root and its entries are fixed.
    private func writable(_ path: String) -> String? {
        if case .real(let p) = resolve(path) { return p }
        return nil
    }

    public func create(_ path: String, directory: Bool) -> TFSStatus {
        guard let p = writable(path) else { return .accessDenied }
        return real.create(p, directory: directory)
    }
    public func write(_ path: String, offset: UInt64, data: [UInt8]) -> (TFSStatus, UInt64) {
        guard let p = writable(path) else { return (.accessDenied, 0) }
        return real.write(p, offset: offset, data: data)
    }
    public func write(_ path: String, offset: UInt64, bytes: UnsafeRawBufferPointer) -> (TFSStatus, UInt64) {
        guard let p = writable(path) else { return (.accessDenied, 0) }
        return real.write(p, offset: offset, bytes: bytes)
    }
    public func truncate(_ path: String, size: UInt64) -> TFSStatus {
        guard let p = writable(path) else { return .accessDenied }
        return real.truncate(p, size: size)
    }
    public func delete(_ path: String) -> TFSStatus {
        guard let p = writable(path) else { return .accessDenied }
        return real.delete(p)
    }
    public func rename(_ from: String, to: String) -> TFSStatus {
        guard let a = writable(from), let b = writable(to) else { return .accessDenied }
        return real.rename(a, to: b)
    }
    public func setAttributes(_ path: String, modified: UInt64, flags: UInt8) -> TFSStatus {
        guard let p = writable(path) else { return .accessDenied }
        return real.setAttributes(p, modified: modified, flags: flags)
    }

    public func icon(_ path: String) -> (status: TFSStatus, icon: TFSIcon, png: [UInt8])? {
        switch resolve(path) {
        case .top: return (.ok, .folder, [])
        case .root(let node): return (.ok, node.icon, [])
        case .real(let p): return real.icon(p)
        case .none: return (.notFound, .generic, [])
        case .virtual(let root, let rest):
            switch walk(root: root, rest: rest) {
            case .notFound: return (.notFound, .generic, [])
            case .folder(let n), .leaf(let n): return (.ok, n.icon, [])
            }
        }
    }
}

enum TFSTreePath {
    static func normalize(_ p: String) -> String { p.isEmpty ? "/" : PathUtil.standardize(p) }
    static func join(_ dir: String, _ name: String) -> String { dir == "/" ? "/" + name : dir + "/" + name }
}

extension FilesBackend {
    /// BFS, parents before children; symlinks are leaves. Guards cycles, depth, children per
    /// directory and total directories. `emit` returns false to abort. false when capped or aborted.
    public func walkTree(root: String,
                         maxDepth: Int = 64, maxChildren: Int = 20000, maxDirs: Int = 100000,
                         emit: (_ dir: String, _ entries: [TFSEntry], _ partial: Bool) -> Bool) -> Bool {
        var complete = true
        var visited = Set<String>()
        var queue: [(path: String, depth: Int)] = [(TFSTreePath.normalize(root), 0)]
        var head = 0   // removeFirst would move the whole frontier per folder
        var dirs = 0
        while head < queue.count {
            let (dir, depth) = queue[head]
            head += 1
            if head >= 4096 && head * 2 >= queue.count {
                queue.removeFirst(head)
                head = 0
            }
            guard visited.insert(PathUtil.canonical(dir)).inserted else { continue }   // cycle / alias guard
            if dirs >= maxDirs { complete = false; break }
            dirs += 1
            let (status, all) = enumerate(dir)
            guard status == .ok else { continue }  // unreadable: already a leaf in its parent
            var entries = all
            var partial = false
            if entries.count > maxChildren {
                entries = Array(entries.prefix(maxChildren)); partial = true; complete = false
            }
            if !emit(dir, entries, partial) { return false }
            if depth >= maxDepth {
                if entries.contains(where: { $0.isDir && !$0.isSymlink }) { complete = false }
                continue
            }
            for e in entries where e.isDir && !e.isSymlink {
                queue.append((TFSTreePath.join(dir, e.name), depth + 1))
            }
        }
        return complete
    }
}
