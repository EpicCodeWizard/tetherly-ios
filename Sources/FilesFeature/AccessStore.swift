import Foundation
import FilesCore

/// Thread-safe, disk-backed access cache; the source of truth for folder styling.
final class AccessStore: @unchecked Sendable {
    /// Bump to drop the saved records. Reinstalling with xtool keeps the container and its cache.
    /// 3: records are probed per folder on demand, never by a system-wide walk.
    static let schemaVersion = 3

    private let url: URL
    private let lock = NSLock()
    private var cache: AccessCache
    private var dirty = false
    private var lastSave = Date.distantPast
    // derived indexes, so opening a folder is an O(1) cache read
    private var index: [String: [String]] = [:]
    private var reachableDirs: Set<String> = []

    init(url: URL) {
        self.url = url
        self.cache = AccessCache(schema: AccessStore.schemaVersion)
    }

    /// Heavy (large JSON decode, index rebuild): call off the main thread.
    func load(osVersion: String) {
        var loaded = (try? Data(contentsOf: url))
            .flatMap { data -> AccessCache? in
                let dec = JSONDecoder()
                dec.dateDecodingStrategy = .iso8601
                return try? dec.decode(AccessCache.self, from: data)
            } ?? AccessCache(osVersion: osVersion, schema: AccessStore.schemaVersion)
        if loaded.schema != AccessStore.schemaVersion {
            loaded = AccessCache(osVersion: osVersion, schema: AccessStore.schemaVersion)
        }
        loaded.adopt(osVersion: osVersion)
        loaded.schema = AccessStore.schemaVersion
        lock.lock(); cache = loaded; lock.unlock()
        rebuildDerived()
    }

    var recordCount: Int { lock.lock(); defer { lock.unlock() }; return cache.count }

    func cached(_ path: String) -> AccessRecord? {
        lock.lock(); defer { lock.unlock() }
        return cache.get(path)
    }

    func isReachable(_ path: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return reachableDirs.contains(PathUtil.canonical(path))
    }

    func hasReadableDescendant(_ path: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return cache.hasReadableDescendant(path)
    }

    /// Call after load and after a location grants or drops a subtree.
    func rebuildDerived() {
        lock.lock()
        var idx = [String: [String]]()
        var reach = Set<String>()
        for (key, rec) in cache.records {
            let parent = PathUtil.canonical(PathUtil.parent(key))
            // "/" is its own parent
            if parent != PathUtil.canonical(key) { idx[parent, default: []].append(key) }
            if rec.status == .readable || rec.status == .listOnly {
                var p = PathUtil.canonical(key)
                while true {
                    let inserted = reach.insert(p).inserted
                    if !inserted || p == "/" { break }
                    p = PathUtil.parent(p)
                }
            }
        }
        index = idx
        reachableDirs = reach
        lock.unlock()
    }

    /// Cache hit, or a live probe that is stored.
    @discardableResult
    func state(_ path: String) -> AccessRecord {
        if let r = cached(path) { return r }
        let r = PathProbe.probe(path).record
        lock.lock(); cache.set(path, r); dirty = true; lock.unlock()
        return r
    }

    func put(_ path: String, _ record: AccessRecord) {
        lock.lock(); cache.set(path, record); dirty = true; lock.unlock()
    }

    func remove(_ path: String) {
        lock.lock(); cache.remove(path); dirty = true; lock.unlock()
    }

    /// Cheap per-write forget; `subtree` false drops only the path's own record.
    func forget(_ path: String, subtree: Bool = true) {
        lock.lock()
        if subtree { cache.removeSubtree(path) } else { cache.remove(path) }
        dirty = true
        lock.unlock()
    }

    /// A cached "missing" is never final: re-probe it live once.
    func liveState(_ path: String) -> AccessRecord {
        let r = state(path)
        guard r.status == .missing else { return r }
        let fresh = PathProbe.probe(path).record
        if fresh.status != .missing { put(path, fresh) }
        return fresh
    }

    func dropSubtree(_ path: String) {
        lock.lock(); cache.removeSubtree(path); dirty = true; lock.unlock()
        rebuildDerived()
        save(force: true)
    }

    func save(force: Bool = false) {
        lock.lock()
        let should = dirty && (force || Date().timeIntervalSince(lastSave) > 2)
        let snapshot = should ? cache : nil
        if should { dirty = false; lastSave = Date() }
        lock.unlock()
        guard let snapshot else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            try enc.encode(snapshot).write(to: url, options: .atomic)
        } catch {
            log.error("Access cache save failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func cachedChildren(_ path: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return index[PathUtil.canonical(path)] ?? []
    }
}
