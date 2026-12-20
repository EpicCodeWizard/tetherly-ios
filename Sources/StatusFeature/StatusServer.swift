import DataLink
import Foundation

/// Serves the "status" service on the data link: one JSON line per update; the PC sends nothing.
/// The service is registered at launch so the PC's channel is accepted even while the feature is
/// off; such channels wait (parked) until `start()` and are closed again by `stop()`.
final class StatusServer: @unchecked Sendable {
    static let shared = StatusServer()
    static let service = "status"

    /// Called on `queue` (and from stop()) with the client count.
    var onClientsChanged: ((Int) -> Void)?
    /// Called on `queue` when a PC connects; returns a fresh line for it. `last` is sent when nil.
    var freshLine: (() -> Data?)?

    /// Sampling and sending share this serial queue. Utility QoS: must not compete with camera or audio.
    let queue = DispatchQueue(label: "com.tetherly.dev.status.send", qos: .utility)

    private let lock = NSLock()
    private var clients: [ObjectIdentifier: Client] = [:]
    private var parked: [ObjectIdentifier: DataChannel] = [:]
    private var last = Data()
    private var started = false

    var clientCount: Int {
        lock.lock(); defer { lock.unlock() }
        return clients.count
    }

    /// Once, at launch: the PC learns the phone's services when its session comes up.
    func register() {
        DataLink.shared.register(Self.service, highBandwidth: false) { [weak self] ch in
            await self?.serve(ch)
        }
    }

    func start() {
        lock.lock()
        guard !started else { lock.unlock(); return }
        started = true
        let waiting = Array(parked.values)
        parked.removeAll()
        lock.unlock()
        for ch in waiting { queue.async { self.attach(ch) } }
    }

    /// Closes every PC channel; the PC opens a new one, which waits for the next start().
    func stop() {
        lock.lock()
        guard started else { lock.unlock(); return }
        started = false
        let all = Array(clients.values)
        clients.removeAll()
        lock.unlock()
        all.forEach { $0.finish() }
        onClientsChanged?(0)
    }

    func broadcast(_ line: Data) {
        queue.async { self.broadcastOnQueue(line) }
    }

    /// Only call on `queue`.
    func broadcastOnQueue(_ line: Data) {
        lock.lock()
        last = line
        let all = Array(clients.values)
        lock.unlock()
        all.forEach { $0.push(line) }
    }

    /// Runs for the channel's whole life: the PC never sends, so receive returns only at its end.
    private func serve(_ ch: DataChannel) async {
        let id = ObjectIdentifier(ch)
        lock.lock()
        let on = started
        if !on { parked[id] = ch }
        lock.unlock()
        if on { queue.async { self.attach(ch) } }
        while (try? await ch.receive()) != nil {}
        lock.lock()
        parked[id] = nil
        let gone = clients.removeValue(forKey: id)
        let n = clients.count
        lock.unlock()
        if let gone {
            gone.finish()
            queue.async { self.onClientsChanged?(n) }
        }
    }

    /// On `queue`.
    private func attach(_ ch: DataChannel) {
        lock.lock()
        guard started else { parked[ObjectIdentifier(ch)] = ch; lock.unlock(); return }
        let c = Client(ch) { [weak self] in self?.drop(ch) }
        clients[ObjectIdentifier(ch)] = c
        let n = clients.count
        lock.unlock()
        onClientsChanged?(n)
        // fresh, not `last`: with no PC nothing is sampled, so `last` can be old
        let fresh = freshLine?()
        lock.lock()
        let snap = fresh ?? last
        if let fresh { last = fresh }
        lock.unlock()
        if !snap.isEmpty { c.push(snap) }
    }

    /// A send failed: the channel is gone.
    private func drop(_ ch: DataChannel) {
        lock.lock()
        let gone = clients.removeValue(forKey: ObjectIdentifier(ch))
        let n = clients.count
        lock.unlock()
        guard let gone else { return }
        gone.finish()
        queue.async { self.onClientsChanged?(n) }
    }
}

/// One PC channel; lines go out in order through one sending task.
private final class Client: @unchecked Sendable {
    private let ch: DataChannel
    private let lines: AsyncStream<Data>.Continuation
    private let task: Task<Void, Never>

    init(_ ch: DataChannel, onFail: @escaping @Sendable () -> Void) {
        self.ch = ch
        let (stream, cont) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(8))
        lines = cont
        task = Task {
            for await line in stream {
                do { try await ch.send(line) } catch { onFail(); return }
            }
        }
    }

    func push(_ line: Data) { lines.yield(line) }

    func finish() {
        lines.finish()
        task.cancel()
        ch.close()
    }
}
