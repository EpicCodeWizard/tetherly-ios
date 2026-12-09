import Dispatch
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Server switches. Set before `TetherFSServer.start()`; read on the serving threads.
public enum TFSServerTuning {
    public enum ReadPath: String, Sendable {
        /// Kernel sendfile, cable only. Never on iOS: see `sendfileAllowed`.
        case sendfile
        case pread
    }
    /// The iOS sandbox kills any app that calls sendfile (SIGSYS, cannot be caught), so only the
    /// Linux host tests use it. On Apple devices READ always uses pread.
    #if canImport(Darwin)
    public static let sendfileAllowed = false
    nonisolated(unsafe) public static var readPath: ReadPath = .pread
    #else
    public static let sendfileAllowed = true
    nonisolated(unsafe) public static var readPath: ReadPath = .sendfile
    #endif
    /// F_RDADVISE (posix_fadvise WILLNEED on Linux) for a READ's whole range before the first piece.
    nonisolated(unsafe) public static var readAdvise = true
    /// Off: the link is far slower than flash, and the cache serves re-reads.
    nonisolated(unsafe) public static var noCache = false
    /// SO_SNDBUF / SO_RCVBUF sizes tried in order on the listener; empty leaves kernel autotuning on.
    nonisolated(unsafe) public static var socketBuffers: [Int32] = TFSServerTuning.defaultSocketBuffers
    public static let defaultSocketBuffers: [Int32] = [4 << 20, 2 << 20, 1 << 20]
    /// Bytes of file data sent with the header, so the first bytes leave after one small read.
    nonisolated(unsafe) public static var firstPiece = 64 * 1024
    /// A send call that blocks longer than this counts as a stall.
    public static let stallMicros: UInt64 = 20_000
    /// Set when sendfile failed with "not supported" before sending anything: pread from then on.
    nonisolated(unsafe) static var sendfileBroken = false
}

@inline(__always) func tfsNowMicros() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1000 }

public final class TFSStageStats: @unchecked Sendable {
    public static let shared = TFSStageStats()

    public enum Stage: Int, CaseIterable, Sendable {
        case readFirstByte, readReply, write, list, stat, tree, sendStall
        public var name: String {
            switch self {
            case .readFirstByte: return "read first byte"
            case .readReply: return "read reply"
            case .write: return "write"
            case .list: return "list"
            case .stat: return "stat"
            case .tree: return "tree"
            case .sendStall: return "send stall"
            }
        }
    }

    public struct Summary: Sendable, Equatable {
        public var name: String
        public var p50: UInt64
        public var p99: UInt64
        public var max: UInt64
        public var n: Int
    }

    private let lock = NSLock()
    private var samples: [[UInt32]] = Array(repeating: [], count: Stage.allCases.count)
    private var bytes: UInt64 = 0
    private static let cap = 8192
    private var started: UInt64 = 0
    private var firstAnswer: UInt64 = 0
    private var snd: Int32 = 0, rcv: Int32 = 0

    public func add(_ stage: Stage, micros: UInt64) {
        let v = UInt32(min(micros, UInt64(UInt32.max)))
        lock.lock()
        if samples[stage.rawValue].count < Self.cap { samples[stage.rawValue].append(v) }
        lock.unlock()
    }

    public func addBytes(_ n: Int) { lock.lock(); bytes &+= UInt64(n); lock.unlock() }

    func markStarted() { lock.lock(); started = tfsNowMicros(); firstAnswer = 0; lock.unlock() }

    func markAnswered() {
        lock.lock()
        if firstAnswer == 0 && started != 0 { firstAnswer = tfsNowMicros() }
        lock.unlock()
    }

    public var startToFirstAnswer: UInt64? {
        lock.lock(); defer { lock.unlock() }
        return firstAnswer == 0 ? nil : firstAnswer - started
    }

    func noteBuffers(snd: Int32, rcv: Int32) { lock.lock(); self.snd = snd; self.rcv = rcv; lock.unlock() }

    public var socketBuffers: (snd: Int32, rcv: Int32) { lock.lock(); defer { lock.unlock() }; return (snd, rcv) }

    public func drain() -> (stages: [Summary], bytes: UInt64) {
        lock.lock()
        let taken = samples
        let moved = bytes
        samples = Array(repeating: [], count: Stage.allCases.count)
        bytes = 0
        lock.unlock()
        var out: [Summary] = []
        for stage in Stage.allCases {
            var s = taken[stage.rawValue]
            if s.isEmpty { continue }
            s.sort()
            let at = { (q: Double) -> UInt64 in UInt64(s[min(s.count - 1, Int(Double(s.count - 1) * q + 0.5))]) }
            out.append(Summary(name: stage.name, p50: at(0.5), p99: at(0.99), max: UInt64(s[s.count - 1]), n: s.count))
        }
        return (out, moved)
    }
}

enum TFSIO {
    #if canImport(Glibc)
    static let sendFlags = Int32(MSG_NOSIGNAL)
    #else
    static let sendFlags: Int32 = 0   // SO_NOSIGPIPE is set on every accepted socket
    #endif

    static func sendParts(_ sock: Int32, _ parts: [UnsafeRawBufferPointer]) -> Bool {
        var iovs = parts.filter { $0.count > 0 }.map {
            iovec(iov_base: UnsafeMutableRawPointer(mutating: $0.baseAddress!), iov_len: $0.count)
        }
        var first = 0
        while first < iovs.count {
            let t0 = tfsNowMicros()
            let n = iovs.withUnsafeMutableBufferPointer { buf -> Int in
                var msg = msghdr()
                msg.msg_iov = buf.baseAddress! + first
                #if canImport(Glibc)
                msg.msg_iovlen = buf.count - first
                #else
                msg.msg_iovlen = Int32(buf.count - first)
                #endif
                return sendmsg(sock, &msg, sendFlags)
            }
            noteStall(t0)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return false }
            var left = n
            while left > 0 && first < iovs.count {
                if left >= iovs[first].iov_len {
                    left -= iovs[first].iov_len
                    first += 1
                } else {
                    iovs[first].iov_base = iovs[first].iov_base! + left
                    iovs[first].iov_len -= left
                    left = 0
                }
            }
        }
        return true
    }

    @inline(__always) static func noteStall(_ t0: UInt64) {
        let d = tfsNowMicros() - t0
        if d >= TFSServerTuning.stallMicros { TFSStageStats.shared.add(.sendStall, micros: d) }
    }

    static func recvInto(_ sock: Int32, _ dst: UnsafeMutableRawPointer, _ n: Int) -> Bool {
        var got = 0
        while got < n {
            let r = recv(sock, dst + got, n - got, Int32(MSG_WAITALL))
            if r < 0 && errno == EINTR { continue }
            if r <= 0 { return false }
            got += r
        }
        return true
    }

    static func advise(_ fd: Int32, offset: UInt64, count: Int) {
        guard TFSServerTuning.readAdvise, count > 0 else { return }
        #if canImport(Darwin)
        var ra = radvisory(ra_offset: off_t(offset), ra_count: Int32(min(count, Int(Int32.max))))
        _ = fcntl(fd, F_RDADVISE, &ra)
        #else
        _ = posix_fadvise(fd, off_t(offset), off_t(count), Int32(POSIX_FADV_WILLNEED))
        #endif
    }

    enum SendFileResult { case done, eof, failed, unsupported }

    /// `.unsupported` only when nothing was sent.
    static func sendFile(_ sock: Int32, _ fd: Int32, offset: UInt64, count: Int, head: UnsafeRawBufferPointer) -> SendFileResult {
        // never make the call where the sandbox kills the process for it
        guard TFSServerTuning.sendfileAllowed else { return .unsupported }
        var hSent = 0, fSent = 0
        let hLen = head.count
        while fSent < count {
            let t0 = tfsNowMicros()
            var moved = 0
            var rc: Int32 = 0
            var err: Int32 = 0
            #if canImport(Darwin)
            // Darwin counts header bytes in len and returns header + file bytes sent
            var len = off_t((hLen - hSent) + (count - fSent))
            if hSent < hLen {
                var iov = iovec(iov_base: UnsafeMutableRawPointer(mutating: head.baseAddress! + hSent), iov_len: hLen - hSent)
                rc = withUnsafeMutablePointer(to: &iov) { p -> Int32 in
                    var hdtr = sf_hdtr(headers: p, hdr_cnt: 1, trailers: nil, trl_cnt: 0)
                    return Darwin.sendfile(fd, sock, off_t(offset) + off_t(fSent), &len, &hdtr, 0)
                }
            } else {
                rc = Darwin.sendfile(fd, sock, off_t(offset) + off_t(fSent), &len, nil, 0)
            }
            if rc != 0 { err = errno }
            moved = Int(len)
            #else
            if hSent < hLen {
                let r = send(sock, head.baseAddress! + hSent, hLen - hSent, sendFlags | Int32(MSG_MORE))
                if r < 0 { err = errno; rc = -1 } else { moved = r }
            } else {
                var off = off_t(offset) + off_t(fSent)
                let r = Glibc.sendfile(sock, fd, &off, count - fSent)
                if r < 0 { err = errno; rc = -1 } else { moved = r }
            }
            #endif
            noteStall(t0)
            let toHead = min(moved, hLen - hSent)
            hSent += toHead
            fSent += moved - toHead
            if rc != 0 {
                if err == EINTR || err == EAGAIN { continue }
                if hSent == 0 && fSent == 0 && (err == ENOTSUP || err == EOPNOTSUPP || err == EINVAL || err == ENOTSOCK || err == ENOSYS) {
                    return .unsupported
                }
                return .failed
            }
            if moved == 0 && hSent == hLen { return .eof }   // the file ended early
        }
        return .done
    }
}

/// Owned by one connection thread, reused across its requests.
final class TFSConnBuffer {
    /// Why the last streamed READ gave up, for the connection-end log.
    var note = ""
    private(set) var base: UnsafeMutableRawPointer
    private(set) var capacity: Int
    /// A larger buffer is released after the request.
    static let keep = 8 << 20

    init(_ capacity: Int) {
        self.capacity = max(capacity, 64)
        base = UnsafeMutableRawPointer.allocate(byteCount: self.capacity, alignment: 16)
    }
    deinit { base.deallocate() }

    func reserve(_ n: Int) {
        guard n > capacity else { return }
        base.deallocate()
        capacity = n
        base = UnsafeMutableRawPointer.allocate(byteCount: n, alignment: 16)
    }

    func trim() {
        guard capacity > TFSConnBuffer.keep else { return }
        base.deallocate()
        capacity = 256 * 1024
        base = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
    }
}
