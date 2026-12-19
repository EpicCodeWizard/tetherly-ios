// The link probe's coordination on the data link: service `_probe`. The PC opens it when it
// probes the Wi-Fi methods and neither the cable nor Bluetooth is up; each channel is one PC
// coordination session on the probe host, the same newline JSON as on 127.0.0.1:47130 (which only
// the cable reaches) and on the Bluetooth LE service.

import Foundation
import LinkProbe
import DataLinkCore

final class ProbeChannel: CoordConnection, @unchecked Sendable {
    static let service = "_probe"

    var onLine: ((String) -> Void)?
    var onClose: (() -> Void)?

    private let ch: DataLinkCore.DataChannel
    private let out: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var closed = false

    private init(_ ch: DataLinkCore.DataChannel) {
        self.ch = ch
        let (stream, cont) = AsyncStream<Data>.makeStream()
        out = cont
        // one sender, so lines go out in order
        Task {
            for await d in stream {
                do { try await ch.send(d) } catch { break }
            }
        }
    }

    /// The handler of `_probe`: the channel goes to the probe host and is read until it ends.
    static func serve(_ ch: DataLinkCore.DataChannel) async {
        let c = ProbeChannel(ch)
        let attached = await MainActor.run { LinkProbe.shared.attachDataLink(c) }
        guard attached else { ch.close(); return }
        await c.run()
    }

    /// Lines are delivered by `run`, which starts right after the host attached the connection.
    func startReading() {}

    func send(_ s: String) { out.yield(Data(s.utf8)) }

    func close() {
        guard markClosed() else { return }
        out.finish()
        ch.close()
    }

    /// True the first time only.
    private func markClosed() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let first = !closed
        closed = true
        return first
    }

    private func run() async {
        var lines = LineBuffer()
        while let d = try? await ch.receive() {
            for line in lines.push([UInt8](d)) where !line.isEmpty { onLine?(line) }
        }
        if markClosed() { out.finish() }
        onClose?()
    }
}
