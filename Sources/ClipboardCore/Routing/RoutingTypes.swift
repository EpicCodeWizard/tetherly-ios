import Foundation

public enum BridgeErrorCode: String, Sendable, Equatable, Codable {
    case noPC = "no_pc"
    case timeout
    case pcError = "pc_error"
    case notPaired = "not_paired"
    case busy
    case tooLarge = "too_large"
    case badRequest = "bad_request"
}

public struct RouterError: Error, Sendable, Equatable {
    public var code: BridgeErrorCode
    public var message: String
    public init(_ code: BridgeErrorCode, _ message: String) { self.code = code; self.message = message }

    public static func unreachable(_ mode: BridgeMode) -> RouterError {
        RouterError(.noPC, "PC not reachable (\(mode.rawValue))")
    }
    public static let busy = RouterError(.busy, "Another transfer is running")
    public static let notPaired = RouterError(.notPaired, "Not paired with a PC")
    public static let timedOut = RouterError(.timeout, "PC took too long to answer")
    public static let tooLarge = RouterError(.tooLarge, "Clipboard is too large")
    public static let failed = RouterError(.pcError, "Transfer failed")
}

public struct BundleSummary: Sendable, Equatable {
    public var itemCount: Int
    public var repCount: Int
    public var totalBytes: UInt64
    public var needsForeground: Bool
    public var hasWindowsEntries: Bool

    public init(itemCount: Int, repCount: Int, totalBytes: UInt64, needsForeground: Bool, hasWindowsEntries: Bool) {
        self.itemCount = itemCount; self.repCount = repCount; self.totalBytes = totalBytes
        self.needsForeground = needsForeground; self.hasWindowsEntries = hasWindowsEntries
    }

    /// Computes the manifest flags from items, by the same rules as `BundleManifest`.
    public init(items: [ClipItem]) {
        itemCount = items.count
        repCount = items.reduce(0) { $0 + $1.representations.count }
        totalBytes = items.reduce(0) { acc, item in acc + item.representations.reduce(0) { $0 + UInt64($1.data.count) } }
        needsForeground = items.contains { $0.representations.filter { !$0.isWindowsEntry }.count >= 2 }
        hasWindowsEntries = items.contains { $0.representations.contains { !$0.desc.isEmpty } }
    }
}

public struct SendOutcome: Sendable, Equatable {
    public var mode: BridgeMode
    public var items: Int
    public var bytes: UInt64
    public var ms: Int
    public init(mode: BridgeMode, items: Int, bytes: UInt64, ms: Int) {
        self.mode = mode; self.items = items; self.bytes = bytes; self.ms = ms
    }
}

/// A downloaded bundle. `items` is empty when the PC clipboard was empty or `decide` declined it.
public struct ReceivedBundle: Sendable, Equatable {
    public var mode: BridgeMode
    public var summary: BundleSummary
    public var items: [ClipItem]
    public var declined: Bool
    public var ms: Int
    public init(mode: BridgeMode, summary: BundleSummary, items: [ClipItem], declined: Bool = false, ms: Int = 0) {
        self.mode = mode; self.summary = summary; self.items = items; self.declined = declined; self.ms = ms
    }
}

public protocol BridgeRouting: Sendable {
    func send(_ items: [ClipItem]) async throws -> SendOutcome
    func receive(decide: @escaping @Sendable (BundleSummary) -> Bool) async throws -> ReceivedBundle
    func status() async -> BridgeStatusResult
}

/// A connection that a successful probe opened; it carries exactly one session.
public protocol BridgeChannel: Sendable {
    /// Sends items; returns payload bytes sent.
    func send(_ items: [ClipItem]) async throws -> UInt64
    /// Receives a bundle; `decide` sees the manifest before any payload.
    func receive(decide: @escaping @Sendable (BundleSummary) -> Bool) async throws -> (BundleSummary, [ClipItem], declined: Bool)
    func status() async throws -> BridgeStatusResult
    /// Releases the channel. Idempotent.
    func close() async
}

/// One transport. `probe` returns nil when the PC did not answer within `timeout`; it throws `RouterError` for definite failures.
public protocol BridgeLink: Sendable {
    var mode: BridgeMode { get }
    func probe(intent: Intent, timeout: Duration) async throws -> (any BridgeChannel)?
    /// A channel that is ready now (a held link), or nil; lets the router skip the probe on the common path.
    func ready(intent: Intent) async -> (any BridgeChannel)?
}

extension BridgeLink {
    public func ready(intent: Intent) async -> (any BridgeChannel)? { nil }
}

public protocol ModeCacheStore: Sendable {
    func load() -> BridgeMode?
    func save(_ mode: BridgeMode)
}

/// Monotonic milliseconds, injectable for tests.
public protocol RouterClock: Sendable {
    func nowMs() -> UInt64
}

public struct SystemRouterClock: RouterClock {
    private let origin = ContinuousClock.now
    public init() {}
    public func nowMs() -> UInt64 {
        let d = ContinuousClock.now - origin
        return UInt64(max(0, d.components.seconds)) * 1000 + UInt64(max(0, d.components.attoseconds) / 1_000_000_000_000_000)
    }
}

public final class MemoryModeCache: ModeCacheStore, @unchecked Sendable {
    private let lock = NSLock()
    private var mode: BridgeMode?
    public init(_ mode: BridgeMode? = nil) { self.mode = mode }
    public func load() -> BridgeMode? { lock.lock(); defer { lock.unlock() }; return mode }
    public func save(_ mode: BridgeMode) { lock.lock(); self.mode = mode; lock.unlock() }
}
