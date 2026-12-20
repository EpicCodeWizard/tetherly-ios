import MicrophoneRuntime
import DataLink
import Foundation

/// Serves the data link's "microphone" service. Each channel the PC opens becomes one end of a
/// local socketpair handed to the C transport, so it keeps its non-blocking send path and its
/// protocol bytes, as on a TCP socket. Realtime channels carry audio, interactive
/// ones the sideband.
enum LinkService {
    static let name = "microphone"

    static func register(_ rt: OpaquePointer) {
        let box = RT(rt)
        DataLink.shared.register(name, highBandwidth: false) { ch in
            await serve(ch, box)
        }
    }

    static func unregister() { DataLink.shared.unregister(name) }

    private final class RT: @unchecked Sendable {
        let rt: OpaquePointer
        init(_ rt: OpaquePointer) { self.rt = rt }
    }

    /// set before the semaphore is signalled, read after the wait
    private final class Flag: @unchecked Sendable { var ok = true }

    private static func serve(_ ch: DataChannel, _ box: RT) async {
        let audio: Bool
        switch ch.priority {
        case .realtime: audio = true
        case .interactive: audio = false
        default: ch.close(); return
        }
        // the PC opening the microphone is what starts capture; the last channel ending stops it
        await MainActor.run { MicrophoneModule.shared.pcChannel(opened: true) }
        defer { Task { @MainActor in MicrophoneModule.shared.pcChannel(opened: false) } }
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { ch.close(); return }
        let mine = fds[0]
        var one: Int32 = 1
        setsockopt(mine, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        // the layer says which class carries the channel; the C side picks the codec from it
        cm_transport_set_link_class(box.rt, ch.transport.bandwidthClass == .low)
        if audio { cm_transport_adopt_audio(box.rt, fds[1]) } else { cm_transport_adopt_sideband(box.rt, fds[1]) }

        // C to PC on a plain thread: a blocking read, then the channel's send. While the channel
        // pushes back the socketpair fills and the C side drops whole packets, as it did on a
        // backed-up socket, so late audio never queues up here.
        async let outbound: Void = withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let t = Thread {
                pumpOut(mine, ch)
                c.resume()
            }
            t.name = audio ? "microphone.link.audio" : "microphone.link.sideband"
            t.qualityOfService = .userInteractive
            t.start()
        }
        // PC to C: clock pings on the sideband; the PC never sends on the audio channel
        do {
            while let d = try await ch.receive() {
                if !writeAll(mine, d) { break }
            }
        } catch {}
        // ends the C side of this connection and wakes the read
        shutdown(mine, SHUT_RDWR)
        await outbound
        close(mine)
        ch.close()
    }

    private static func pumpOut(_ fd: Int32, _ ch: DataChannel) {
        var buf = [UInt8](repeating: 0, count: 64 << 10)
        let sent = DispatchSemaphore(value: 0)
        let flag = Flag()
        while true {
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            let d = Data(buf[0..<n])
            Task {
                do { try await ch.send(d) } catch { flag.ok = false }
                sent.signal()
            }
            sent.wait()
            if !flag.ok { break }
        }
        // the C side closed it (a newer channel replaced it) or the channel failed
        ch.close()
    }

    private static func writeAll(_ fd: Int32, _ d: Data) -> Bool {
        d.withUnsafeBytes { raw -> Bool in
            guard var p = raw.baseAddress else { return true }
            var left = raw.count
            while left > 0 {
                let w = write(fd, p, left)
                if w < 0 && errno == EINTR { continue }
                if w <= 0 { return false }
                p += w
                left -= w
            }
            return true
        }
    }
}
