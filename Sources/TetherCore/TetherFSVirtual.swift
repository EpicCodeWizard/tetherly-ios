import Foundation

// Virtual folders in the TetherFS mirror (Tether-Libraries, Tether-Locations). The router sends
// paths under the virtual roots to a source and everything else to the real backend.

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

    public init(name: String, isDir: Bool, isSymlink: Bool = false, symlinkTarget: String = "",
                size: UInt64 = 0, created: UInt64 = 0, modified: UInt64 = 0,
                accessed: UInt64 = 0, changed: UInt64 = 0, hidden: Bool = false,
                icon: TFSIcon = .generic, handle: String = "") {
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
    }

    public var entry: TFSEntry {
        TFSEntry(name: name, isDir: isDir, isSymlink: isSymlink, readOnly: true, hidden: hidden,
                 symlinkTarget: symlinkTarget, size: isDir ? 0 : size,
                 created: created, modified: modified, accessed: accessed, changed: changed)
    }
}

public protocol TetherFSVirtualSource: Sendable {
    /// Injected at "/"; names must be stable.
    func roots() -> [TFSVirtualNode]
    func children(of handle: String) -> (TFSStatus, [TFSVirtualNode])
    func readLeaf(_ handle: String, offset: UInt64, length: UInt32) -> (TFSStatus, [UInt8])
    /// Exact size of a leaf listed as 0 (an iCloud-only photo). May fetch the content, so only asked
    /// on STAT or READ, never while listing.
    func leafSize(_ handle: String) -> UInt64?
}

extension TetherFSVirtualSource {
    public func leafSize(_ handle: String) -> UInt64? { nil }
}

public final class TetherFSRouter: TetherFSBackend, @unchecked Sendable {
    private let real: TetherFSBackend
    private let virtual: TetherFSVirtualSource

    public init(real: TetherFSBackend, virtual: TetherFSVirtualSource) {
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

    // root names are stable, so real paths are told apart without building the root nodes
    private lazy var rootNames: Set<String> = Set(virtual.roots().map(\.name))
    private let rootNamesLock = NSLock()

    private func isRootName(_ name: Substring) -> Bool {
        rootNamesLock.lock(); defer { rootNamesLock.unlock() }
        return rootNames.contains(String(name))
    }

    private func firstSegment(_ path: String) -> Substring? {
        let s = path.drop { $0 == "/" }
        guard !s.isEmpty else { return nil }
        return s.prefix { $0 != "/" }
    }

    private func rootNode(_ name: String) -> TFSVirtualNode? {
        guard isRootName(Substring(name)) else { return nil }
        return virtual.roots().first { $0.name == name }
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

    public func enumerate(_ path: String) -> (TFSStatus, [TFSEntry]) {
        if let f = firstSegment(path), isRootName(f), let root = rootNode(String(f)) {
            let segs = segments(path)
            switch walk(root: root, rest: Array(segs.dropFirst())) {
            case .notFound, .leaf: return (.notFound, [])
            case .folder(let node):
                let (status, kids) = virtual.children(of: node.handle)
                if status == .ok { cacheChildren(PathUtil.standardize(path), kids) }
                return (status, status == .ok ? kids.map(\.entry) : [])
            }
        }
        var (status, entries) = real.enumerate(path)
        if status == .ok, firstSegment(path) == nil {   // "/" also shows the virtual roots
            entries.append(contentsOf: virtual.roots().map(\.entry))
        }
        return (status, entries)
    }

    public func stat(_ path: String) -> (TFSStatus, TFSEntry?) {
        if let f = firstSegment(path), isRootName(f), let root = rootNode(String(f)) {
            let segs = segments(path)
            switch walk(root: root, rest: Array(segs.dropFirst())) {
            case .notFound: return (.notFound, nil)
            case .folder(let n): return (.ok, n.entry)
            case .leaf(let n):
                var e = n.entry
                // unknown listing size: ask for the exact one so the PC does not open an empty file
                if n.size == 0, let exact = virtual.leafSize(n.handle) { e.size = exact }
                return (.ok, e)
            }
        }
        return real.stat(path)
    }

    public func read(_ path: String, offset: UInt64, length: UInt32) -> (TFSStatus, [UInt8]) {
        if let f = firstSegment(path), isRootName(f), let root = rootNode(String(f)) {
            let segs = segments(path)
            switch walk(root: root, rest: Array(segs.dropFirst())) {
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
        return real.read(path, offset: offset, length: length)
    }

    public func streamPath(_ path: String) -> String? {
        if let first = firstSegment(path), isRootName(first) { return nil }   // library leaves
        return real.streamPath(path)
    }

    public func deviceInfo() -> TFSDeviceInfo? { real.deviceInfo() }

    private func isVirtual(_ path: String) -> Bool {
        guard let first = firstSegment(path) else { return false }
        return isRootName(first)
    }

    // Virtual trees are read-only. Real paths, including a location's target, write through and
    // the iOS sandbox decides.
    public func create(_ path: String, directory: Bool) -> TFSStatus {
        isVirtual(path) ? .accessDenied : real.create(path, directory: directory)
    }
    public func write(_ path: String, offset: UInt64, data: [UInt8]) -> (TFSStatus, UInt64) {
        isVirtual(path) ? (.accessDenied, 0) : real.write(path, offset: offset, data: data)
    }
    public func write(_ path: String, offset: UInt64, bytes: UnsafeRawBufferPointer) -> (TFSStatus, UInt64) {
        isVirtual(path) ? (.accessDenied, 0) : real.write(path, offset: offset, bytes: bytes)
    }
    public func truncate(_ path: String, size: UInt64) -> TFSStatus {
        isVirtual(path) ? .accessDenied : real.truncate(path, size: size)
    }
    public func delete(_ path: String) -> TFSStatus {
        isVirtual(path) ? .accessDenied : real.delete(path)
    }
    public func rename(_ from: String, to: String) -> TFSStatus {
        (isVirtual(from) || isVirtual(to)) ? .accessDenied : real.rename(from, to: to)
    }
    public func setAttributes(_ path: String, modified: UInt64, flags: UInt8) -> TFSStatus {
        isVirtual(path) ? .accessDenied : real.setAttributes(path, modified: modified, flags: flags)
    }

    public func icon(_ path: String) -> (status: TFSStatus, icon: TFSIcon, png: [UInt8])? {
        if let f = firstSegment(path), isRootName(f), let root = rootNode(String(f)) {
            let segs = segments(path)
            switch walk(root: root, rest: Array(segs.dropFirst())) {
            case .notFound: return (.notFound, .generic, [])
            case .folder(let n), .leaf(let n): return (.ok, n.icon, [])
            }
        }
        return real.icon(path)
    }
}

enum TFSTreePath {
    static func normalize(_ p: String) -> String { p.isEmpty ? "/" : PathUtil.standardize(p) }
    static func join(_ dir: String, _ name: String) -> String { dir == "/" ? "/" + name : dir + "/" + name }
}

extension TetherFSBackend {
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
