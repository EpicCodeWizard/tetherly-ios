import Foundation
import TetherCore

/// Thread-safe, disk-backed access cache; the source of truth for folder styling.
final class AccessStore: @unchecked Sendable {
    /// Bump to force the full probe again. Reinstalling with xtool keeps the container and its cache.
    static let schemaVersion = 2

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

    var isComplete: Bool { lock.lock(); defer { lock.unlock() }; return cache.complete }
    var recordCount: Int { lock.lock(); defer { lock.unlock() }; return cache.count }
    var builtAt: Date? { lock.lock(); defer { lock.unlock() }; return cache.builtAt }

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

    /// Call after load, after a probe, and after a location grants or drops a subtree.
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

    /// Cache hit, or a live probe that is stored. A probed path is not probed again until a rescan.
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

    func markComplete() {
        lock.lock(); cache.complete = true; cache.builtAt = Date(); dirty = true; lock.unlock()
        save(force: true)
    }

    func clearAll(osVersion: String) {
        lock.lock(); cache = AccessCache(osVersion: osVersion, schema: AccessStore.schemaVersion); dirty = true; lock.unlock()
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


    func fullProbe(roots: [String], progress: (Int, Int) -> Void, cancelled: () -> Bool) {
        walk(roots: roots, incremental: false, progress: progress, cancelled: cancelled)
        lock.lock(); cache.complete = true; cache.builtAt = Date(); dirty = true; lock.unlock()
        rebuildDerived()
        save(force: true)
    }

    func incrementalProbe(roots: [String], progress: (Int, Int) -> Void, cancelled: () -> Bool) {
        walk(roots: roots, incremental: true, progress: progress, cancelled: cancelled)
        rebuildDerived()
        save(force: true)
    }

    func cachedChildren(_ path: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return index[PathUtil.canonical(path)] ?? []
    }

    private func walk(roots: [String], incremental: Bool, progress: (Int, Int) -> Void, cancelled: () -> Bool) {
        var stack = roots.map { PathUtil.standardize($0) }
        var seen = Set<String>()
        var n = 0
        // each folder's cached entries, built once: a scan of every record per folder made the
        // walk quadratic (a minute of full CPU on a large cache, and iOS kills the app for it)
        let cachedKids: [String: [String]] = incremental ? childIndex() : [:]
        while let dir = stack.popLast() {
            if cancelled() { break }
            if !seen.insert(dir).inserted { continue }
            let rec: AccessRecord
            if incremental, let hit = cached(dir) {
                rec = hit
            } else {
                rec = state(dir)
            }
            n += 1
            // discovered = handled + queued; grows as subfolders are found
            if n % 120 == 0 { progress(n, n + stack.count); save() }
            guard rec.isDirectory, !rec.blocked else { continue }
            let (kids, err) = PathProbe.children(dir)
            if err != 0 { continue }
            if incremental {
                let present = Set(kids.map { $0.name })
                for stale in cachedKids[dir] ?? [] where !present.contains(leaf(stale, under: dir)) {
                    remove(stale)
                }
            }
            for k in kids {
                let path = dir == "/" ? "/" + k.name : dir + "/" + k.name
                if k.isDirectory {
                    stack.append(path)
                } else if cached(path) == nil, !PathProbe.isReadable(path) {
                    // only denied files need a record
                    put(path, PathProbe.probe(path, sampleFiles: 0).record)
                }
            }
        }
        progress(n, n)
    }

    /// Every cached path under its parent folder (the same keys `AccessCache.children` finds).
    private func childIndex() -> [String: [String]] {
        lock.lock(); defer { lock.unlock() }
        var out: [String: [String]] = [:]
        for key in cache.records.keys {
            guard let slash = key.lastIndex(of: "/") else { continue }
            let parent = slash == key.startIndex ? "/" : String(key[..<slash])
            guard parent != key else { continue }
            out[parent, default: []].append(key)
        }
        return out
    }

    private func leaf(_ path: String, under dir: String) -> String {
        let base = dir == "/" ? "/" : dir + "/"
        return String(path.dropFirst(base.count))
    }
}
