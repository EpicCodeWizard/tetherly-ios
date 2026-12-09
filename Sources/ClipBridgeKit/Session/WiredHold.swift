import Foundation

/// Read all the time so a close by the PC is seen at once; sessions read what it buffered.
final class HeldStream: ByteStream, BufferedByteStream, @unchecked Sendable {
    private let inner: any ByteStream
    private let pipe = MemoryByteStream.Pipe()
    private let lock = NSLock()
    private var pump: Task<Void, Never>?
    private var dead = false
    private var deadWaiters: [CheckedContinuation<Void, Never>] = []

    init(_ inner: any ByteStream) {
        self.inner = inner
        let pipe = self.pipe
        if let push = inner as? any PushByteStream {
            push.startPush { [weak self] d in
                if let d, !d.isEmpty {
                    do { try pipe.write(d); return } catch {}
                }
                pipe.close()
                self?.markDead()
            }
            return
        }
        pump = Task { [weak self] in
            while !Task.isCancelled {
                guard let d = try? await inner.read(max: 64 * 1024), !d.isEmpty else { break }
                do { try pipe.write(d) } catch { break }
            }
            pipe.close()
            self?.markDead()
        }
    }

    var isDead: Bool { lock.withLock { dead } }

    private func markDead() {
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            if dead { return [] }
            dead = true
            let w = deadWaiters
            deadWaiters = []
            return w
        }
        for w in waiters { w.resume() }
    }

    func waitUntilDead() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let already: Bool = lock.withLock {
                if dead { return true }
                deadWaiters.append(c)
                return false
            }
            if already { c.resume() }
        }
    }

    func read(max: Int) async throws -> Data { try await pipe.read(max: max) }

    func readAvailable(max: Int) -> Data? { pipe.readAvailable(max: max) }

    func write(_ d: Data) async throws {
        if isDead { throw BridgeError.io("link closed") }
        try await inner.write(d)
    }

    func close() async {
        pump?.cancel()
        await inner.close()
        pipe.close()
        markDead()
    }
}

/// Keeps one wired connection to the PC open while the switch is on, so a transfer skips the connect.
/// A PC without the `hold` capability is asked again after `legacyRetry` or on `kick()`.
public actor WiredHold {
    public enum Phase: String, Sendable { case off, listening, held, legacy }

    enum Lease: Sendable {
        case held(HeldStream)
        case legacy
        case none
    }

    public static let legacyRetry: Duration = .seconds(600)
    static let acceptWindow: Duration = .seconds(30)

    private let acceptor: any WiredAcceptor
    private let port: UInt16
    private let pairing: @Sendable () -> PairingRecord?
    private let timeouts: Timeouts
    private let clock = ContinuousClock()
    public private(set) var phase: Phase = .off {
        didSet { if phase != oldValue { wakeLeases() } }
    }
    public private(set) var linksHeld = 0
    private var link: HeldStream? {
        didSet { if link !== oldValue { wakeLeases() } }
    }
    private var loop: Task<Void, Never>?
    private var legacyUntil: ContinuousClock.Instant?
    /// A transfer that got `.legacy` listens on the same port itself; do not listen next to it.
    private var legacyLeaseAt: ContinuousClock.Instant?
    static let legacyTransferWindow: Duration = .seconds(15)

    /// Transfers waiting for the link, resumed on every phase or link change (was a 2 ms poll).
    private var leaseWaiters: [UInt64: CheckedContinuation<Void, Never>] = [:]
    private var nextWaiter: UInt64 = 0
    /// The listen loop's back-off; `poke()` ends it early.
    private var nap: (id: UInt64, cont: CheckedContinuation<Void, Never>)?
    private var nextNap: UInt64 = 0

    public init(acceptor: any WiredAcceptor, port: UInt16 = ClipBridgeProtocol.wiredPort,
                pairing: @escaping @Sendable () -> PairingRecord?, timeouts: Timeouts = Timeouts()) {
        self.acceptor = acceptor; self.port = port; self.pairing = pairing; self.timeouts = timeouts
    }

    public func start() {
        guard loop == nil else { return }
        phase = .listening
        loop = Task { await self.run() }
    }

    /// Asks again now even if the PC said no, starts if stopped, and ends a back-off wait.
    public func kick() {
        legacyUntil = nil
        start()
        poke()
    }

    public func stop() async {
        let l = loop
        loop = nil
        l?.cancel()
        poke()
        if let held = link {
            link = nil
            await held.close()
        }
        await l?.value
        phase = .off
    }

    /// For a transfer right after a cold start, whose 500 ms probe window may end before the PC finds the listener.
    public func waitForLink(timeout: Duration) async {
        let deadline = clock.now + timeout
        var poked = false
        while phase == .listening || (phase == .held && (link?.isDead ?? true)) {
            if clock.now >= deadline || Task.isCancelled { return }
            if !poked { poked = true; poke() }
            await waitForChange(until: deadline)
        }
    }

    func leaseNow() -> HeldStream? {
        if phase == .held, let l = link, !l.isDead { return l }
        return nil
    }

    func lease(timeout: Duration) async -> Lease {
        let deadline = clock.now + timeout
        var poked = false
        while true {
            switch phase {
            case .off, .legacy:
                legacyLeaseAt = clock.now
                return .legacy
            case .held:
                if let l = link, !l.isDead { return .held(l) }
            case .listening:
                // a listen loop in back-off (listener failed while suspended, failed handshake) listens now
                if !poked { poked = true; poke() }
            }
            if clock.now >= deadline || Task.isCancelled { return .none }
            await waitForChange(until: deadline)
        }
    }

    func drop(_ s: HeldStream) async {
        guard let l = link, l === s else { return }
        link = nil
        if phase == .held { phase = .listening }
        await l.close()
    }

    // MARK: waiting without polling

    private func waitForChange(until deadline: ContinuousClock.Instant) async {
        nextWaiter &+= 1
        let id = nextWaiter
        let timer = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            await self?.wakeLease(id)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                leaseWaiters[id] = c
            }
        } onCancel: {
            Task { await self.wakeLease(id) }
        }
        timer.cancel()
    }

    private func wakeLease(_ id: UInt64) {
        leaseWaiters.removeValue(forKey: id)?.resume()
    }

    private func wakeLeases() {
        guard !leaseWaiters.isEmpty else { return }
        let all = leaseWaiters
        leaseWaiters = [:]
        for c in all.values { c.resume() }
    }

    private func backOff(_ d: Duration) async {
        nextNap &+= 1
        let id = nextNap
        let timer = Task { [weak self] in
            try? await Task.sleep(for: d)
            await self?.endNap(id)
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            if Task.isCancelled { c.resume() } else { nap = (id, c) }
        }
        timer.cancel()
    }

    private func endNap(_ id: UInt64) {
        guard let n = nap, n.id == id else { return }
        nap = nil
        n.cont.resume()
    }

    private func poke() {
        guard let n = nap else { return }
        nap = nil
        n.cont.resume()
    }

    private func run() async {
        while !Task.isCancelled {
            let legacyBusy = legacyLeaseAt.map { clock.now - $0 < Self.legacyTransferWindow } ?? false
            if legacyUntil != nil || (phase == .legacy && legacyBusy) {
                phase = .legacy
                if clock.now < (legacyUntil ?? clock.now) || legacyBusy {
                    await backOff(.seconds(1))
                    continue
                }
                legacyUntil = nil
            }
            phase = .listening
            let began = clock.now
            let stream: any ByteStream
            do {
                stream = try await acceptor.acceptOne(port: port, timeout: Self.acceptWindow)
            } catch {
                if Task.isCancelled { break }
                // a listener that fails at once (app in the background, port busy) must not spin
                if clock.now - began < .seconds(1) { await backOff(.seconds(1)) }
                continue
            }
            if Task.isCancelled {
                await stream.close()
                break
            }
            let granted: Bool
            do {
                granted = try await WiredSession.requestHold(over: stream, tokenHash: Hello.hash(token: pairing()?.token),
                                                             timeouts: timeouts).granted
            } catch {
                if Task.isCancelled { break }
                await backOff(.milliseconds(200))
                continue
            }
            guard granted else {
                legacyUntil = clock.now + Self.legacyRetry
                continue
            }
            let held = HeldStream(stream)
            link = held
            linksHeld += 1
            phase = .held
            await held.waitUntilDead()
            if link === held { link = nil }
        }
        if let held = link {
            link = nil
            await held.close()
        }
    }
}
