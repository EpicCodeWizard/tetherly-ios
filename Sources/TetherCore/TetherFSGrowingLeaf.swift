import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// A virtual leaf whose bytes are still arriving; a READ waits only for its own range.
/// Past `memoryLimit`, or with a larger declared size, the bytes spill to a temp file.
public final class TFSGrowingLeaf: @unchecked Sendable {
    public static let memoryLimit = 32 << 20
    /// A read with no new bytes for this long gives up; the PC retries.
    nonisolated(unsafe) public static var stallTimeout: TimeInterval = 30

    public let declared: UInt64
    private let cond = NSCondition()
    private var mem: [UInt8] = []
    private var fd: Int32 = -1
    private var path: String?
    private var count = 0
    private var done = false
    private var failed = false
    private let dir: String

    public init(declared: UInt64, tempDir: String = NSTemporaryDirectory()) {
        self.declared = declared
        dir = tempDir
        if declared <= UInt64(TFSGrowingLeaf.memoryLimit) { mem.reserveCapacity(Int(declared)) }
    }

    deinit {
        if fd >= 0 { close(fd) }
        if let path { unlink(path) }
    }

    public var memoryBudget: UInt64 {
        declared == 0 ? UInt64(TFSGrowingLeaf.memoryLimit) : (declared <= UInt64(TFSGrowingLeaf.memoryLimit) ? declared : 0)
    }

    public func append(_ chunk: Data) {
        chunk.withUnsafeBytes { append(bytes: $0) }
    }

    public func append(bytes: UnsafeRawBufferPointer) {
        guard bytes.count > 0 else { return }
        cond.lock()
        defer { cond.broadcast(); cond.unlock() }
        if done || failed { return }
        if fd < 0 && (declared > UInt64(TFSGrowingLeaf.memoryLimit) || count + bytes.count > TFSGrowingLeaf.memoryLimit) {
            if !spillLocked() { failed = true; return }
        }
        if fd >= 0 {
            var off = 0
            while off < bytes.count {
                let w = pwrite(fd, bytes.baseAddress! + off, bytes.count - off, off_t(count + off))
                if w < 0 && errno == EINTR { continue }
                if w <= 0 { failed = true; return }
                off += w
            }
        } else {
            mem.append(contentsOf: bytes)
        }
        count += bytes.count
    }

    private func spillLocked() -> Bool {
        let p = (dir as NSString).appendingPathComponent("tetherfs-leaf-\(UUID().uuidString)")
        let f = open(p, O_RDWR | O_CREAT | O_EXCL, 0o600)
        guard f >= 0 else { return false }
        fd = f
        path = p
        var off = 0
        let ok = mem.withUnsafeBytes { raw -> Bool in
            while off < raw.count {
                let w = pwrite(f, raw.baseAddress! + off, raw.count - off, off_t(off))
                if w < 0 && errno == EINTR { continue }
                if w <= 0 { return false }
                off += w
            }
            return true
        }
        mem = []
        return ok
    }

    public func finish(ok: Bool) {
        cond.lock()
        if ok { done = true } else { failed = true }
        cond.broadcast()
        cond.unlock()
    }

    public var isFailed: Bool { cond.lock(); defer { cond.unlock() }; return failed }

    /// Blocks until the range is in. Io when the stream failed or stalled first.
    public func read(offset: UInt64, length: UInt32) -> (TFSStatus, [UInt8]) {
        let cap = min(Int(length), TFSFileMeta.maxRead)
        var need = offset &+ UInt64(cap)
        if declared > 0 { need = min(need, declared) }
        cond.lock()
        var seen = count
        var deadline = Date().addingTimeInterval(TFSGrowingLeaf.stallTimeout)
        while UInt64(count) < need && !done && !failed {
            if !cond.wait(until: deadline) {
                if count == seen { cond.unlock(); return (.io, []) }
                seen = count
                deadline = Date().addingTimeInterval(TFSGrowingLeaf.stallTimeout)
            }
        }
        if failed && UInt64(count) < need { cond.unlock(); return (.io, []) }
        let have = UInt64(count)
        let start = Int(min(offset, have))
        let end = Int(min(have, UInt64(start) + UInt64(cap)))
        let out: [UInt8]
        if fd >= 0 {
            let f = fd
            cond.unlock()   // the file only grows; the range read is already written
            let n = end - start
            var failedRead = false
            out = [UInt8](unsafeUninitializedCapacity: n) { raw, got in
                var total = 0
                while total < n {
                    let r = pread(f, raw.baseAddress! + total, n - total, off_t(start + total))
                    if r < 0 && errno == EINTR { continue }
                    if r <= 0 { failedRead = true; break }
                    total += r
                }
                got = total
            }
            if failedRead { return (.io, []) }
            return (.ok, out)
        }
        out = Array(mem[start..<end])
        cond.unlock()
        return (.ok, out)
    }

    /// Blocks until the stream ends; nil if it failed or stalled.
    public func finalSize() -> UInt64? {
        cond.lock(); defer { cond.unlock() }
        var seen = count
        var deadline = Date().addingTimeInterval(TFSGrowingLeaf.stallTimeout)
        while !done && !failed {
            if !cond.wait(until: deadline) {
                if count == seen { return nil }
                seen = count
                deadline = Date().addingTimeInterval(TFSGrowingLeaf.stallTimeout)
            }
        }
        return failed ? nil : UInt64(count)
    }
}
