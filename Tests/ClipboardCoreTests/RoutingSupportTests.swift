import Foundation
@testable import ClipboardCore

// Shared fakes for Routing*Tests and LocalHTTP*Tests.

/// Virtual time advanced by fake probes.
final class FakeClock: RouterClock, @unchecked Sendable {
    private let lock = NSLock()
    private var ms: UInt64 = 1_000
    func nowMs() -> UInt64 { lock.lock(); defer { lock.unlock() }; return ms }
    func advance(_ d: UInt64) { lock.lock(); ms += d; lock.unlock() }
}

final class FakeChannel: BridgeChannel, @unchecked Sendable {
    enum Behavior: Sendable {
        case ok
        case fail(RouterError)
        case otherError
        case hang
    }
    let behavior: Behavior
    let bundle: [ClipItem]
    let statusReply: BridgeStatusResult
    private let lock = NSLock()
    private var _closed = 0
    private var _sent: [ClipItem] = []
    var closed: Int { lock.lock(); defer { lock.unlock() }; return _closed }
    var sent: [ClipItem] { lock.lock(); defer { lock.unlock() }; return _sent }

    init(_ behavior: Behavior = .ok, bundle: [ClipItem] = [], status: BridgeStatusResult = BridgeStatusResult(reachable: true)) {
        self.behavior = behavior; self.bundle = bundle; self.statusReply = status
    }

    private func act() async throws {
        switch behavior {
        case .ok: return
        case let .fail(e): throw e
        case .otherError: throw URLError(.badServerResponse)
        case .hang: try await Task.sleep(for: .seconds(30))
        }
    }

    func send(_ items: [ClipItem]) async throws -> UInt64 {
        try await act()
        lock.withLock { _sent = items }
        return BundleSummary(items: items).totalBytes
    }

    func receive(decide: @escaping @Sendable (BundleSummary) -> Bool) async throws -> (BundleSummary, [ClipItem], declined: Bool) {
        try await act()
        let s = BundleSummary(items: bundle)
        return decide(s) ? (s, bundle, false) : (s, [], true)
    }

    func status() async throws -> BridgeStatusResult {
        try await act()
        return statusReply
    }

    func close() async { lock.withLock { _closed += 1 } }
}

final class FakeLink: BridgeLink, @unchecked Sendable {
    enum Probe: Sendable {
        case connect(FakeChannel, afterMs: UInt64)
        case unreachable
        case fail(RouterError)
        case hang
    }
    let mode: BridgeMode
    let clock: FakeClock
    private let lock = NSLock()
    private var probeBehavior: Probe
    private var _timeouts: [Duration] = []
    private var _intents: [Intent] = []
    var timeouts: [Duration] { lock.lock(); defer { lock.unlock() }; return _timeouts }
    var intents: [Intent] { lock.lock(); defer { lock.unlock() }; return _intents }

    init(_ mode: BridgeMode, clock: FakeClock, _ probe: Probe) {
        self.mode = mode; self.clock = clock; self.probeBehavior = probe
    }

    func set(_ probe: Probe) { lock.lock(); probeBehavior = probe; lock.unlock() }

    func probe(intent: Intent, timeout: Duration) async throws -> (any BridgeChannel)? {
        let behavior = lock.withLock {
            _timeouts.append(timeout); _intents.append(intent)
            return probeBehavior
        }
        let windowMs = UInt64(timeout.components.seconds * 1000 + timeout.components.attoseconds / 1_000_000_000_000_000)
        switch behavior {
        case let .connect(channel, after):
            clock.advance(after)
            return channel
        case .unreachable:
            clock.advance(windowMs)
            return nil
        case let .fail(e):
            clock.advance(5)
            throw e
        case .hang:
            try await Task.sleep(for: .seconds(30))
            return nil
        }
    }
}

/// Router fake for ControlAPI tests.
final class FakeRouting: BridgeRouting, @unchecked Sendable {
    private let lock = NSLock()
    var sendResult: Result<SendOutcome, RouterError> = .success(SendOutcome(mode: .wired, items: 1, bytes: 1, ms: 7))
    var receiveResult: Result<ReceivedBundle, RouterError> = .failure(RouterError.unreachable(.wired))
    var statusResult = BridgeStatusResult(reachable: false, message: "PC not reachable (wired)")
    private var _sent: [[ClipItem]] = []
    var sent: [[ClipItem]] { lock.lock(); defer { lock.unlock() }; return _sent }

    func send(_ items: [ClipItem]) async throws -> SendOutcome {
        let r = lock.withLock { _sent.append(items); return sendResult }
        var outcome = try r.get()
        outcome.items = items.count
        return outcome
    }
    func receive(decide: @escaping @Sendable (BundleSummary) -> Bool) async throws -> ReceivedBundle {
        let r = lock.withLock { receiveResult }
        return try r.get()
    }
    func status() async -> BridgeStatusResult { statusResult }
}

/// Settable date for expiry tests.
final class FakeNow: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_800_000_000)
    func get() -> Date { lock.lock(); defer { lock.unlock() }; return date }
    func advance(_ s: TimeInterval) { lock.lock(); date += s; lock.unlock() }
}

final class SettingsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = AppSettings()
    func get() -> AppSettings { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ s: AppSettings) { lock.lock(); value = s; lock.unlock() }
}

func text(_ s: String) -> ClipItem { ClipItem([ClipRepresentation(uti: UTI.plainText, data: Data(s.utf8))]) }
