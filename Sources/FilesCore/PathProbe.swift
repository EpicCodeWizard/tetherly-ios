import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum ProbeStatus: String, Codable, Sendable {
    /// Directory can be listed and its files opened, or file can be opened.
    case readable
    /// Directory can be listed but the files inside it can't be opened.
    case listOnly
    /// The item exists (stat works) but can't be listed or opened.
    case visibleOnly
    /// Even stat fails with a permission error.
    case denied
    case missing

    public var label: String {
        switch self {
        case .readable: return "Readable"
        case .listOnly: return "Listable only"
        case .visibleOnly: return "Visible, access denied"
        case .denied: return "Access denied"
        case .missing: return "Not found"
        }
    }
}

public struct ProbeResult: Hashable, Sendable {
    public var path: String
    public var status: ProbeStatus
    public var errno: Int32
    public var isDirectory: Bool
    public var isSymlink: Bool
    public var linkTarget: String?
    public var childCount: Int?
    public var size: Int64

    public var reason: String? {
        if status == .readable { return nil }
        if errno == 0 { return status.label }
        return "\(status.label): \(Errno.describe(errno))"
    }
}

public enum Errno {
    private static let names: [Int32: String] = [
        1: "EPERM", 2: "ENOENT", 5: "EIO", 9: "EBADF", 13: "EACCES", 16: "EBUSY", 20: "ENOTDIR",
        21: "EISDIR", 22: "EINVAL", 24: "EMFILE", 30: "EROFS", 35: "EAGAIN", 40: "ELOOP", 62: "ELOOP",
        63: "ENAMETOOLONG", 36: "ENAMETOOLONG", 6: "ENXIO", 19: "ENODEV", 45: "ENOTSUP", 95: "ENOTSUP",
    ]

    public static func name(_ code: Int32) -> String {
        #if canImport(Darwin)
        if code == 62 { return "ELOOP" }
        if code == 63 { return "ENAMETOOLONG" }
        if code == 35 { return "EAGAIN" }
        if code == 45 { return "ENOTSUP" }
        #else
        if code == 40 { return "ELOOP" }
        if code == 36 { return "ENAMETOOLONG" }
        if code == 95 { return "ENOTSUP" }
        #endif
        return names[code] ?? "errno"
    }

    public static func message(_ code: Int32) -> String {
        guard let s = strerror(code) else { return "Error \(code)" }
        return String(cString: s)
    }

    public static func describe(_ code: Int32) -> String {
        "\(message(code)) (\(name(code)) \(code))"
    }
}

struct StatInfo {
    var mode: UInt32
    var size: Int64
    var dev: UInt64
    var ino: UInt64
    var mtime: Int64

    var isDirectory: Bool { mode & 0o170000 == 0o040000 }
    var isSymlink: Bool { mode & 0o170000 == 0o120000 }
    var isRegular: Bool { mode & 0o170000 == 0o100000 }

    static func get(_ path: String, follow: Bool) -> (StatInfo?, Int32) {
        var st = stat()
        let rc = follow ? stat(path, &st) : lstat(path, &st)
        if rc != 0 { return (nil, errno) }
        #if canImport(Darwin)
        let mtime = Int64(st.st_mtimespec.tv_sec)
        #else
        let mtime = Int64(st.st_mtim.tv_sec)
        #endif
        return (StatInfo(mode: UInt32(st.st_mode), size: Int64(st.st_size),
                         dev: UInt64(truncatingIfNeeded: st.st_dev), ino: UInt64(truncatingIfNeeded: st.st_ino),
                         mtime: mtime), 0)
    }
}

enum DirReader {
    /// Excludes "." and ".."; returns the errno when opendir fails.
    static func names(_ path: String, limit: Int = .max) -> ([String], Int32) {
        guard let dir = opendir(path) else { return ([], errno) }
        defer { closedir(dir) }
        var out: [String] = []
        while out.count < limit, let ent = readdir(dir) {
            let name = withUnsafePointer(to: &ent.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: 1024) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            out.append(name)
        }
        return (out, 0)
    }
}

public enum PathProbe {
    public static func probe(_ path: String, sampleFiles: Int = 8) -> ProbeResult {
        var result = ProbeResult(path: path, status: .missing, errno: 0, isDirectory: false,
                                 isSymlink: false, linkTarget: nil, childCount: nil, size: 0)
        let (lst, lerr) = StatInfo.get(path, follow: false)
        guard let lst else {
            result.errno = lerr
            result.status = (lerr == ENOENT || lerr == ENOTDIR) ? .missing : .denied
            return result
        }
        var info = lst
        if lst.isSymlink {
            result.isSymlink = true
            var buf = [CChar](repeating: 0, count: 4096)
            let n = readlink(path, &buf, buf.count - 1)
            if n >= 0 { result.linkTarget = String(decoding: buf[0..<n].map { UInt8(bitPattern: $0) }, as: UTF8.self) }
            let (st, err) = StatInfo.get(path, follow: true)
            guard let st else {
                result.errno = err
                result.status = (err == ENOENT || err == ENOTDIR) ? .missing : .denied
                return result
            }
            info = st
        }
        result.size = info.size
        if info.isDirectory {
            result.isDirectory = true
            let (names, err) = DirReader.names(path)
            if err != 0 {
                result.status = .visibleOnly
                result.errno = err
                return result
            }
            result.childCount = names.count
            var tried = 0, opened = 0
            var lastErr: Int32 = 0
            for name in names where tried < sampleFiles {
                let child = path.hasSuffix("/") ? path + name : path + "/" + name
                guard let cs = StatInfo.get(child, follow: false).0, cs.isRegular else { continue }
                tried += 1
                let fd = open(child, O_RDONLY | O_NONBLOCK)
                if fd >= 0 { opened += 1; close(fd) } else { lastErr = errno }
            }
            if tried > 0 && opened == 0 {
                result.status = .listOnly
                result.errno = lastErr
            } else {
                result.status = .readable
            }
        } else {
            let fd = open(path, O_RDONLY | O_NONBLOCK)
            if fd >= 0 {
                close(fd)
                result.status = .readable
            } else {
                result.errno = errno
                result.status = .visibleOnly
            }
        }
        return result
    }

    public static func isWritable(_ path: String) -> Bool {
        Glue.access(path, W_OK) == 0
    }

    /// One access(R_OK) call, so a denied row greys before it paints; the full probe runs on a miss.
    public static func isReadable(_ path: String) -> Bool {
        Glue.access(path, R_OK) == 0
    }

    public static func access(_ path: String) -> (read: Bool, write: Bool, execute: Bool) {
        (Glue.access(path, R_OK) == 0, Glue.access(path, W_OK) == 0, Glue.access(path, X_OK) == 0)
    }

    public static func list(_ path: String) -> (names: [String], errno: Int32) {
        DirReader.names(path)
    }

    public static func permissionString(mode: UInt32) -> String {
        let type: Character
        switch mode & 0o170000 {
        case 0o040000: type = "d"
        case 0o120000: type = "l"
        case 0o020000: type = "c"
        case 0o060000: type = "b"
        case 0o010000: type = "p"
        case 0o140000: type = "s"
        default: type = "-"
        }
        var s = String(type)
        let bits: [(UInt32, Character)] = [(0o400, "r"), (0o200, "w"), (0o100, "x"), (0o40, "r"), (0o20, "w"),
                                           (0o10, "x"), (0o4, "r"), (0o2, "w"), (0o1, "x")]
        for (bit, ch) in bits { s.append(mode & bit != 0 ? ch : "-") }
        return s
    }

    public static func mode(_ path: String) -> UInt32? {
        StatInfo.get(path, follow: false).0?.mode
    }
}

private enum Glue {
    static func access(_ path: String, _ mode: Int32) -> Int32 {
        #if canImport(Darwin)
        return Darwin.access(path, mode)
        #else
        return Glibc.access(path, mode)
        #endif
    }
}

extension PathProbe {
    /// One lstat per child and no open(), so the access walk can recurse cheaply.
    public static func children(_ dir: String) -> (items: [(name: String, isDirectory: Bool, isSymlink: Bool)], errno: Int32) {
        let (names, err) = DirReader.names(dir)
        if err != 0 { return ([], err) }
        var out: [(name: String, isDirectory: Bool, isSymlink: Bool)] = []
        out.reserveCapacity(names.count)
        for n in names {
            let p = dir == "/" ? "/" + n : dir + "/" + n
            let st = StatInfo.get(p, follow: false).0
            out.append((name: n, isDirectory: st?.isDirectory ?? false, isSymlink: st?.isSymlink ?? false))
        }
        return (out, 0)
    }
}

extension ProbeResult {
    public var record: AccessRecord {
        AccessRecord(status: status, errno: errno, isDirectory: isDirectory, isSymlink: isSymlink,
                     childCount: childCount, size: size, linkTarget: linkTarget)
    }
}
