import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// ReqWatch for one PC connection: kqueue vnode sources on the folders and open files the PC
/// reports, holding the poll until one changes. Library trees are virtual and keep the 10 s refresh.
final class TFSWatcher: @unchecked Sendable {
    /// Open descriptors per connection, at most.
    static let maxWatches = 256
    /// After the first event, wait this long for its siblings (a copy writes many times).
    static let settle: TimeInterval = 0.03

    private let cond = NSCondition()
    private var pending: [String: UInt8] = [:]   // guarded by cond
    private var overflow = false                  // guarded by cond
    private var gone: Set<String> = []            // guarded by cond: sources to reopen
    #if canImport(Darwin)
    private struct Watch {
        let source: DispatchSourceFileSystemObject
        let isDir: Bool
    }
    private var watches: [String: Watch] = [:]    // poll thread only
    private let queue = DispatchQueue(label: "com.tetherly.dev.files.watch")
    #endif

    static var supported: Bool {
        #if canImport(Darwin)
        return true
        #else
        return false
        #endif
    }

    private func note(_ path: String, _ kind: UInt8) {
        cond.lock()
        if let old = pending[path], old == TFSWatchWire.kindGone {
            // keep "gone": the PC re-lists the parent either way
        } else {
            pending[path] = kind
        }
        if kind == TFSWatchWire.kindGone { gone.insert(path) }
        if pending.count > TFSWatchWire.maxPaths { overflow = true }
        cond.signal()
        cond.unlock()
    }

    private func update(_ paths: [String], realPath: (String) -> String?) {
        #if canImport(Darwin)
        cond.lock()
        let reopen = gone
        gone.removeAll()
        cond.unlock()
        let want = Set(paths.prefix(TFSWatcher.maxWatches))
        for (p, w) in watches where !want.contains(p) || reopen.contains(p) {
            w.source.cancel()
            watches[p] = nil
        }
        for p in paths.prefix(TFSWatcher.maxWatches) where watches[p] == nil {
            guard let real = realPath(p) else { continue }
            let fd = open(real, O_EVTONLY)
            if fd < 0 { continue }
            var st = stat()
            guard fstat(fd, &st) == 0 else { close(fd); continue }
            let isDir = (st.st_mode & S_IFMT) == S_IFDIR
            let mask: DispatchSource.FileSystemEvent =
                isDir ? [.write, .delete, .rename, .link] : [.write, .extend, .attrib, .delete, .rename]
            let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: mask, queue: queue)
            src.setEventHandler { [weak self, weak src] in
                guard let self, let src else { return }
                let ev = src.data
                if ev.contains(.delete) || ev.contains(.rename) {
                    self.note(p, TFSWatchWire.kindGone)
                } else {
                    self.note(p, isDir ? TFSWatchWire.kindFolder : TFSWatchWire.kindFile)
                }
            }
            src.setCancelHandler { close(fd) }
            src.resume()
            watches[p] = Watch(source: src, isDir: isDir)
        }
        #endif
    }

    func poll(paths: [String], waitMs: UInt32, realPath: (String) -> String?) -> (flags: UInt32, changes: [(kind: UInt8, path: String)]) {
        update(paths, realPath: realPath)
        let wait = TimeInterval(min(waitMs, TFSWatchWire.maxWaitMs)) / 1000
        let deadline = Date().addingTimeInterval(wait)
        cond.lock()
        while pending.isEmpty && !overflow {
            if !cond.wait(until: deadline) { break }
        }
        if !pending.isEmpty || overflow {
            cond.unlock()
            Thread.sleep(forTimeInterval: TFSWatcher.settle)
            cond.lock()
        }
        let changes = pending.map { (kind: $0.value, path: $0.key) }
        let flags = overflow ? TFSWatchWire.flagOverflow : 0
        pending.removeAll()
        overflow = false
        cond.unlock()
        return (flags, changes)
    }

    func cancelAll() {
        #if canImport(Darwin)
        for (_, w) in watches { w.source.cancel() }
        watches.removeAll()
        #endif
    }
}
