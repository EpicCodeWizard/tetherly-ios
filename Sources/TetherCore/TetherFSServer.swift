import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// What the TetherFS server serves from. `TetherFSDiskBackend` is the plain reference over a real directory.
public protocol TetherFSBackend: Sendable {
    func enumerate(_ path: String) -> (TFSStatus, [TFSEntry])
    func stat(_ path: String) -> (TFSStatus, TFSEntry?)
    func read(_ path: String, offset: UInt64, length: UInt32) -> (TFSStatus, [UInt8])
    func deviceInfo() -> TFSDeviceInfo?
    // writes default to rejecting (read-only)
    func create(_ path: String, directory: Bool) -> TFSStatus
    func write(_ path: String, offset: UInt64, data: [UInt8]) -> (TFSStatus, UInt64)
    func truncate(_ path: String, size: UInt64) -> TFSStatus
    func delete(_ path: String) -> TFSStatus
    func rename(_ from: String, to: String) -> TFSStatus
    func setAttributes(_ path: String, modified: UInt64, flags: UInt8) -> TFSStatus
    func icon(_ path: String) -> (status: TFSStatus, icon: TFSIcon, png: [UInt8])?
    /// The real file a READ would pread, so the reply can stream off the disk; nil if `read` makes the bytes.
    func streamPath(_ path: String) -> String?
    /// WRITE straight from the receive buffer; the default copies and calls `write(_:offset:data:)`.
    func write(_ path: String, offset: UInt64, bytes: UnsafeRawBufferPointer) -> (TFSStatus, UInt64)
}

extension TetherFSBackend {
    public func write(_ path: String, offset: UInt64, bytes: UnsafeRawBufferPointer) -> (TFSStatus, UInt64) {
        write(path, offset: offset, data: Array(bytes))
    }
    public func deviceInfo() -> TFSDeviceInfo? { nil }
    public func create(_ path: String, directory: Bool) -> TFSStatus { .accessDenied }
    public func write(_ path: String, offset: UInt64, data: [UInt8]) -> (TFSStatus, UInt64) { (.accessDenied, 0) }
    public func truncate(_ path: String, size: UInt64) -> TFSStatus { .accessDenied }
    public func delete(_ path: String) -> TFSStatus { .accessDenied }
    public func rename(_ from: String, to: String) -> TFSStatus { .accessDenied }
    public func setAttributes(_ path: String, modified: UInt64, flags: UInt8) -> TFSStatus { .accessDenied }
    public func icon(_ path: String) -> (status: TFSStatus, icon: TFSIcon, png: [UInt8])? { nil }
    public func streamPath(_ path: String) -> String? { nil }
}

/// The one place that maps `stat` to protocol fields, shared by every backend.
public enum TFSFileMeta {
    /// Cap per READ; a larger request gets a protocol-legal short read.
    public static let maxRead = 8 * 1024 * 1024

    public static func entry(realPath: String, name: String) -> TFSEntry? {
        var ls = stat()
        guard lstat(realPath, &ls) == 0 else { return nil }
        var info = ls
        let isLink = (ls.st_mode & S_IFMT) == S_IFLNK
        var target = ""
        if isLink {
            var buf = [CChar](repeating: 0, count: 4096)
            let n = readlink(realPath, &buf, buf.count - 1)
            if n >= 0 {
                target = String(decoding: buf[0..<Int(n)].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
            var fs = stat()
            if stat(realPath, &fs) == 0 { info = fs }   // follow for size, kind and times
        }
        let isDir = (info.st_mode & S_IFMT) == S_IFDIR
        // POSIX W_OK is blind to the sandbox: a sandbox-denied file shows writable and the write
        // then returns AccessDenied. Accepted tradeoff.
        let readOnly = access(realPath, W_OK) != 0
        var hidden = name.hasPrefix(".")
        #if canImport(Darwin)
        if (info.st_flags & UInt32(UF_HIDDEN)) != 0 { hidden = true }  // Finder hidden flag
        #endif
        let t = times(info)
        return TFSEntry(name: name, isDir: isDir, isSymlink: isLink, readOnly: readOnly,
                        hidden: hidden, symlinkTarget: target,
                        size: isDir ? 0 : UInt64(max(0, Int64(info.st_size))),
                        created: t.created, modified: t.modified, accessed: t.accessed, changed: t.changed)
    }

    /// nil drops the entry: a phantom (cannot lstat) or a file neither readable nor writable.
    /// Directories and symlinks always stay; an `appHidden` entry is served marked hidden.
    public static func servedEntry(realPath: String, name: String, appHidden: Bool) -> TFSEntry? {
        guard var e = entry(realPath: realPath, name: name) else { return nil }
        if !e.isDir && !e.isSymlink && !isUsable(realPath) { return nil }
        if appHidden { e.hidden = true }
        return e
    }

    private static func isUsable(_ realPath: String) -> Bool {
        let fd = open(realPath, O_RDONLY | O_NONBLOCK)
        if fd >= 0 { close(fd); return true }
        return access(realPath, W_OK) == 0
    }

    /// ENOENT -> NotFound, permission errors -> AccessDenied; a short read stays Ok.
    public static func bytes(realPath: String, offset: UInt64, length: UInt32) -> (TFSStatus, [UInt8]) {
        let cap = min(Int(length), maxRead)
        let result: (TFSStatus, [UInt8])? = TFSHandleCache.shared.with(realPath, writable: false) { fd in
            if cap == 0 { return (.ok, []) }
            // pread into an uninitialized array: no zero fill, no copy on a short read
            let base = off_t(min(offset, UInt64(Int64.max)))
            var failed = false
            let buf = [UInt8](unsafeUninitializedCapacity: cap) { raw, count in
                var total = 0
                while total < cap {
                    let n = pread(fd, raw.baseAddress!.advanced(by: total), cap - total, base + off_t(total))
                    if n < 0 { failed = true; break }
                    if n == 0 { break }
                    total += n
                }
                count = failed ? 0 : total
            }
            return failed ? (.io, []) : (.ok, buf)
        }
        if let result { return result }
        let e = errno
        if e == ENOENT || e == ENOTDIR { return (.notFound, []) }
        if e == EACCES || e == EPERM { return (.accessDenied, []) }
        return (.io, [])
    }

    /// Offsets are client-controlled: clamps without trapping on a huge offset.
    public static func slice(_ data: [UInt8], offset: UInt64, length: UInt32) -> [UInt8] {
        let start = Int(min(offset, UInt64(data.count)))
        let end = min(start + min(Int(length), maxRead), data.count)
        return Array(data[start..<end])
    }


    static func mapErrno(_ e: Int32) -> TFSStatus {
        switch e {
        case ENOENT, ENOTDIR: return .notFound
        case EACCES, EPERM, EROFS: return .accessDenied
        default: return .io
        }
    }

    public static func createItem(realPath: String, directory: Bool) -> TFSStatus {
        TFSHandleCache.shared.invalidate(realPath)
        if directory { return mkdir(realPath, 0o755) == 0 ? .ok : mapErrno(errno) }
        let fd = open(realPath, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        if fd >= 0 { close(fd); return .ok }
        return mapErrno(errno)
    }

    public static func writeBytes(realPath: String, offset: UInt64, data: [UInt8]) -> (TFSStatus, UInt64) {
        data.withUnsafeBytes { writeBytes(realPath: realPath, offset: offset, bytes: $0) }
    }

    public static func writeBytes(realPath: String, offset: UInt64, bytes: UnsafeRawBufferPointer) -> (TFSStatus, UInt64) {
        let result: (TFSStatus, UInt64)? = TFSHandleCache.shared.with(realPath, writable: true) { fd in
            var total = 0
            let n = bytes.count
            let base = off_t(min(offset, UInt64(Int64.max)))
            while total < n {
                let w = pwrite(fd, bytes.baseAddress!.advanced(by: total), n - total, base + off_t(total))
                if w < 0 {
                    if errno == EINTR { continue }
                    return (mapErrno(errno), UInt64(total))
                }
                if w == 0 { break }
                total += w
            }
            return (.ok, UInt64(total))
        }
        return result ?? (mapErrno(errno), 0)
    }

    public static func truncateItem(realPath: String, size: UInt64) -> TFSStatus {
        TFSHandleCache.shared.invalidate(realPath)
        return truncate(realPath, off_t(min(size, UInt64(Int64.max)))) == 0 ? .ok : mapErrno(errno)
    }

    public static func deleteItem(realPath: String) -> TFSStatus {
        // pick the syscall from the real kind: unlink on a dir is EPERM on Darwin, which would
        // mislabel a protected file
        TFSHandleCache.shared.invalidate(realPath)
        var st = stat()
        if lstat(realPath, &st) != 0 { return mapErrno(errno) }
        if (st.st_mode & S_IFMT) == S_IFDIR { return rmdir(realPath) == 0 ? .ok : mapErrno(errno) }
        return unlink(realPath) == 0 ? .ok : mapErrno(errno)
    }

    /// Fails (Io) if the destination exists; never overwrites.
    public static func renameItem(from: String, to: String) -> TFSStatus {
        TFSHandleCache.shared.invalidate(from)
        TFSHandleCache.shared.invalidate(to)
        var st = stat()
        if lstat(to, &st) == 0 { return .io }
        return rename(from, to) == 0 ? .ok : mapErrno(errno)
    }

    public static func setAttributes(realPath: String, modified: UInt64, flags: UInt8) -> TFSStatus {
        var lastErr: Int32 = 0
        if modified != 0 {
            let secs = Double(modified) / Double(TFSTime.ticksPerSecond) - Double(TFSTime.epochDeltaSeconds)
            let whole = secs.rounded(.down)
            let usec = Int(((secs - whole) * 1_000_000).rounded())
            var tv = timeval()
            tv.tv_sec = numericCast(Int(whole))
            tv.tv_usec = numericCast(usec)
            var pair = [tv, tv]   // [accessed, modified]
            if utimes(realPath, &pair) != 0 { lastErr = errno }
        }
        if flags & TFSSetAttrFlags.makeReadOnly != 0 || flags & TFSSetAttrFlags.makeWritable != 0 {
            var st = stat()
            if lstat(realPath, &st) == 0 {
                var perm = Int(st.st_mode) & 0o7777
                if flags & TFSSetAttrFlags.makeReadOnly != 0 { perm &= ~0o222 }
                if flags & TFSSetAttrFlags.makeWritable != 0 { perm |= 0o200 }
                if chmod(realPath, mode_t(perm)) != 0 { lastErr = errno }
            } else { lastErr = errno }
        }
        return lastErr == 0 ? .ok : mapErrno(lastErr)
    }

    private static func times(_ s: stat) -> (created: UInt64, modified: UInt64, accessed: UInt64, changed: UInt64) {
        #if canImport(Darwin)
        let created = TFSTime.ticks(unixSeconds: Int64(s.st_birthtimespec.tv_sec), nanoseconds: Int64(s.st_birthtimespec.tv_nsec))
        let modified = TFSTime.ticks(unixSeconds: Int64(s.st_mtimespec.tv_sec), nanoseconds: Int64(s.st_mtimespec.tv_nsec))
        let accessed = TFSTime.ticks(unixSeconds: Int64(s.st_atimespec.tv_sec), nanoseconds: Int64(s.st_atimespec.tv_nsec))
        let changed = TFSTime.ticks(unixSeconds: Int64(s.st_ctimespec.tv_sec), nanoseconds: Int64(s.st_ctimespec.tv_nsec))
        #else
        let modified = TFSTime.ticks(unixSeconds: Int64(s.st_mtim.tv_sec), nanoseconds: Int64(s.st_mtim.tv_nsec))
        let accessed = TFSTime.ticks(unixSeconds: Int64(s.st_atim.tv_sec), nanoseconds: Int64(s.st_atim.tv_nsec))
        let changed = TFSTime.ticks(unixSeconds: Int64(s.st_ctim.tv_sec), nanoseconds: Int64(s.st_ctim.tv_nsec))
        let created = modified   // plain stat has no birth time on Linux
        #endif
        return (created, modified, accessed, changed)
    }
}

/// Serves a real directory tree rooted at `base`. Used by the host server-loop test.
public final class TetherFSDiskBackend: TetherFSBackend, @unchecked Sendable {
    private let base: String
    public init(base: String) {
        var b = base
        while b.count > 1 && b.hasSuffix("/") { b.removeLast() }
        self.base = b
    }

    private func real(_ path: String) -> String {
        // standardize collapses "..", so a request can never escape `base`
        let p = PathUtil.standardize(path.isEmpty ? "/" : path)
        return p == "/" ? base : base + p
    }

    public func enumerate(_ path: String) -> (TFSStatus, [TFSEntry]) {
        let dir = real(path)
        guard let d = opendir(dir) else {
            let e = errno
            if e == ENOENT || e == ENOTDIR { return (.notFound, []) }
            if e == EACCES || e == EPERM { return (.accessDenied, []) }
            return (.io, [])
        }
        defer { closedir(d) }
        var entries: [TFSEntry] = []
        while let ent = readdir(d) {
            let name = withUnsafePointer(to: ent.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            let childPath = dir == "/" ? "/" + name : dir + "/" + name
            if let e = TFSFileMeta.servedEntry(realPath: childPath, name: name, appHidden: false) { entries.append(e) }
        }
        entries.sort { $0.name < $1.name }
        return (.ok, entries)
    }

    public func stat(_ path: String) -> (TFSStatus, TFSEntry?) {
        let p = real(path)
        let name = path == "/" || path.isEmpty ? "/" : (path as NSString).lastPathComponent
        if let e = TFSFileMeta.entry(realPath: p, name: name) { return (.ok, e) }
        return (errno == ENOENT || errno == ENOTDIR ? .notFound : .accessDenied, nil)
    }

    public func read(_ path: String, offset: UInt64, length: UInt32) -> (TFSStatus, [UInt8]) {
        TFSFileMeta.bytes(realPath: real(path), offset: offset, length: length)
    }

    public func streamPath(_ path: String) -> String? { real(path) }

    public func create(_ path: String, directory: Bool) -> TFSStatus { TFSFileMeta.createItem(realPath: real(path), directory: directory) }
    public func write(_ path: String, offset: UInt64, data: [UInt8]) -> (TFSStatus, UInt64) { TFSFileMeta.writeBytes(realPath: real(path), offset: offset, data: data) }
    public func write(_ path: String, offset: UInt64, bytes: UnsafeRawBufferPointer) -> (TFSStatus, UInt64) { TFSFileMeta.writeBytes(realPath: real(path), offset: offset, bytes: bytes) }
    public func truncate(_ path: String, size: UInt64) -> TFSStatus { TFSFileMeta.truncateItem(realPath: real(path), size: size) }
    public func delete(_ path: String) -> TFSStatus { TFSFileMeta.deleteItem(realPath: real(path)) }
    public func rename(_ from: String, to: String) -> TFSStatus { TFSFileMeta.renameItem(from: real(from), to: real(to)) }
    public func setAttributes(_ path: String, modified: UInt64, flags: UInt8) -> TFSStatus { TFSFileMeta.setAttributes(realPath: real(path), modified: modified, flags: flags) }

    public func icon(_ path: String) -> (status: TFSStatus, icon: TFSIcon, png: [UInt8])? {
        let name = path == "/" || path.isEmpty ? "/" : (path as NSString).lastPathComponent
        let isDir = TFSFileMeta.entry(realPath: real(path), name: name)?.isDir ?? false
        return (.ok, TFSIcon.from(FileTypes.describe(name: name, isFolder: isDir).icon), [])
    }
}

/// A socket (the host tests' loopback) or a data link channel (the app). Blocking; one per connection thread.
public protocol TFSChannel: AnyObject {
    func recvAll(_ n: Int) -> [UInt8]?
    func sendAll(_ bytes: [UInt8]) -> Bool
}

public enum TetherFSServerIO {
    public static func recvAll(_ fd: Int32, _ n: Int) -> [UInt8]? { TetherFSServer.recvAll(fd, n) }
    public static func sendAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool { TetherFSServer.sendAll(fd, bytes) }
}

/// Cable channel: plain socket on 127.0.0.1, reachable only through usbmux.
public final class TFSPlainChannel: TFSChannel {
    public let fd: Int32
    public init(_ fd: Int32) { self.fd = fd }
    public func recvAll(_ n: Int) -> [UInt8]? { TetherFSServer.recvAll(fd, n) }
    public func sendAll(_ bytes: [UInt8]) -> Bool { TetherFSServer.sendAll(fd, bytes) }
}

/// BSD sockets, not Network.framework, so it also runs on the Linux host for tests.
/// One accept thread, one thread per connection.
public final class TetherFSServer: @unchecked Sendable {
    public static let defaultPort: UInt16 = 7200
    private static let maxPayload: UInt32 = 64 * 1024 * 1024

    private let backend: TetherFSBackend
    private let port: UInt16
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var clientFDs: Set<Int32> = []
    /// Called on a server thread when the host count changes. Set before `start()`.
    public var onClientCountChanged: (@Sendable (Int) -> Void)?
    public var onLinksChanged: (@Sendable (Int, Int) -> Void)?
    /// Sent to the PC over the cable only.
    public var linkInfo: (@Sendable () -> TFSLinkInfo?)?
    private var wiredCount = 0, wirelessCount = 0
    private var wirelessFD: Int32 = -1
    private var wirelessPort_: UInt16 = 0
    public var wirelessPort: UInt16 { lock.lock(); defer { lock.unlock() }; return wirelessPort_ }
    private var stopped = false
    /// connections handed in by `serve(channel:)`
    private var channels = 0
    private var channelsEverServed = false
    private var boundPort_: UInt16 = 0
    private var boundAddr_: in_addr_t = 0

    public init(port: UInt16 = TetherFSServer.defaultPort, backend: TetherFSBackend) {
        self.backend = backend
        self.port = port
    }

    public var boundPort: UInt16 { lock.lock(); defer { lock.unlock() }; return boundPort_ }

    public var boundIsLoopback: Bool {
        lock.lock(); defer { lock.unlock() }
        return boundAddr_ == UInt32(0x7F00_0001).bigEndian
    }

    @discardableResult
    public func start() -> Bool {
        guard let ls = openLoopback() else { return false }
        TFSStageStats.shared.markStarted()
        TetherFSServer.spawn("tetherfs.accept") { [self] in acceptLoop(ls) }
        return true
    }

    /// True while the cable listener is bound and accepting.
    public var isListening: Bool { lock.lock(); defer { lock.unlock() }; return !stopped && listenFD >= 0 }

    /// Rebinds the cable listener if iOS took it away (it reclaims listening sockets while the app
    /// is suspended, and accept then fails). Does nothing while it still listens or after stop().
    @discardableResult
    public func ensureListening() -> Bool {
        lock.lock(); let dead = !stopped && listenFD < 0; lock.unlock()
        guard dead else { return isListening }
        guard let ls = openLoopback() else { return false }
        TetherFSServer.spawn("tetherfs.accept") { [self] in acceptLoop(ls) }
        return true
    }

    /// Binds 127.0.0.1:port and stores it as the listener.
    private func openLoopback() -> Int32? {
        #if canImport(Glibc)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = SOCK_STREAM
        #endif
        let ls = socket(AF_INET, streamType, 0)
        guard ls >= 0 else { return nil }

        var yes: Int32 = 1
        setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        // Set on the listener before listen(): accepted sockets inherit them and the window scale is
        // fixed at the handshake. An empty list keeps kernel autotuning (setting either size disables it).
        for size in TFSServerTuning.socketBuffers {
            var v = size
            let a = setsockopt(ls, SOL_SOCKET, SO_RCVBUF, &v, socklen_t(MemoryLayout<Int32>.size))
            let b = setsockopt(ls, SOL_SOCKET, SO_SNDBUF, &v, socklen_t(MemoryLayout<Int32>.size))
            if a == 0 && b == 0 { break }
        }

        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        // loopback only: INADDR_ANY would expose this unauthenticated, writable service to the LAN
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)   // 127.0.0.1
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(ls, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(ls, 16) == 0 else { close(ls); return nil }

        var read = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &read) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(ls, $0, &len) }
        }
        lock.lock()
        boundPort_ = UInt16(bigEndian: read.sin_port)
        boundAddr_ = read.sin_addr.s_addr
        if stopped { lock.unlock(); close(ls); return nil }
        listenFD = ls
        lock.unlock()
        return ls
    }

    /// QoS above crawler and photo sizing, below camera and microphone.
    static func spawn(_ name: String, _ body: @escaping @Sendable () -> Void) {
        let t = Thread { body() }
        t.name = name
        t.qualityOfService = .userInitiated
        t.start()
    }

    /// Listens on every interface for encrypted connections from the paired PC. `secure` returns
    /// nil for a peer without the pairing secret.
    @discardableResult
    public func startWireless(port: UInt16, secure: @escaping @Sendable (Int32) -> TFSChannel?) -> Bool {
        #if canImport(Glibc)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = SOCK_STREAM
        #endif
        let ls = socket(AF_INET, streamType, 0)
        guard ls >= 0 else { return false }
        var yes: Int32 = 1
        setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var big: Int32 = 4 << 20
        setsockopt(ls, SOL_SOCKET, SO_RCVBUF, &big, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(ls, SOL_SOCKET, SO_SNDBUF, &big, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr = in_addr(s_addr: 0)  // every interface: the handshake gates access
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(ls, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(ls, 16) == 0 else { close(ls); return false }
        var got = sockaddr_in()
        var glen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &got) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(ls, $0, &glen) }
        }
        lock.lock(); wirelessFD = ls; wirelessPort_ = UInt16(bigEndian: got.sin_port); lock.unlock()
        TetherFSServer.spawn("tetherfs.accept.wifi") { [self] in
            while !isStopped {
                let c = accept(ls, nil, nil)
                if c < 0 { if isStopped || errno != EINTR { break }; continue }
                var one: Int32 = 1
                #if canImport(Darwin)
                setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                #endif
                setsockopt(c, Int32(IPPROTO_TCP), TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
                // a stranger cannot hold a thread open
                var tv = timeval(tv_sec: 10, tv_usec: 0)
                setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                TetherFSServer.spawn("tetherfs.conn.wifi") { [self] in
                    guard let ch = secure(c) else { close(c); return }
                    var none = timeval(tv_sec: 0, tv_usec: 0)
                    setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &none, socklen_t(MemoryLayout<timeval>.size))
                    lock.lock(); clientFDs.insert(c); wirelessCount += 1
                    let opened = clientFDs.count, links = (wiredCount, wirelessCount); lock.unlock()
                    onClientCountChanged?(opened)
                    onLinksChanged?(links.0, links.1)
                    serve(ch, wired: false)
                    lock.lock(); clientFDs.remove(c); wirelessCount -= 1
                    let left = clientFDs.count, after = (wiredCount, wirelessCount); lock.unlock()
                    close(c)
                    onClientCountChanged?(left)
                    onLinksChanged?(after.0, after.1)
                }
            }
        }
        return true
    }

    /// Serves one connection the caller already has (the app's data link channel) on the calling
    /// thread until it ends or `stop()`. The caller closes the channel to end it early.
    public func serve(channel c: TFSChannel) {
        lock.lock()
        if stopped { lock.unlock(); return }
        channels += 1
        let first = !channelsEverServed
        channelsEverServed = true
        let opened = clientFDs.count + channels
        lock.unlock()
        if first { TFSStageStats.shared.markStarted() }
        onClientCountChanged?(opened)
        serve(c, wired: false)
        lock.lock(); channels -= 1; let left = clientFDs.count + channels; lock.unlock()
        onClientCountChanged?(left)
    }

    public func stop() {
        lock.lock()
        stopped = true
        let ls = listenFD
        listenFD = -1
        if wirelessFD >= 0 { close(wirelessFD); wirelessFD = -1 }
        let clients = clientFDs
        clientFDs.removeAll()
        lock.unlock()
        if ls >= 0 { close(ls) }
        for c in clients {
            shutdown(c, Int32(SHUT_RDWR))
            close(c)
        }
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    private func acceptLoop(_ first: Int32) {
        var ls = first
        while !isStopped {
            let c = accept(ls, nil, nil)
            if c < 0 {
                if isStopped { break }
                if errno == EINTR { continue }
                // the system took the socket (suspended app): free it, rebind once now; if that
                // fails too, ensureListening() rebinds when the app is active again
                lock.lock(); if listenFD == ls { listenFD = -1 }; lock.unlock()
                close(ls)
                guard let again = openLoopback() else { break }
                ls = again
                continue
            }
            #if canImport(Darwin)
            var yes: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            #endif
            // buffers come from the listener; no Nagle delay on small replies
            var one: Int32 = 1
            setsockopt(c, Int32(IPPROTO_TCP), TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            var snd: Int32 = 0, rcv: Int32 = 0
            var sl = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(c, SOL_SOCKET, SO_SNDBUF, &snd, &sl)
            sl = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(c, SOL_SOCKET, SO_RCVBUF, &rcv, &sl)
            TFSStageStats.shared.noteBuffers(snd: snd, rcv: rcv)
            lock.lock()
            if stopped { lock.unlock(); close(c); break }
            clientFDs.insert(c)
            let opened = clientFDs.count
            lock.unlock()
            onClientCountChanged?(opened)
            lock.lock(); wiredCount += 1; let links = (wiredCount, wirelessCount); lock.unlock()
            onLinksChanged?(links.0, links.1)
            TetherFSServer.spawn("tetherfs.conn") { [self] in
                serve(TFSPlainChannel(c), wired: true)
                lock.lock(); clientFDs.remove(c); let left = clientFDs.count; wiredCount -= 1
                let after = (wiredCount, wirelessCount); lock.unlock()
                close(c)
                onClientCountChanged?(left)
                onLinksChanged?(after.0, after.1)
            }
        }
    }

    /// Link benchmark endpoints, never listed: zero reads skip the disk, sink writes are dropped.
    static let benchZeroPath = "/.tether-bench/zero"
    static let benchSinkPath = "/.tether-bench/sink"
    static let benchZeros = [UInt8](repeating: 0, count: 8 << 20)
    /// STAT returns a link to a writable app folder, so the PC's tester can test writes on a fresh install.
    static let benchScratchPath = "/.tether-bench/scratch"

    static func benchScratchDir() -> String? {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("tether-bench-scratch")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { return nil }
        return PathUtil.standardize(dir)
    }

    /// Called when a connection ends other than by an idle close or stop, with the reason.
    nonisolated(unsafe) public static var onConnectionEnd: (@Sendable (String) -> Void)?

    private func serve(_ c: TFSChannel, wired: Bool) {
        var watcher: TFSWatcher?
        var why = ""
        defer {
            watcher?.cancelAll()
            if !why.isEmpty, !isStopped { TetherFSServer.onConnectionEnd?(why) }
        }
        let plain = c as? TFSPlainChannel
        let buf = TFSConnBuffer(TetherFSServer.streamPiece + TetherFSProtocol.headerSize + 8)
        while !isStopped {
            guard let head = c.recvAll(TetherFSProtocol.headerSize),
                  let header = TetherFSProtocol.decodeHeader(head) else { break }
            if header.payloadLen > TetherFSServer.maxPayload { why = "payload of \(header.payloadLen) bytes is over the limit"; break }
            if header.type == .reqRead || header.type == .reqWrite {
                TFSActivity.shared.noteTransfer()  // phone-side background work yields to transfers
            }
            if header.type == .reqWrite, let plain {
                if !serveWrite(plain.fd, Int(header.payloadLen), buf) { why = "write of \(header.payloadLen) bytes: receive or reply failed, errno \(errno)"; break }
                TFSStageStats.shared.markAnswered()
                continue
            }
            let payload: [UInt8]
            if header.payloadLen > 0 {
                guard let p = c.recvAll(Int(header.payloadLen)) else { why = "request payload cut short, errno \(errno)"; break }
                payload = p
            } else {
                payload = []
            }
            if header.type == .reqEnumerateTree {
                let t0 = tfsNowMicros()
                if !streamTree(c, payload) { why = "tree listing: send failed, errno \(errno)"; break }
                TFSStageStats.shared.add(.tree, micros: tfsNowMicros() - t0)
                TFSStageStats.shared.markAnswered()
                continue  // already streamed the chunks and end frame
            }
            if header.type == .reqRead, let streamed = streamRead(c, plain, payload, buf) {
                if !streamed { why = "read: " + (buf.note.isEmpty ? "send failed, errno \(errno)" : buf.note); buf.note = ""; break }
                TFSStageStats.shared.markAnswered()
                continue  // already sent
            }
            if header.type == .reqWatch {
                if !answerWatch(c, payload, &watcher) { why = "watch: send failed, errno \(errno)"; break }
                continue
            }
            let reply: [UInt8]
            if header.type == .reqLinkInfo {
                // the pairing secret travels only over the cable
                let info = wired ? linkInfo?() : nil
                reply = TetherFSProtocol.encodeLinkInfoResponse(status: info != nil ? .ok : .accessDenied, info: info)
            } else {
                reply = answer(header.type, payload)
            }
            if !c.sendAll(reply) { why = "reply to request type \(header.type): send failed, errno \(errno)"; break }
            TFSStageStats.shared.markAnswered()
        }
    }

    /// Replies exactly as `answer` does (an undecodable request gets RespError Io).
    private func serveWrite(_ sock: Int32, _ len: Int, _ buf: TFSConnBuffer) -> Bool {
        buf.reserve(len)
        defer { buf.trim() }
        if len > 0 && !TFSIO.recvInto(sock, buf.base, len) { return false }
        let t0 = tfsNowMicros()
        let p = UnsafeRawBufferPointer(start: buf.base, count: len)
        // string path (u32 length + bytes), u64 offset, u32 length, data
        func u32(_ at: Int) -> UInt32 { p.loadUnaligned(fromByteOffset: at, as: UInt32.self).littleEndian }
        func u64(_ at: Int) -> UInt64 { p.loadUnaligned(fromByteOffset: at, as: UInt64.self).littleEndian }
        let reply: [UInt8]
        decode: do {
            guard len >= 4 else { reply = TetherFSProtocol.encodeErrorResponse(status: .io); break decode }
            let plen = Int(u32(0))
            guard plen <= len - 4, len - 4 - plen >= 12 else { reply = TetherFSProtocol.encodeErrorResponse(status: .io); break decode }
            let path = String(decoding: UnsafeRawBufferPointer(rebasing: p[4..<(4 + plen)]), as: UTF8.self)
            let offset = u64(4 + plen)
            let dlen = Int(u32(12 + plen))
            let dataAt = 16 + plen
            guard dlen <= len - dataAt else { reply = TetherFSProtocol.encodeErrorResponse(status: .io); break decode }
            if path == TetherFSServer.benchSinkPath {     // link benchmark: discarded
                reply = TetherFSProtocol.encodeWriteResponse(status: .ok, value: UInt64(dlen))
                break decode
            }
            let (status, n) = backend.write(path, offset: offset,
                                            bytes: UnsafeRawBufferPointer(rebasing: p[dataAt..<(dataAt + dlen)]))
            reply = TetherFSProtocol.encodeWriteResponse(status: status, value: n)
            TFSStageStats.shared.add(.write, micros: tfsNowMicros() - t0)
            TFSStageStats.shared.addBytes(dlen)
        }
        return TetherFSServer.sendAll(sock, reply)
    }

    /// One ReqWatch long poll. caps 0 where watching is unsupported; the PC keeps its 10 s refresh.
    private func answerWatch(_ c: TFSChannel, _ payload: [UInt8], _ watcher: inout TFSWatcher?) -> Bool {
        guard let req = TetherFSProtocol.decodeWatchRequest(payload) else {
            return c.sendAll(TetherFSProtocol.encodeErrorResponse(status: .io))
        }
        guard TFSWatcher.supported else {
            return c.sendAll(TetherFSProtocol.encodeWatchResponse(status: .ok, caps: 0, flags: 0, changes: []))
        }
        let w = watcher ?? TFSWatcher()
        watcher = w
        let r = w.poll(paths: req.paths, waitMs: req.waitMs) { [backend] p in backend.streamPath(p) }
        return c.sendAll(TetherFSProtocol.encodeWatchResponse(
            status: .ok, caps: TFSWatchWire.capPush, flags: r.flags, changes: r.changes))
    }

    static let streamPiece = 128 * 1024

    /// Streams a READ reply header first. The count is fixed from the file size, so a file that
    /// shrinks mid-reply drops the connection (the PC resends). nil: caller answers; false: failed.
    private func streamRead(_ c: TFSChannel, _ plain: TFSPlainChannel?, _ payload: [UInt8], _ buf: TFSConnBuffer) -> Bool? {
        guard let req = TetherFSProtocol.decodeReadRequest(payload) else { return nil }
        let t0 = tfsNowMicros()
        let want = min(Int(req.length), TFSFileMeta.maxRead)
        if req.path == TetherFSServer.benchZeroPath {
            // link benchmark: header and static zeros in one sendmsg
            guard let plain else { return nil }
            let head = TetherFSServer.readHeader(count: want)
            let ok = head.withUnsafeBytes { h in
                TetherFSServer.benchZeros.withUnsafeBytes { z in
                    TFSIO.sendParts(plain.fd, [h, UnsafeRawBufferPointer(rebasing: z[0..<want])])
                }
            }
            TFSStageStats.shared.add(.readReply, micros: tfsNowMicros() - t0)
            TFSStageStats.shared.addBytes(want)
            return ok
        }
        guard let real = backend.streamPath(req.path) else { return nil }
        let result: Bool?? = TFSHandleCache.shared.with(real, writable: false) { fd -> Bool? in
            var st = stat()
            guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
            let size = UInt64(max(0, st.st_size))
            let start = min(req.offset, size)
            let count = Int(min(UInt64(want), size - start))
            let head = TetherFSServer.readHeader(count: count)
            if count == 0 { return c.sendAll(head) }
            let first = min(count, TFSServerTuning.firstPiece)
            if count > first { TFSIO.advise(fd, offset: start, count: count) }
            defer {
                TFSStageStats.shared.add(.readReply, micros: tfsNowMicros() - t0)
                TFSStageStats.shared.addBytes(count)
            }
            if let plain, TFSServerTuning.sendfileAllowed, TFSServerTuning.readPath == .sendfile, !TFSServerTuning.sendfileBroken {
                let r = head.withUnsafeBytes { h -> TFSIO.SendFileResult in
                    let a = TFSIO.sendFile(plain.fd, fd, offset: start, count: first, head: h)
                    TFSStageStats.shared.add(.readFirstByte, micros: tfsNowMicros() - t0)
                    guard a == .done, count > first else { return a }
                    return TFSIO.sendFile(plain.fd, fd, offset: start + UInt64(first), count: count - first,
                                          head: UnsafeRawBufferPointer(start: nil, count: 0))
                }
                switch r {
                case .done: return true
                case .eof, .failed: return false   // header already out: drop, the PC resends
                case .unsupported: TFSServerTuning.sendfileBroken = true  // nothing sent: pread below
                }
            }
            if let plain {
                // header in front of the piece buffer: one send, no copy
                let hl = head.count
                buf.reserve(hl + max(first, TetherFSServer.streamPiece))
                head.withUnsafeBytes { buf.base.copyMemory(from: $0.baseAddress!, byteCount: hl) }
                var sent = 0
                while sent < count {
                    let n = sent == 0 ? first : min(count - sent, TetherFSServer.streamPiece)
                    let dst = buf.base + hl
                    var total = 0
                    while total < n {
                        let r = pread(fd, dst + total, n - total, off_t(start) + off_t(sent + total))
                        if r < 0 && errno == EINTR { continue }
                        if r <= 0 { break }
                        total += r
                    }
                    if total < n {
                        if sent != 0 { buf.note = "the file gave \(sent + total) of \(count) bytes (it shrank or the read failed, errno \(errno))" }
                        return sent == 0 ? nil : false
                    }
                    let from = sent == 0 ? buf.base : dst
                    let len = sent == 0 ? hl + n : n
                    if !TFSIO.sendParts(plain.fd, [UnsafeRawBufferPointer(start: from, count: len)]) { return false }
                    if sent == 0 { TFSStageStats.shared.add(.readFirstByte, micros: tfsNowMicros() - t0) }
                    sent += n
                }
                return true
            }
            var sent = 0
            var pending = head
            while sent < count {
                let n = sent == 0 ? first : min(count - sent, TetherFSServer.streamPiece)
                var ok = true
                let piece = [UInt8](unsafeUninitializedCapacity: n) { raw, got in
                    var total = 0
                    while total < n {
                        let r = pread(fd, raw.baseAddress!.advanced(by: total), n - total, off_t(start) + off_t(sent + total))
                        if r <= 0 { ok = false; break }
                        total += r
                    }
                    got = total
                }
                if !ok {
                    // nothing sent yet: the fallback answers with the right status; mid-reply: drop
                    return sent == 0 ? nil : false
                }
                if pending.isEmpty {
                    if !c.sendAll(piece) { return false }
                } else {
                    pending.append(contentsOf: piece)  // header and first piece in one send
                    if !c.sendAll(pending) { return false }
                    pending = []
                }
                sent += n
            }
            return true
        }
        guard let r = result else { return nil }  // could not open: the fallback maps errno
        return r
    }

    static func readHeader(count: Int) -> [UInt8] {
        var head = TFSWriter()
        head.bytes.reserveCapacity(TetherFSProtocol.headerSize + 8)
        head.bytes.append(contentsOf: TetherFSProtocol.magic)
        head.u16(TetherFSProtocol.version)
        head.u16(TFSMsgType.respRead.rawValue)
        head.u32(0)
        head.u32(UInt32(8 + count))
        head.u32(TFSStatus.ok.rawValue)
        head.u32(UInt32(count))
        return head.bytes
    }

    /// One RespTreeChunk per directory, then RespTreeEnd. false only on a socket write failure.
    private func streamTree(_ c: TFSChannel, _ payload: [UInt8]) -> Bool {
        guard let root = TetherFSProtocol.decodeEnumerateTreeRequest(payload) else {
            return c.sendAll(TetherFSProtocol.encodeErrorResponse(status: .io))
        }
        var writeOK = true
        let complete = backend.walkTree(root: root) { [self] dir, entries, partial in
            guard writeOK, !isStopped else { return false }
            let frame = TetherFSProtocol.encodeTreeChunk(
                dirPath: dir, chunkFlags: partial ? TFSTreeFlags.partial : 0, entries: entries)
            writeOK = c.sendAll(frame)
            return writeOK
        }
        guard writeOK else { return false }
        let end = TetherFSProtocol.encodeTreeEnd(status: .ok, endFlags: complete ? 0 : TFSTreeFlags.partial)
        return c.sendAll(end)
    }

    private func answer(_ type: TFSMsgType, _ payload: [UInt8]) -> [UInt8] {
        switch type {
        case .reqEnumerate:
            guard let path = TetherFSProtocol.decodeEnumerateRequest(payload) else {
                return TetherFSProtocol.encodeErrorResponse(status: .io)
            }
            let t0 = tfsNowMicros()
            let (status, entries) = backend.enumerate(path)
            defer { TFSStageStats.shared.add(.list, micros: tfsNowMicros() - t0) }
            return TetherFSProtocol.encodeEnumerateResponse(status: status, entries: entries)
        case .reqStat:
            guard let path = TetherFSProtocol.decodeStatRequest(payload) else {
                return TetherFSProtocol.encodeErrorResponse(status: .io)
            }
            if path == TetherFSServer.benchScratchPath, let dir = TetherFSServer.benchScratchDir() {
                // the PC's tester asks where it may write: a link into the app's tmp
                return TetherFSProtocol.encodeStatResponse(status: .ok, entry: TFSEntry(
                    name: "scratch", isDir: false, isSymlink: true, readOnly: false, hidden: true,
                    symlinkTarget: dir, size: 0, created: 0, modified: 0, accessed: 0, changed: 0))
            }
            let t0 = tfsNowMicros()
            let (status, entry) = backend.stat(path)
            TFSStageStats.shared.add(.stat, micros: tfsNowMicros() - t0)
            return TetherFSProtocol.encodeStatResponse(status: status, entry: entry)
        case .reqRead:
            guard let req = TetherFSProtocol.decodeReadRequest(payload) else {
                return TetherFSProtocol.encodeErrorResponse(status: .io)
            }
            if req.path == TetherFSServer.benchZeroPath {   // link benchmark: no disk work
                return TetherFSProtocol.encodeReadResponse(
                    status: .ok, data: Array(TetherFSServer.benchZeros.prefix(min(Int(req.length), TFSFileMeta.maxRead))))
            }
            let (status, data) = backend.read(req.path, offset: req.offset, length: req.length)
            return TetherFSProtocol.encodeReadResponse(status: status, data: data)
        case .reqDeviceInfo:
            guard let info = backend.deviceInfo() else {
                return TetherFSProtocol.encodeDeviceInfoResponse(status: .notConnected, info: .empty)
            }
            return TetherFSProtocol.encodeDeviceInfoResponse(status: .ok, info: info)
        case .reqCreate:
            guard let r = TetherFSProtocol.decodeCreateRequest(payload) else { return TetherFSProtocol.encodeErrorResponse(status: .io) }
            return TetherFSProtocol.encodeWriteResponse(status: backend.create(r.path, directory: r.directory), value: 0)
        case .reqWrite:
            guard let r = TetherFSProtocol.decodeWriteRequest(payload) else { return TetherFSProtocol.encodeErrorResponse(status: .io) }
            if r.path == TetherFSServer.benchSinkPath {     // link benchmark: discarded
                return TetherFSProtocol.encodeWriteResponse(status: .ok, value: UInt64(r.data.count))
            }
            let (status, n) = backend.write(r.path, offset: r.offset, data: r.data)
            return TetherFSProtocol.encodeWriteResponse(status: status, value: n)
        case .reqTruncate:
            guard let r = TetherFSProtocol.decodeTruncateRequest(payload) else { return TetherFSProtocol.encodeErrorResponse(status: .io) }
            let status = backend.truncate(r.path, size: r.size)
            return TetherFSProtocol.encodeWriteResponse(status: status, value: status == .ok ? r.size : 0)
        case .reqDelete:
            guard let path = TetherFSProtocol.decodeDeleteRequest(payload) else { return TetherFSProtocol.encodeErrorResponse(status: .io) }
            return TetherFSProtocol.encodeWriteResponse(status: backend.delete(path), value: 0)
        case .reqRename:
            guard let r = TetherFSProtocol.decodeRenameRequest(payload) else { return TetherFSProtocol.encodeErrorResponse(status: .io) }
            return TetherFSProtocol.encodeWriteResponse(status: backend.rename(r.from, to: r.to), value: 0)
        case .reqSetAttr:
            guard let r = TetherFSProtocol.decodeSetAttrRequest(payload) else { return TetherFSProtocol.encodeErrorResponse(status: .io) }
            return TetherFSProtocol.encodeWriteResponse(status: backend.setAttributes(r.path, modified: r.modified, flags: r.flags), value: 0)
        case .reqIcon:
            guard let path = TetherFSProtocol.decodeIconRequest(payload) else { return TetherFSProtocol.encodeErrorResponse(status: .io) }
            if let r = backend.icon(path) { return TetherFSProtocol.encodeIconResponse(status: r.status, icon: r.icon, png: r.png) }
            return TetherFSProtocol.encodeIconResponse(status: .ok, icon: .generic, png: [])
        default:
            return TetherFSProtocol.encodeErrorResponse(status: .io)
        }
    }

    static func recvAll(_ c: Int32, _ n: Int) -> [UInt8]? {
        guard n > 0 else { return [] }
        var ok = true
        let buf = [UInt8](unsafeUninitializedCapacity: n) { raw, count in
            var got = 0
            while got < n {
                let r = recv(c, raw.baseAddress!.advanced(by: got), n - got, Int32(MSG_WAITALL))
                if r < 0 && errno == EINTR { continue }  // EINTR is not a closed peer
                if r <= 0 { ok = false; break }
                got += r
            }
            count = got
        }
        return ok ? buf : nil
    }

    static func sendAll(_ c: Int32, _ bytes: [UInt8]) -> Bool {
        #if canImport(Glibc)
        let flags = Int32(MSG_NOSIGNAL)
        #else
        let flags: Int32 = 0
        #endif
        var sent = 0
        let n = bytes.count
        while sent < n {
            let t0 = tfsNowMicros()
            let r = bytes.withUnsafeBytes { raw -> Int in
                send(c, raw.baseAddress!.advanced(by: sent), n - sent, flags)
            }
            TFSIO.noteStall(t0)
            if r < 0 && errno == EINTR { continue }
            if r <= 0 { return false }
            sent += r
        }
        return true
    }
}

/// Keeps recently used files open: per-chunk open and close costs more than the transfer.
/// pread/pwrite make shared handles safe; a handle closes when idle or when its path changes here.
public final class TFSHandleCache: @unchecked Sendable {
    public static let shared = TFSHandleCache()

    private struct Handle {
        var fd: Int32
        var writable: Bool
        var inUse: Int
        var lastUse: UInt64   // monotonic us
        var closeWhenIdle: Bool
    }
    private var map: [String: Handle] = [:]
    private let lock = NSLock()
    private var sweeping = false
    private let idle: UInt64 = 1_500_000
    private let maxOpen = 16

    public func with<T>(_ path: String, writable: Bool, _ body: (Int32) -> T) -> T? {
        lock.lock()
        var fd: Int32 = -1
        if var h = map[path], !h.closeWhenIdle, h.writable || !writable {
            h.inUse += 1
            h.lastUse = tfsNowMicros()
            map[path] = h
            fd = h.fd
        }
        lock.unlock()
        if fd < 0 {
            let opened = open(path, writable ? O_RDWR : O_RDONLY)
            #if canImport(Darwin)
            if opened >= 0 && TFSServerTuning.noCache { _ = fcntl(opened, F_NOCACHE, 1) }
            #endif
            if opened < 0 {
                if writable { // a write-only file still takes writes
                    let w = open(path, O_WRONLY)
                    if w < 0 { return nil }
                    defer { close(w) }
                    return body(w)
                }
                return nil
            }
            lock.lock()
            if let old = map[path], old.inUse == 0 {
                close(old.fd) // replaced by a handle with more access
                map[path] = nil
            }
            if map[path] == nil, map.count < maxOpen {
                map[path] = Handle(fd: opened, writable: writable, inUse: 1, lastUse: tfsNowMicros(), closeWhenIdle: false)
                fd = opened
                startSweepLocked()
                lock.unlock()
            } else {
                lock.unlock()
                defer { close(opened) } // not cached (busy slot or table full): one-shot
                return body(opened)
            }
        }
        let result = body(fd)
        lock.lock()
        if var h = map[path], h.fd == fd {
            h.inUse -= 1
            h.lastUse = tfsNowMicros()
            if h.inUse == 0 && h.closeWhenIdle {
                close(h.fd)
                map[path] = nil
            } else {
                map[path] = h
            }
        }
        lock.unlock()
        return result
    }

    public func invalidate(_ path: String) {
        lock.lock()
        if var h = map[path] {
            if h.inUse == 0 {
                close(h.fd)
                map[path] = nil
            } else {
                h.closeWhenIdle = true
                map[path] = h
            }
        }
        lock.unlock()
    }

    private func startSweepLocked() {
        guard !sweeping else { return }
        sweeping = true
        Thread.detachNewThread { [self] in
            while true {
                Thread.sleep(forTimeInterval: 0.5)
                lock.lock()
                let now = tfsNowMicros()
                for (path, h) in map where h.inUse == 0 && now &- h.lastUse >= idle {
                    close(h.fd)
                    map[path] = nil
                }
                if map.isEmpty {
                    sweeping = false
                    lock.unlock()
                    return
                }
                lock.unlock()
            }
        }
    }
}

/// When the PC last moved file data. Phone-side background work (photo sizing) waits during transfers.
public final class TFSActivity: @unchecked Sendable {
    public static let shared = TFSActivity()
    private let lock = NSLock()
    private var last = Date.distantPast
    public func noteTransfer() { lock.lock(); last = Date(); lock.unlock() }
    public func transferring(within seconds: TimeInterval) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(last) < seconds
    }
}
