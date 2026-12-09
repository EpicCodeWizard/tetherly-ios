import DataLink
import Foundation
import TetherlyKit
import UIKit
import TetherCore

/// Serves the real filesystem to the Windows mirror, matching the browser's default view:
/// phantoms are dropped and items the app hides are served marked hidden.
final class TetherFSAppBackend: TetherFSBackend, @unchecked Sendable {
    private let access: AccessStore
    private let deviceName: String
    private let lock = NSLock()
    private var roots: Set<String>

    init(access: AccessStore, grantedRoots: Set<String>, deviceName: String) {
        self.access = access
        self.roots = grantedRoots
        self.deviceName = deviceName
    }

    func setGrantedRoots(_ r: Set<String>) { lock.lock(); roots = r; lock.unlock() }
    private func grantedRoots() -> Set<String> { lock.lock(); defer { lock.unlock() }; return roots }

    /// UIDevice.name is masked to "iPhone" on iOS 16+ without an entitlement a free Apple ID can't
    /// sign; the Bonjour host name carries the real name.
    static func resolvedDeviceName() -> String {
        var host = ProcessInfo.processInfo.hostName
        if host.hasSuffix(".local") { host.removeLast(6) }
        if !host.isEmpty && host.lowercased() != "localhost" { return host }
        return UIDevice.current.name
    }

    func deviceInfo() -> TFSDeviceInfo? {
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey,
                                         .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey]
        let v = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: keys)
        let total = UInt64(max(0, v?.volumeTotalCapacity ?? 0))
        // exact available capacity, as Storage and Finder show (...ForImportantUsage reads GBs high);
        // re-read on every call because the host polls it
        let free: UInt64
        if let exact = v?.volumeAvailableCapacity {
            free = UInt64(max(0, exact))
        } else {
            free = UInt64(max(0, v?.volumeAvailableCapacityForImportantUsage ?? 0))
        }
        return TFSDeviceInfo(name: deviceName, totalCapacity: total, freeCapacity: free)
    }

    func enumerate(_ path: String) -> (TFSStatus, [TFSEntry]) {
        let p = PathUtil.standardize(path.isEmpty ? "/" : path)
        let probe = access.liveState(p)
        if probe.status == .missing { return (.notFound, []) }
        // serve only children that exist, and carry the default-view hide decision in `hidden`
        let listing = FileSystem.list(url: URL(fileURLWithPath: p), store: access, grantedRoots: grantedRoots()) { _ in .home }
        var out: [TFSEntry] = []
        out.reserveCapacity(listing.entries.count)
        for e in listing.entries {
            let childPath = e.filePath ?? e.id
            if let meta = TFSFileMeta.servedEntry(realPath: childPath, name: e.name, appHidden: e.inaccessible) {
                out.append(meta)
            }
        }
        return (.ok, out)
    }

    func stat(_ path: String) -> (TFSStatus, TFSEntry?) {
        let p = PathUtil.standardize(path.isEmpty ? "/" : path)
        let name = p == "/" ? "/" : (p as NSString).lastPathComponent
        if let meta = TFSFileMeta.entry(realPath: p, name: name) { return (.ok, meta) }
        // can't stat it: the probe tells missing from blocked
        let probe = access.liveState(p)
        if probe.status == .missing { return (.notFound, nil) }
        return (.ok, TFSEntry(name: name, isDir: probe.isDirectory, isSymlink: probe.isSymlink,
                              readOnly: true, hidden: name.hasPrefix("."),
                              size: probe.isDirectory ? 0 : UInt64(max(0, probe.size))))
    }

    func read(_ path: String, offset: UInt64, length: UInt32) -> (TFSStatus, [UInt8]) {
        TFSFileMeta.bytes(realPath: PathUtil.standardize(path.isEmpty ? "/" : path), offset: offset, length: length)
    }

    func streamPath(_ path: String) -> String? { PathUtil.standardize(path.isEmpty ? "/" : path) }

    // writes: try the op and let the sandbox decide, no pre-guessing
    private func std(_ path: String) -> String { PathUtil.standardize(path.isEmpty ? "/" : path) }
    // Each change through the PC's drive drops the cached probes it touched. `subtree` scans
    // for records under the path, which only a delete, rename or new folder can leave.
    private func touched(_ status: TFSStatus, subtree: Bool, _ paths: String...) -> TFSStatus {
        if status == .ok {
            for p in paths {
                access.forget(p, subtree: subtree)
                access.forget((p as NSString).deletingLastPathComponent, subtree: false)
            }
        }
        return status
    }
    func create(_ path: String, directory: Bool) -> TFSStatus {
        touched(TFSFileMeta.createItem(realPath: std(path), directory: directory), subtree: directory, std(path))
    }
    func write(_ path: String, offset: UInt64, data: [UInt8]) -> (TFSStatus, UInt64) { TFSFileMeta.writeBytes(realPath: std(path), offset: offset, data: data) }
    func write(_ path: String, offset: UInt64, bytes: UnsafeRawBufferPointer) -> (TFSStatus, UInt64) { TFSFileMeta.writeBytes(realPath: std(path), offset: offset, bytes: bytes) }
    func truncate(_ path: String, size: UInt64) -> TFSStatus { TFSFileMeta.truncateItem(realPath: std(path), size: size) }
    func delete(_ path: String) -> TFSStatus { touched(TFSFileMeta.deleteItem(realPath: std(path)), subtree: true, std(path)) }
    func rename(_ from: String, to: String) -> TFSStatus {
        touched(TFSFileMeta.renameItem(from: std(from), to: std(to)), subtree: true, std(from), std(to))
    }
    func setAttributes(_ path: String, modified: UInt64, flags: UInt8) -> TFSStatus { TFSFileMeta.setAttributes(realPath: std(path), modified: modified, flags: flags) }

    func icon(_ path: String) -> (status: TFSStatus, icon: TFSIcon, png: [UInt8])? {
        let p = std(path)
        let name = p == "/" ? "/" : (p as NSString).lastPathComponent
        let isDir = TFSFileMeta.entry(realPath: p, name: name)?.isDir ?? false
        let kind = name.hasSuffix(".app") ? IconKind.executable : FileTypes.describe(name: name, isFolder: isDir).icon
        return (.ok, TFSIcon.from(kind), [])
    }
}

/// Every case carries the leaf's exact declared size, so a read can never exceed it.
enum TFSLeafContent: Sendable { case data([UInt8]); case file(URL); case growing(TFSGrowingLeaf) }

/// One buffer per leaf for the size at ENUMERATE/STAT and the bytes at READ, so they never
/// differ. Keyed by stable handle, short TTL, LRU-bounded.
final class TFSLeafCache: @unchecked Sendable {
    struct Entry { let content: TFSLeafContent; let size: UInt64; let at: Date }
    private let lock = NSLock()
    private var map: [String: Entry] = [:]
    private var order: [String] = []
    private let ttl: TimeInterval = 600
    private let cap = 1024
    private let maxDataBytes: UInt64 = 128 << 20  // in-memory leaves
    private var dataBytes: UInt64 = 0

    private func bytes(_ e: Entry) -> UInt64 {
        switch e.content {
        case .data(let d): return UInt64(d.count)
        case .growing(let g): return g.memoryBudget
        case .file: return 0
        }
    }

    func get(_ key: String) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        guard let e = map[key] else { return nil }
        if Date().timeIntervalSince(e.at) > ttl {
            dataBytes -= bytes(e); map[key] = nil
            if let i = order.lastIndex(of: key) { order.remove(at: i) }
            return nil
        }
        // LRU: a file read in 4 MB chunks across connections must not be evicted between chunks
        if order.last != key, let i = order.lastIndex(of: key) { order.remove(at: i); order.append(key) }
        return e
    }
    func put(_ key: String, _ e: Entry) {
        lock.lock(); defer { lock.unlock() }
        if let old = map[key] { dataBytes -= bytes(old) } else { order.append(key) }
        map[key] = e
        dataBytes += bytes(e)
        while order.count > cap || (dataBytes > maxDataBytes && order.count > 1) {
            let k = order.removeFirst()
            if k == key { order.append(k); continue }
            if let gone = map[k] { dataBytes -= bytes(gone) }
            map[k] = nil
        }
    }
    func removeAll() { lock.lock(); map.removeAll(); order.removeAll(); dataBytes = 0; lock.unlock() }
    func remove(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        guard let e = map[key] else { return }
        dataBytes -= bytes(e); map[key] = nil
        if let i = order.lastIndex(of: key) { order.remove(at: i) }
    }
}

/// Runs the app's main-actor listing and export code for the socket threads, blocking until done.
final class TetherFSVirtualBridge: @unchecked Sendable {
    weak var model: AppModel?
    private let cache = TFSLeafCache()
    init(model: AppModel) { self.model = model }

    // Coalesced, short-lived folder listings: overlapping asks for a large photo folder each
    // cost seconds and the pile-up got the app killed. One per folder at a time, reused for `listTTL`.
    private let listLock = NSLock()
    private var listCache: [String: (at: Date, value: (TFSStatus, [TFSVirtualNode]))] = [:]
    private var inFlight: [String: DispatchGroup] = [:]
    private let listTTL: TimeInterval = 60

    func forget(_ handle: String) { cache.remove(handle) }

    func invalidate() {
        cache.removeAll()
        listLock.lock(); listCache.removeAll(); listLock.unlock()
    }

    /// Leaf handles carry a stable identity ("V:<key>" or "P:<path>"), never a display name.
    /// Each leaf's size is the exact byte count a read returns.
    func children(of handle: String) -> (TFSStatus, [TFSVirtualNode]) {
        while true {
            listLock.lock()
            if let hit = listCache[handle], Date().timeIntervalSince(hit.at) < listTTL {
                listLock.unlock()
                return hit.value
            }
            if let running = inFlight[handle] {
                listLock.unlock()
                running.wait()
                continue // pick up its result (or run it ourselves if it failed)
            }
            let group = DispatchGroup()
            group.enter()
            inFlight[handle] = group
            listLock.unlock()

            let result = listChildren(of: handle)

            listLock.lock()
            inFlight[handle] = nil
            if result.0 == .ok { listCache[handle] = (Date(), result) }
            listLock.unlock()
            group.leave()
            return result
        }
    }

    private func listChildren(of handle: String) -> (TFSStatus, [TFSVirtualNode]) {
        runOnMain { model -> (TFSStatus, [TFSVirtualNode]) in
            guard let address = model.mirrorAddress(forHandle: handle) else { return (.notFound, []) }
            let listing = await model.mirrorListing(address)
            var nodes: [TFSVirtualNode] = []
            for e in listing.entries {
                if e.denied != nil { continue }   // "Not available" placeholders / unresolved locations
                let created = e.created.map { TFSTime.ticks(from: $0) } ?? 0
                let modified = e.modified.map { TFSTime.ticks(from: $0) } ?? created
                let hidden = e.isHidden || e.inaccessible
                let icon = TFSIcon.from(e.icon)
                func node(_ size: UInt64, _ leafHandle: String, dir: Bool) -> TFSVirtualNode {
                    TFSVirtualNode(name: e.name, isDir: dir, size: size, created: created, modified: modified,
                                   accessed: modified, changed: modified, hidden: hidden, icon: icon, handle: leafHandle)
                }
                if e.isFolder, case .address(let a) = e.target {
                    if address == .locations {
                        // a location is a symlink to its real path, so Windows makes a reparse point, not a placeholder
                        let target = model.book.filePath(a) ?? e.note ?? ""
                        nodes.append(TFSVirtualNode(name: e.name, isDir: true, isSymlink: true, symlinkTarget: target,
                                                    created: created, modified: modified, accessed: modified,
                                                    changed: modified, hidden: hidden, icon: icon, handle: "F:" + model.book.text(a)))
                    } else {
                        nodes.append(node(0, "F:" + model.book.text(a), dir: true))
                    }
                } else if case .virtual(let key) = e.target {
                    let h = "V:" + key
                    let size: UInt64
                    if let s = e.size, s > 0 { size = UInt64(s) }                  // photo/video resource fileSize
                    else if let c = self.cache.get(h) { size = c.size }
                    else if let d = await model.mirrorVirtualData(key) {           // serialize once, cache it
                        self.cache.put(h, .init(content: .data(Array(d)), size: UInt64(d.count), at: Date()))
                        size = UInt64(d.count)
                    } else { size = 0 }                                            // streamed (music track): size unknown
                    nodes.append(node(size, h, dir: false))
                } else if let p = e.filePath {
                    nodes.append(node(UInt64(max(0, e.size ?? 0)), "P:" + p, dir: false))
                }
            }
            return (.ok, nodes)
        } ?? (.notConnected, [])
    }

    private let produceLock = NSLock()
    private var producing: [String: DispatchGroup] = [:]

    func content(forHandle handle: String) -> (content: TFSLeafContent, size: UInt64)? {
        // the PC reads ahead on several connections: produce once, the others wait
        while true {
            if let c = cache.get(handle) { return (c.content, c.size) }
            produceLock.lock()
            if let running = producing[handle] {
                produceLock.unlock()
                running.wait()
                continue
            }
            let group = DispatchGroup()
            group.enter()
            producing[handle] = group
            produceLock.unlock()
            let result = produce(handle)
            produceLock.lock(); producing[handle] = nil; produceLock.unlock()
            group.leave()
            return result
        }
    }

    private func produce(_ handle: String) -> (content: TFSLeafContent, size: UInt64)? {
        let produced: (TFSLeafContent, UInt64)? = runOnMain { model -> (TFSLeafContent, UInt64)? in
            if handle.hasPrefix("V:") {
                let key = String(handle.dropFirst(2))
                if let d = await model.mirrorVirtualData(key) { return (.data(Array(d)), UInt64(d.count)) }
                // photo or video: streamed, a read is answered once its range is in
                if let leaf = model.mirrorVirtualStream(key) { return (.growing(leaf), leaf.declared) }
                if let url = await model.mirrorVirtualExport(key) { return (.file(url), tfsFileLength(url)) }
                return nil
            }
            if handle.hasPrefix("P:") {
                let path = String(handle.dropFirst(2))
                if let url = await model.mirrorFileExport(path) { return (.file(url), tfsFileLength(url)) }
                return nil
            }
            return nil
        } ?? nil
        guard var (content, size) = produced else { return nil }
        if case .growing(let leaf) = content, size == 0 {
            // no size from the library: the exact one is the streamed length
            guard let n = leaf.finalSize() else { return nil }
            size = n
            content = .growing(leaf)
        }
        cache.put(handle, .init(content: content, size: size, at: Date()))
        return (content, size)
    }

    private func runOnMain<T>(_ work: @escaping @MainActor (AppModel) async -> T) -> T? {
        guard let model else { return nil }
        let box = ResultBox<T>()
        let sem = DispatchSemaphore(value: 0)
        Task { @MainActor in
            box.value = await work(model)
            sem.signal()
        }
        return sem.wait(timeout: .now() + 30) == .timedOut ? nil : box.value
    }

    private final class ResultBox<T>: @unchecked Sendable { var value: T? }
}

private func tfsFileLength(_ url: URL) -> UInt64 {
    ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.uint64Value ?? 0
}

final class TetherFSAppVirtualSource: TetherFSVirtualSource, @unchecked Sendable {
    private let bridge: TetherFSVirtualBridge
    init(bridge: TetherFSVirtualBridge) { self.bridge = bridge }

    func roots() -> [TFSVirtualNode] {
        let now = TFSTime.ticks(from: Date())
        return [
            TFSVirtualNode(name: "Tether-Libraries", isDir: true, created: now, modified: now, accessed: now, changed: now, icon: .libraries, handle: "lib"),
            TFSVirtualNode(name: "Tether-Locations", isDir: true, created: now, modified: now, accessed: now, changed: now, icon: .locations, handle: "loc"),
        ]
    }

    func children(of handle: String) -> (TFSStatus, [TFSVirtualNode]) { bridge.children(of: handle) }

    /// Produces the content once, cached for the read. An iCloud-only photo downloads here.
    func leafSize(_ handle: String) -> UInt64? {
        bridge.content(forHandle: handle)?.size
    }

    func readLeaf(_ handle: String, offset: UInt64, length: UInt32) -> (TFSStatus, [UInt8]) {
        guard let (content, size) = bridge.content(forHandle: handle) else { return (.io, []) }
        let bytes: [UInt8]
        switch content {
        case .data(let d):
            bytes = TFSFileMeta.slice(d, offset: offset, length: length)  // safe clamp
        case .file(let url):
            let (st, b) = TFSFileMeta.bytes(realPath: url.path, offset: offset, length: length)
            guard st == .ok else { return (st, []) }
            bytes = b
        case .growing(let leaf):
            let (st, b) = leaf.read(offset: offset, length: length)
            guard st == .ok else {
                if leaf.isFailed { bridge.forget(handle) }   // the next read starts a fresh stream
                return (st, [])
            }
            bytes = b
        }
        // the router also clamps; log any size and content mismatch
        log.debug("TetherFS read \(handle, privacy: .public) off \(offset) len \(length): declared \(size), returned \(bytes.count)")
        return (.ok, bytes)
    }
}

final class TetherFSService: @unchecked Sendable {
    private let backend: TetherFSAppBackend
    private let bridge: TetherFSVirtualBridge
    private let server: TetherFSServer

    init(access: AccessStore, grantedRoots: Set<String>, model: AppModel) {
        backend = TetherFSAppBackend(access: access, grantedRoots: grantedRoots, deviceName: TetherFSAppBackend.resolvedDeviceName())
        bridge = TetherFSVirtualBridge(model: model)
        // no port is bound: channels come from the data link
        server = TetherFSServer(backend: TetherFSRouter(real: backend, virtual: TetherFSAppVirtualSource(bridge: bridge)))
    }

    /// Measuring switches from UserDefaults: tetherfsReadPath ("pread"; "sendfile" only off iOS),
    /// tetherfsReadAdvise, tetherfsNoCache, tetherfsSocketBufferKB (absent: 4, 2, 1 MB; 0: autotune).
    static func applyTuning(_ d: UserDefaults = .standard) {
        // a stored "sendfile" is ignored where the system forbids the call
        if let p = d.string(forKey: "tetherfsReadPath"), let mode = TFSServerTuning.ReadPath(rawValue: p),
           mode != .sendfile || TFSServerTuning.sendfileAllowed {
            TFSServerTuning.readPath = mode
        }
        if d.object(forKey: "tetherfsReadAdvise") != nil { TFSServerTuning.readAdvise = d.bool(forKey: "tetherfsReadAdvise") }
        TFSServerTuning.noCache = d.bool(forKey: "tetherfsNoCache")
        if d.object(forKey: "tetherfsSocketBufferKB") != nil {
            let kb = d.integer(forKey: "tetherfsSocketBufferKB")
            TFSServerTuning.socketBuffers = kb <= 0 ? [] : [Int32(clamping: kb * 1024)]
        } else {
            TFSServerTuning.socketBuffers = TFSServerTuning.defaultSocketBuffers
        }
    }

    private let statsLock = NSLock()
    private var statsTimer: DispatchSourceTimer?
    private var loggedStart = false

    /// Runs on a utility queue, never on a serving thread.
    private func setStatsRunning(_ on: Bool) {
        statsLock.lock(); defer { statsLock.unlock() }
        if !on { statsTimer?.cancel(); statsTimer = nil; return }
        guard statsTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in self?.logStats() }
        statsTimer = t
        t.resume()
        let b = TFSStageStats.shared.socketBuffers
        log.info("tetherfs socket buffers: send \(b.snd, privacy: .public) receive \(b.rcv, privacy: .public) read path \(TFSServerTuning.readPath.rawValue, privacy: .public)")
    }

    private func logStats() {
        statsLock.lock()
        let first = !loggedStart
        loggedStart = true
        statsLock.unlock()
        if first, let us = TFSStageStats.shared.startToFirstAnswer {
            log.info("tetherfs first request answered \(us / 1000, privacy: .public) ms after start")
        }
        let (stages, bytes) = TFSStageStats.shared.drain()
        guard !stages.isEmpty else { return }
        let text = stages.map { "\($0.name) p50 \($0.p50) p99 \($0.p99) max \($0.max) us n \($0.n)" }.joined(separator: "; ")
        log.info("tetherfs stats: \(bytes / 1024, privacy: .public) KB; \(text, privacy: .public)")
    }

    private let liveLock = NSLock()
    private var live: [ObjectIdentifier: TFSLinkChannel] = [:]

    func start() {
        TetherFSServer.onConnectionEnd = { why in
            log.info("tetherfs connection ended: \(why, privacy: .public)")
        }
        TetherFSService.applyTuning()
        server.onClientCountChanged = { [weak self] count in
            self?.setStatsRunning(count > 0)
            Task { @MainActor in DriveLink.shared.update(channels: count) }
        }
        DataLink.shared.register(DriveLink.service, highBandwidth: false) { [weak self] channel in
            guard let self else { channel.close(); return }
            self.serve(channel)
        }
        log.info("TetherFS serving the data link's \(DriveLink.service, privacy: .public) service")
    }

    /// One PC lane per channel, on its own thread: the server's I/O blocks.
    private func serve(_ channel: DataChannel) {
        let link = TFSLinkChannel(channel)
        let id = ObjectIdentifier(link)
        liveLock.lock(); live[id] = link; liveLock.unlock()
        let srv = server
        let t = Thread { [weak self] in
            srv.serve(channel: link)
            channel.close()
            guard let self else { return }
            self.liveLock.lock(); self.live[id] = nil; self.liveLock.unlock()
        }
        t.name = "tetherfs.link"
        // above crawler and photo sizing, below camera and microphone
        t.qualityOfService = .userInitiated
        t.start()
    }

    func stop() {
        DataLink.shared.unregister(DriveLink.service)
        server.stop()
        liveLock.lock(); let open = Array(live.values); live.removeAll(); liveLock.unlock()
        // a lane blocked on a receive ends when its channel closes
        open.forEach { $0.channel.close() }
        setStatsRunning(false)
    }

    func updateGrantedRoots(_ roots: Set<String>) { backend.setGrantedRoots(roots); bridge.invalidate() }
}

/// TetherFS's blocking byte stream over a data link channel. Only for plain threads: it waits
/// on a semaphore for the channel's async calls.
final class TFSLinkChannel: TFSChannel, @unchecked Sendable {
    let channel: DataChannel
    private var buf: [UInt8] = []
    private var pos = 0

    init(_ channel: DataChannel) { self.channel = channel }

    func recvAll(_ n: Int) -> [UInt8]? {
        guard n > 0 else { return [] }
        while buf.count - pos < n {
            let ch = channel
            guard case .success(let got) = block({ try await ch.receive() }), let d = got else { return nil }
            if pos == buf.count { buf.removeAll(keepingCapacity: true); pos = 0 }
            buf.append(contentsOf: d)
        }
        let out = Array(buf[pos..<(pos + n)])
        pos += n
        if pos == buf.count {
            buf.removeAll(keepingCapacity: true); pos = 0
        } else if pos > (4 << 20) {
            buf.removeFirst(pos); pos = 0
        }
        return out
    }

    func sendAll(_ bytes: [UInt8]) -> Bool {
        let d = Data(bytes), ch = channel
        if case .success = block({ try await ch.send(d) }) { return true }
        return false
    }

    private final class Box<T>: @unchecked Sendable { var r: Result<T, Error>? }

    private func block<T>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
        let box = Box<T>()
        let done = DispatchSemaphore(value: 0)
        Task {
            do { box.r = .success(try await op()) } catch { box.r = .failure(error) }
            done.signal()
        }
        done.wait()
        return box.r ?? .failure(DataLinkError.closed)
    }
}
