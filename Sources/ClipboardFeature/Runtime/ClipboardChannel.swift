import ClipBridgeKit
import DataLink
import Foundation

/// The clipboard's "clipboard" service on the data link. The PC opens one channel and keeps it;
/// it takes the place of the old 47431 listener: `WiredHold` and the per-transfer path take the
/// channel through `acceptOne`, and the ClipBridge frames on it are unchanged.
enum ClipboardChannel {
    static let service = "clipboard"
    static let inbox = ChannelInbox()

    /// Once, at launch, even while the feature is off: the channel then waits in the inbox.
    static func register() {
        DataLink.shared.register(service, highBandwidth: false) { ch in inbox.deliver(ch) }
    }
}

/// Holds the newest channel from the PC until the clipboard takes it. The PC keeps one channel
/// open, so a newer one means the older one is dead.
final class ChannelInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var parked: DataChannel?
    private var waiters: [UInt64: CheckedContinuation<DataChannel?, Never>] = [:]
    /// timed out or cancelled before the waiter was stored
    private var gone: Set<UInt64> = []
    /// allocated, waiter not stored yet
    private var pending: Set<UInt64> = []
    private var nextID: UInt64 = 0

    func deliver(_ ch: DataChannel) {
        lock.lock()
        if let w = waiters.first {
            waiters[w.key] = nil
            lock.unlock()
            w.value.resume(returning: ch)
            return
        }
        let old = parked
        parked = ch
        lock.unlock()
        old?.close()
    }

    /// The parked channel, or the next one within `timeout`; nil when none came.
    func take(timeout: Duration) async -> DataChannel? {
        lock.lock()
        if let ch = parked {
            parked = nil
            lock.unlock()
            return ch
        }
        nextID &+= 1
        let id = nextID
        pending.insert(id)
        lock.unlock()
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.cancel(id)
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<DataChannel?, Never>) in
                lock.lock()
                if let ch = parked {
                    parked = nil
                    pending.remove(id)
                    gone.remove(id)
                    lock.unlock()
                    c.resume(returning: ch)
                    return
                }
                pending.remove(id)
                if gone.remove(id) != nil {
                    lock.unlock()
                    c.resume(returning: nil)
                    return
                }
                waiters[id] = c
                lock.unlock()
            }
        } onCancel: {
            self.cancel(id)
        }
    }

    private func cancel(_ id: UInt64) {
        lock.lock()
        let w = waiters.removeValue(forKey: id)
        if w == nil && pending.contains(id) { gone.insert(id) }
        lock.unlock()
        w?.resume(returning: nil)
    }
}

/// `WiredAcceptor` over the inbox: "accepting" is taking the PC's channel. `port` is unused.
struct DataLinkAcceptor: WiredAcceptor {
    func acceptOne(port: UInt16, timeout: Duration) async throws -> any ByteStream {
        guard let ch = await ClipboardChannel.inbox.take(timeout: timeout) else {
            try Task.checkCancellation()
            throw BridgeError.noPC
        }
        return ChannelByteStream(ch)
    }
}

/// A `DataChannel` as the byte stream the ClipBridge sessions expect. Cancelling a read or write
/// closes the channel, as cancelling the socket did.
final class ChannelByteStream: ByteStream, PushByteStream, RatedByteStream, @unchecked Sendable {
    private let ch: DataChannel
    private let lock = NSLock()
    /// what a read got beyond `max`
    private var leftover = Data()
    private var closed = false

    init(_ ch: DataChannel) { self.ch = ch }

    /// The session budget scales with the channel's link speed (the link measures it).
    var linkBytesPerSecond: Double? { ch.linkBytesPerSecond }

    func read(max: Int) async throws -> Data {
        let n = Swift.max(1, max)
        if let d = takeLeftover(n) { return d }
        if isClosed { return Data() }
        let ch = self.ch
        let got: Data? = await withTaskCancellationHandler {
            // a moved or closed channel is the end of the stream
            try? await ch.receive()
        } onCancel: {
            ch.close()
        }
        guard let got, !got.isEmpty else { return Data() }
        if got.count <= n { return got }
        lock.withLock { leftover.append(got.dropFirst(n)) }
        return Data(got.prefix(n))
    }

    func write(_ d: Data) async throws {
        if isClosed { throw BridgeError.io("link closed") }
        let ch = self.ch
        do {
            try await withTaskCancellationHandler {
                try await ch.send(d)
            } onCancel: {
                ch.close()
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw BridgeError.io("link closed")
        }
    }

    func close() async {
        let was = lock.withLock { () -> Bool in
            let w = closed
            closed = true
            return w
        }
        if !was { ch.close() }
    }

    /// The held link reads all the time so a close by the PC is seen at once.
    func startPush(_ sink: @escaping @Sendable (Data?) -> Void) {
        let first = lock.withLock { () -> Data in
            let d = leftover
            leftover = Data()
            return d
        }
        let ch = self.ch
        Task {
            if !first.isEmpty { sink(first) }
            while let d = try? await ch.receive() {
                if !d.isEmpty { sink(d) }
            }
            sink(nil)
        }
    }

    private var isClosed: Bool { lock.withLock { closed } }

    private func takeLeftover(_ n: Int) -> Data? {
        lock.withLock { () -> Data? in
            guard !leftover.isEmpty else { return nil }
            let d = Data(leftover.prefix(n))
            leftover = Data(leftover.dropFirst(n))
            return d
        }
    }
}
