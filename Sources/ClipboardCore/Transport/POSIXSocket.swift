import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif

/// Socket failure from the POSIX transport. Carries only an operation name and errno.
public struct POSIXTransportError: Error, Sendable, Equatable, CustomStringConvertible {
    public var operation: String
    public var code: Int32
    public init(_ operation: String, _ code: Int32) { self.operation = operation; self.code = code }
    public var description: String { code == 0 ? "\(operation) failed" : "\(operation) failed (errno \(code))" }
    static func last(_ op: String) -> POSIXTransportError { POSIXTransportError(op, errno) }
    static let closed = POSIXTransportError("socket closed", 0)
}

private func sysClose(_ fd: Int32) { _ = close(fd) }
private let streamType: Int32 = {
    #if canImport(Glibc) || canImport(Musl)
    return Int32(SOCK_STREAM.rawValue)
    #else
    return SOCK_STREAM
    #endif
}()
private let pollSliceMS: Int32 = 20

private func loopbackAddress(port: UInt16) -> sockaddr_in {
    var a = sockaddr_in()
    #if canImport(Darwin)
    a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    #endif
    a.sin_family = sa_family_t(AF_INET)
    a.sin_port = port.bigEndian
    a.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
    return a
}

private func setNonBlocking(_ fd: Int32) {
    let flags = fcntl(fd, F_GETFL, 0)
    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
}

private func configureStreamSocket(_ fd: Int32) {
    var one: Int32 = 1
    #if canImport(Darwin)
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    #endif
    _ = setsockopt(fd, Int32(IPPROTO_TCP), TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
    setNonBlocking(fd)
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func cancel() { lock.withLock { value = true } }
    var isCancelled: Bool { lock.withLock { value } }
}

/// Runs a blocking poll loop on a Dispatch thread; the body checks the flag between short poll slices.
func runBlocking<T: Sendable>(_ body: @escaping @Sendable (CancelFlag) throws -> T) async throws -> T {
    let flag = CancelFlag()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, any Error>) in
            DispatchQueue.global().async {
                do { c.resume(returning: try body(flag)) } catch { c.resume(throwing: error) }
            }
        }
    } onCancel: {
        flag.cancel()
    }
}

/// Polls `fd` for `events` until ready, cancelled or the deadline passes. Returns false on deadline.
private func waitReady(_ fd: Int32, events: Int16, flag: CancelFlag, deadline: ContinuousClock.Instant?) throws -> Bool {
    while true {
        if flag.isCancelled { throw CancellationError() }
        var slice = pollSliceMS
        if let deadline {
            let left = ContinuousClock.now.duration(to: deadline)
            if left <= .zero { return false }
            let ms = left.components.seconds * 1000 + left.components.attoseconds / 1_000_000_000_000_000
            slice = Int32(min(Int64(slice), max(1, ms)))
        }
        var p = pollfd(fd: fd, events: events, revents: 0)
        let r = poll(&p, 1, slice)
        if r < 0 {
            if errno == EINTR { continue }
            throw POSIXTransportError.last("poll")
        }
        if r > 0 { return true }
    }
}

/// Owns the descriptor.
public final class POSIXSocketStream: ByteStream, @unchecked Sendable {
    private let lock = NSLock()
    private let fd: Int32
    private var closed = false
    private var released = false
    private var inFlight = 0

    public init(fd: Int32) {
        self.fd = fd
        configureStreamSocket(fd)
    }

    deinit { if !released { sysClose(fd) } }

    public static func connectLoopback(port: UInt16, timeout: Duration = .seconds(2)) async throws -> POSIXSocketStream {
        let fd = try await runBlocking { flag -> Int32 in
            let fd = socket(AF_INET, streamType, 0)
            guard fd >= 0 else { throw POSIXTransportError.last("socket") }
            setNonBlocking(fd)
            var addr = loopbackAddress(port: port)
            let r = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if r != 0 {
                guard errno == EINPROGRESS else { let e = POSIXTransportError.last("connect"); sysClose(fd); throw e }
                do {
                    guard try waitReady(fd, events: Int16(POLLOUT), flag: flag,
                                        deadline: .now + timeout) else {
                        sysClose(fd); throw POSIXTransportError("connect timed out", 0)
                    }
                } catch { sysClose(fd); throw error }
                var err: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
                if err != 0 { sysClose(fd); throw POSIXTransportError("connect", err) }
            }
            return fd
        }
        return POSIXSocketStream(fd: fd)
    }

    private func acquire() throws -> Int32 {
        try lock.withLock {
            if closed { throw POSIXTransportError.closed }
            inFlight += 1
            return fd
        }
    }

    private func release() {
        let shouldClose: Bool = lock.withLock {
            inFlight -= 1
            if closed && inFlight == 0 && !released { released = true; return true }
            return false
        }
        if shouldClose { sysClose(fd) }
    }

    public func read(max: Int) async throws -> Data {
        let fd = try acquire()
        defer { release() }
        let n = Swift.max(1, max)
        return try await runBlocking { [self] flag in
            var buf = [UInt8](repeating: 0, count: n)
            while true {
                if isClosed { return Data() }
                _ = try waitReady(fd, events: Int16(POLLIN), flag: flag, deadline: nil)
                let r = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress, n, 0) }
                if r > 0 { return Data(buf[0..<r]) }
                if r == 0 { return Data() }
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { continue }
                if isClosed { return Data() }
                throw POSIXTransportError.last("recv")
            }
        }
    }

    public func write(_ d: Data) async throws {
        guard !d.isEmpty else { return }
        let fd = try acquire()
        defer { release() }
        try await runBlocking { [self] flag in
            let bytes = [UInt8](d)
            var off = 0
            while off < bytes.count {
                if isClosed { throw POSIXTransportError.closed }
                let r = bytes.withUnsafeBytes { p -> Int in
                    #if canImport(Glibc) || canImport(Musl)
                    return send(fd, p.baseAddress! + off, bytes.count - off, Int32(MSG_NOSIGNAL))
                    #else
                    return send(fd, p.baseAddress! + off, bytes.count - off, 0)
                    #endif
                }
                if r > 0 { off += r; continue }
                if r < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                    _ = try waitReady(fd, events: Int16(POLLOUT), flag: flag, deadline: nil)
                    continue
                }
                throw POSIXTransportError.last("send")
            }
        }
    }

    private var isClosed: Bool { lock.withLock { closed } }

    /// Graceful close: half-closes the write side, drains the read side for up to `drain`, then closes.
    /// Closing with unread input makes the kernel send a reset, which can destroy a final ERROR frame in flight.
    public func close() async { await close(drain: .milliseconds(200)) }

    public func close(drain: Duration) async {
        guard let fd = try? acquire() else { return }
        _ = shutdown(fd, Int32(SHUT_WR))
        let deadline = ContinuousClock.now + drain
        _ = try? await runBlocking { [self] flag in
            var buf = [UInt8](repeating: 0, count: 4096)
            while !isClosed {
                guard try waitReady(fd, events: Int16(POLLIN), flag: flag, deadline: deadline) else { return }
                let r = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress, 4096, 0) }
                if r == 0 { return }
                if r < 0 && !(errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) { return }
            }
        }
        release()
        closeNow()
    }

    /// Synchronous close: shuts the socket down at once; the descriptor is released when no call uses it.
    public func closeNow() {
        let shouldClose: Bool = lock.withLock {
            if closed { return false }
            closed = true
            _ = shutdown(fd, Int32(SHUT_RDWR))
            if inFlight == 0 && !released { released = true; return true }
            return false
        }
        if shouldClose { sysClose(fd) }
    }
}

/// A listening TCP socket bound to 127.0.0.1 only.
public final class POSIXListener: @unchecked Sendable {
    private let lock = NSLock()
    private let fd: Int32
    private var closed = false
    public let port: UInt16

    public init(port: UInt16, backlog: Int32 = 4) throws {
        let fd = socket(AF_INET, streamType, 0)
        guard fd >= 0 else { throw POSIXTransportError.last("socket") }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = loopbackAddress(port: port)
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard r == 0 else { let e = POSIXTransportError.last("bind"); sysClose(fd); throw e }
        guard listen(fd, backlog) == 0 else { let e = POSIXTransportError.last("listen"); sysClose(fd); throw e }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        setNonBlocking(fd)
        self.fd = fd
        self.port = UInt16(bigEndian: bound.sin_port)
    }

    deinit { close() }

    /// Waits for one connection. Throws `BridgeError.noPC` when none arrives within `timeout`.
    public func accept(timeout: Duration) async throws -> POSIXSocketStream {
        let fd = self.fd
        let deadline = ContinuousClock.now + timeout
        let client = try await runBlocking { [self] flag -> Int32 in
            while true {
                if isClosed { throw POSIXTransportError.closed }
                guard try waitReady(fd, events: Int16(POLLIN), flag: flag, deadline: deadline) else {
                    throw BridgeError.noPC
                }
                let c = sysAccept(fd)
                if c >= 0 { return c }
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR || errno == ECONNABORTED { continue }
                throw POSIXTransportError.last("accept")
            }
        }
        return POSIXSocketStream(fd: client)
    }

    private var isClosed: Bool { lock.withLock { closed } }

    public func close() {
        let doClose: Bool = lock.withLock {
            if closed { return false }
            closed = true
            return true
        }
        if doClose { sysClose(fd) }
    }
}

private func sysAccept(_ fd: Int32) -> Int32 { accept(fd, nil, nil) }

public struct POSIXLoopbackAcceptor: WiredAcceptor {
    public init() {}

    public func acceptOne(port: UInt16, timeout: Duration) async throws -> any ByteStream {
        let listener = try POSIXListener(port: port)
        defer { listener.close() }
        return try await listener.accept(timeout: timeout)
    }
}
