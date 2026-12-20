import Foundation
#if canImport(Darwin)
import Darwin
private let streamType = SOCK_STREAM
private let sendFlags: Int32 = 0
#elseif canImport(Glibc)
import Glibc
private let streamType = Int32(SOCK_STREAM.rawValue)
private let sendFlags = Int32(MSG_NOSIGNAL)
#endif

private func sysClose(_ fd: Int32) { _ = close(fd) }
private func sysSend(_ fd: Int32, _ p: UnsafeRawPointer, _ n: Int) -> Int { send(fd, p, n, sendFlags) }

/// One coordination connection, whatever carries the bytes: a TCP socket (the cable, through
/// usbmux) or Bluetooth LE (`Sources/LinkProbe/BLELink.swift`). Lines in, lines out.
public protocol CoordConnection: AnyObject {
    var onLine: ((String) -> Void)? { get set }
    var onClose: (() -> Void)? { get set }
    func startReading()
    /// Writes the whole string (lines end with LF); may block briefly.
    func send(_ s: String)
    func close()
}

public struct LineServerError: Error, CustomStringConvertible {
    public let description: String
}

/// A loopback TCP listener for newline-delimited text, on plain POSIX sockets so the same code
/// runs on the phone (usbmux forwards to 127.0.0.1) and in the Linux host tests.
public final class LineServer {
    public let port: UInt16
    public var onConnect: ((LineConnection) -> Void)?
    private var fd: Int32 = -1
    private let lock = NSLock()
    private var running = false
    private var alive = false
    private var done: DispatchSemaphore?

    public init(port: UInt16) { self.port = port }

    /// Binds 127.0.0.1:`port` (0 = any free port) and starts accepting. Returns the bound port.
    public func start() throws -> UInt16 {
        let s = socket(AF_INET, streamType, 0)
        guard s >= 0 else { throw LineServerError(description: "socket: errno \(errno)") }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var a = sockaddr_in()
        #if canImport(Darwin)
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard rc == 0 else {
            let e = errno; close(s)
            throw LineServerError(description: "bind 127.0.0.1:\(port): errno \(e)\(e == EADDRINUSE ? " (address in use)" : "")")
        }
        guard listen(s, 4) == 0 else { let e = errno; close(s); throw LineServerError(description: "listen: errno \(e)") }
        var bound = sockaddr_in(); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &len) } }
        let sem = DispatchSemaphore(value: 0)
        lock.lock(); fd = s; running = true; alive = true; done = sem; lock.unlock()
        let t = Thread { [weak self] in
            self?.acceptLoop(s)
            sem.signal()
        }
        t.name = "com.tetherly.dev.linkprobe.accept"
        t.start()
        return UInt16(bigEndian: bound.sin_port)
    }

    /// Stops accepting and waits (briefly) for the socket to close, so the port can be bound again.
    public func stop() {
        lock.lock(); running = false; let sem = done; done = nil; lock.unlock()
        _ = sem?.wait(timeout: .now() + 0.5)
    }

    /// False once stopped, or once the socket died: iOS reclaims the listening sockets of a
    /// suspended app, and the port is free again (usbmux then answers "refused").
    public var isListening: Bool { lock.lock(); defer { lock.unlock() }; return running && alive }

    private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    private func acceptLoop(_ s: Int32) {
        defer { lock.lock(); alive = false; lock.unlock() }
        var failures = 0
        while isRunning {
            var p = pollfd(fd: s, events: Int16(POLLIN), revents: 0)
            let n = poll(&p, 1, 50)
            if n < 0 && errno != EINTR { break }
            if n <= 0 { continue }
            if p.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 { break }
            let c = accept(s, nil, nil)
            if c < 0 {
                let e = errno
                if e == EINTR || e == EAGAIN || e == EWOULDBLOCK || e == ECONNABORTED {
                    failures += 1
                    if failures > 20 { break }
                    usleep(10_000)
                    continue
                }
                break
            }
            failures = 0
            #if canImport(Darwin)
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            #endif
            var nd: Int32 = 1
            setsockopt(c, Int32(IPPROTO_TCP), TCP_NODELAY, &nd, socklen_t(MemoryLayout<Int32>.size))
            onConnect?(LineConnection(fd: c))
        }
        close(s)
    }
}

/// One accepted connection. `onLine` and `onClose` run on the connection's reader thread.
public final class LineConnection: CoordConnection {
    private let fd: Int32
    private let lock = NSLock()
    private var closed = false
    public var onLine: ((String) -> Void)?
    public var onClose: (() -> Void)?

    init(fd: Int32) { self.fd = fd }

    public func startReading() {
        let t = Thread { [self] in self.readLoop() }
        t.name = "com.tetherly.dev.linkprobe.read"
        t.start()
    }

    private var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }

    private func readLoop() {
        var lb = LineBuffer()
        var buf = [UInt8](repeating: 0, count: 65536)
        while !isClosed {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let r = poll(&p, 1, 200)
            if r == 0 { continue }
            if r < 0 { if errno == EINTR { continue }; break }
            let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if n < 0, errno == EINTR || errno == EAGAIN { continue }   // a signal must not end the connection
            if n <= 0 { break }
            for line in lb.push(Array(buf[0..<n])) { onLine?(line) }
        }
        lock.lock(); closed = true; lock.unlock()
        sysClose(fd)
        onClose?()
    }

    /// Writes the whole string (blocking; the lines are small).
    public func send(_ s: String) {
        lock.lock(); defer { lock.unlock() }
        if closed { return }
        let bytes = Array(s.utf8)
        var off = 0
        while off < bytes.count {
            let n = bytes.withUnsafeBytes { sysSend(fd, $0.baseAddress! + off, bytes.count - off) }
            if n < 0 { if errno == EINTR || errno == EAGAIN { continue }; break }
            off += n
        }
    }

    /// Closes the connection; the reader thread notices within 200 ms and calls `onClose`.
    public func close() {
        lock.lock(); defer { lock.unlock() }
        if closed { return }
        closed = true
        shutdown(fd, Int32(SHUT_RDWR))
    }
}
