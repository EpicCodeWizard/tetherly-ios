import CameraRuntime
import DataLink
import Darwin
import Foundation

/// The camera's data link service. The PC opens "camera" twice: the sideband (interactive) and
/// the video (realtime). Each channel is bridged to a local socket pair whose other end goes to
/// the C transport, so the frame path still writes Annex-B to a descriptor and the protocol bytes
/// are unchanged. The encoder is not touched here.
final class CameraLink: @unchecked Sendable {
    static let shared = CameraLink()
    static let service = "camera"

    private let lock = NSLock()
    private var video: OpaquePointer?
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var arrivals: UInt64 = 0
    /// newest channel per kind (true = video); an older one that waited is dropped, not adopted
    private var latest: [Bool: UInt64] = [:]

    private init() {}

    private func locked<T>(_ f: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return f()
    }

    /// At launch, so the data link's first session already lists the service.
    func register() {
        DataLink.shared.register(Self.service, highBandwidth: true) { channel in
            await CameraLink.shared.serve(channel)
        }
    }

    /// The transport thread runs: channels opened before the camera was on go to it now.
    func attach(_ v: OpaquePointer) {
        let w: [CheckedContinuation<Void, Never>] = locked {
            video = v
            defer { waiting = [] }
            return waiting
        }
        for c in w { c.resume() }
    }

    private func arrived(video isVideo: Bool) -> UInt64 {
        locked {
            arrivals += 1
            latest[isVideo] = arrivals
            return arrivals
        }
    }

    /// Held until the camera's transport runs, so the PC's Hello wait spans the user turning
    /// the camera on.
    private func transportReady() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let ready: Bool = locked {
                if video != nil { return true }
                waiting.append(c)
                return false
            }
            if ready { c.resume() }
        }
    }

    /// Under the lock, so adoption order follows arrival order.
    private func handOver(_ fd: Int32, video isVideo: Bool, seq: UInt64) -> Bool {
        locked {
            guard let v = video, latest[isVideo] == seq else { return false }
            cf_transport_adopt(v, fd, isVideo)
            return true
        }
    }

    private func serve(_ ch: DataChannel) async {
        let isVideo = ch.priority == .realtime
        let seq = arrived(video: isVideo)
        // the PC opening the camera is what starts it; the last channel ending stops it
        await MainActor.run { CameraModule.shared.pcChannel(opened: true) }
        defer { Task { @MainActor in CameraModule.shared.pcChannel(opened: false) } }
        await transportReady()
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { ch.close(); return }
        let mine = pair[0], theirs = pair[1]
        Self.tune(mine)
        Self.tune(theirs)
        guard handOver(theirs, video: isVideo, seq: seq) else {
            close(mine); close(theirs); ch.close()
            return
        }
        let readerDone = DispatchSemaphore(value: 0)
        Self.pumpToChannel(fd: mine, ch: ch, done: readerDone)
        // PC to phone: sideband messages; the PC sends nothing on the video channel
        do {
            while let d = try await ch.receive() {
                if !Self.writeAll(mine, d) { break }
            }
        } catch {}
        // the transport thread sees the hang-up and drops the channel; the reader wakes too
        shutdown(mine, SHUT_RDWR)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async { readerDone.wait(); c.resume() }
        }
        close(mine)
        ch.close()
    }

    private static func tune(_ fd: Int32) {
        var one: Int32 = 1
        var buf: Int32 = 4 << 20
        let n = socklen_t(MemoryLayout<Int32>.size)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, n)
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf, n)
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf, n)
    }

    private final class SendResult: @unchecked Sendable { var ok = true }

    /// Phone to PC on its own thread: blocking reads, back pressure from the channel's send.
    private static func pumpToChannel(fd: Int32, ch: DataChannel, done: DispatchSemaphore) {
        let t = Thread {
            var buf = [UInt8](repeating: 0, count: 256 << 10)
            let sent = DispatchSemaphore(value: 0)
            let result = SendResult()
            while true {
                let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                let d = Data(buf[0..<n])
                Task {
                    do { try await ch.send(d) } catch { result.ok = false }
                    sent.signal()
                }
                sent.wait()
                if !result.ok { break }
            }
            ch.close()
            done.signal()
        }
        t.name = "com.tetherly.dev.camera.link"
        t.qualityOfService = .userInteractive
        t.start()
    }

    private static func writeAll(_ fd: Int32, _ d: Data) -> Bool {
        d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard let base = raw.baseAddress else { return true }
            var off = 0
            while off < raw.count {
                let w = Darwin.write(fd, base + off, raw.count - off)
                if w < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                off += w
            }
            return true
        }
    }
}
