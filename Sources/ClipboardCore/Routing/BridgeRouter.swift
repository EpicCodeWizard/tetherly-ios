import Foundation

/// Picks the transport: cached mode first with a short probe, then the other, then fail fast.
public actor BridgeRouter: BridgeRouting {
    public static let probeTimeout: Duration = .milliseconds(500)
    /// Total time the two probes may take before "PC not reachable".
    public static let probeBudgetMs: UInt64 = 1100
    /// Extra time a probe gets past its own timeout before the router gives up on it.
    public static let probeSlack: Duration = .milliseconds(100)

    private let wired: any BridgeLink
    private let wireless: any BridgeLink
    private let cache: any ModeCacheStore
    private let clock: any RouterClock
    private var busy = false

    public init(wired: any BridgeLink, wireless: any BridgeLink, cache: any ModeCacheStore,
                clock: any RouterClock = SystemRouterClock()) {
        self.wired = wired; self.wireless = wireless; self.cache = cache; self.clock = clock
    }

    public var preferredMode: BridgeMode { cache.load() ?? .wired }

    public func send(_ items: [ClipItem]) async throws -> SendOutcome {
        try begin()
        defer { busy = false }
        let start = clock.nowMs()
        let (mode, channel) = try await connect(intent: .send, start: start)
        do {
            let bytes = try await channel.send(items)
            await channel.close()
            return SendOutcome(mode: mode, items: items.count, bytes: bytes, ms: elapsed(since: start))
        } catch {
            await channel.close()
            throw BridgeRouter.routerError(error)
        }
    }

    public func receive(decide: @escaping @Sendable (BundleSummary) -> Bool) async throws -> ReceivedBundle {
        try begin()
        defer { busy = false }
        let start = clock.nowMs()
        let (mode, channel) = try await connect(intent: .receive, start: start)
        do {
            let (summary, items, declined) = try await channel.receive(decide: decide)
            await channel.close()
            return ReceivedBundle(mode: mode, summary: summary, items: items, declined: declined, ms: elapsed(since: start))
        } catch {
            await channel.close()
            throw BridgeRouter.routerError(error)
        }
    }

    public func status() async -> BridgeStatusResult {
        if busy { return BridgeStatusResult(reachable: false, message: RouterError.busy.message) }
        busy = true
        defer { busy = false }
        let start = clock.nowMs()
        do {
            let (mode, channel) = try await connect(intent: .status, start: start)
            var result: BridgeStatusResult
            do {
                result = try await channel.status()
                await channel.close()
            } catch {
                await channel.close()
                throw BridgeRouter.routerError(error)
            }
            result.reachable = true
            if result.mode == nil { result.mode = mode }
            return result
        } catch let e as RouterError {
            return BridgeStatusResult(reachable: false, message: e.message)
        } catch {
            return BridgeStatusResult(reachable: false, message: RouterError.failed.message)
        }
    }

    private func begin() throws {
        if busy { throw RouterError.busy }
        busy = true
    }

    private func elapsed(since start: UInt64) -> Int {
        let now = clock.nowMs()
        return now >= start ? Int(now - start) : 0
    }

    private func connect(intent: Intent, start: UInt64) async throws -> (BridgeMode, any BridgeChannel) {
        let first = preferredMode
        let order: [any BridgeLink] = first == .wired ? [wired, wireless] : [wireless, wired]
        if let channel = await order[0].ready(intent: intent) {
            if cache.load() != order[0].mode { cache.save(order[0].mode) }
            return (order[0].mode, channel)
        }
        var definite: RouterError?
        for link in order {
            let used = elapsed(since: start)
            let remaining = Int(BridgeRouter.probeBudgetMs) - used
            if remaining < 50 { break }
            let window = min(BridgeRouter.probeTimeout, .milliseconds(remaining))
            do {
                if let channel = try await BridgeRouter.probe(link, intent: intent, timeout: window) {
                    if cache.load() != link.mode { cache.save(link.mode) }
                    return (link.mode, channel)
                }
            } catch let e as RouterError {
                if definite == nil { definite = e }
            } catch is CancellationError {
                throw RouterError.timedOut
            } catch {
                // an unexpected probe error counts as "not reachable" on that transport
            }
        }
        throw definite ?? RouterError.unreachable(first)
    }

    /// Runs one probe with a backstop deadline, closing a channel that arrives too late.
    static func probe(_ link: any BridgeLink, intent: Intent, timeout: Duration) async throws -> (any BridgeChannel)? {
        try await withThrowingTaskGroup(of: ProbeResult.self) { group in
            group.addTask { .finished(try await link.probe(intent: intent, timeout: timeout)) }
            group.addTask {
                try await Task.sleep(for: timeout + probeSlack)
                return .deadline
            }
            var winner: (any BridgeChannel)?
            var decided = false
            var firstError: Error?
            while let next = await group.nextResult() {
                switch next {
                case let .success(.finished(channel)):
                    if decided { await channel?.close() } else { winner = channel; decided = true; group.cancelAll() }
                case .success(.deadline):
                    if !decided { decided = true; group.cancelAll() }
                case let .failure(error):
                    if !decided && !(error is CancellationError) { firstError = error; decided = true; group.cancelAll() }
                }
            }
            if let firstError { throw firstError }
            return winner
        }
    }

    enum ProbeResult: Sendable {
        case finished((any BridgeChannel)?)
        case deadline
    }

    public static func routerError(_ error: Error) -> RouterError {
        if let e = error as? RouterError { return e }
        if error is CancellationError { return .timedOut }
        return .failed
    }
}
