import Foundation

/// Takes the held link when there is one; otherwise the probe's accepted connection carries the session.
public struct WiredLink: BridgeLink {
    public let mode = BridgeMode.wired
    let acceptor: any WiredAcceptor
    let port: UInt16
    let pairing: @Sendable () -> PairingRecord?
    let timeouts: Timeouts
    let hold: WiredHold?

    /// `pairing` supplies the token hash for HELLO (all zero when unpaired).
    public init(acceptor: any WiredAcceptor, port: UInt16 = ClipBridgeProtocol.wiredPort,
                pairing: @escaping @Sendable () -> PairingRecord?, timeouts: Timeouts = Timeouts(),
                hold: WiredHold? = nil) {
        self.acceptor = acceptor; self.port = port; self.pairing = pairing; self.timeouts = timeouts; self.hold = hold
    }

    public func ready(intent: Intent) async -> (any BridgeChannel)? {
        guard let hold, let s = await hold.leaseNow() else { return nil }
        return HeldWiredChannel(hold: hold, stream: s, tokenHash: Hello.hash(token: pairing()?.token), timeouts: timeouts)
    }

    public func probe(intent: Intent, timeout: Duration) async throws -> (any BridgeChannel)? {
        let hash = Hello.hash(token: pairing()?.token)
        var window = timeout
        if let hold {
            let start = ContinuousClock.now
            switch await hold.lease(timeout: timeout) {
            case .held(let s):
                return HeldWiredChannel(hold: hold, stream: s, tokenHash: hash, timeouts: timeouts)
            case .none:
                try Task.checkCancellation()
                return nil
            case .legacy:
                window = timeout - (ContinuousClock.now - start)
                if window <= .zero { return nil }
            }
        }
        do {
            let stream = try await acceptor.acceptOne(port: port, timeout: window)
            return WiredChannel(stream: stream, tokenHash: hash, timeouts: timeouts)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }
}

/// A session on the held link. The link stays open after it; a failure closes it and the phone listens again.
struct HeldWiredChannel: BridgeChannel {
    let hold: WiredHold
    let stream: HeldStream
    let tokenHash: Data
    let timeouts: Timeouts
    /// How long a transfer waits for the PC to reconnect after finding the link dead.
    static let relink: Duration = .milliseconds(1500)

    func send(_ items: [ClipItem]) async throws -> UInt64 {
        let (hash, t) = (tokenHash, timeouts)
        return try await retrying { s in
            try await WiredSession.send(items, over: s, tokenHash: hash, timeouts: t, keepOpen: true).bytes
        }
    }

    func receive(decide: @escaping @Sendable (BundleSummary) -> Bool) async throws -> (BundleSummary, [ClipItem], declined: Bool) {
        let (hash, t) = (tokenHash, timeouts)
        return try await retrying { s in
            let seen = KitErrors.Box<(BundleSummary, Bool)?>(nil)
            let items = try await WiredSession.receive(over: s, tokenHash: hash, timeouts: t, keepOpen: true) { manifest in
                let summary = KitErrors.summary(manifest)
                seen.set((summary, decide(summary)))
            }
            guard let (summary, accepted) = seen.get() else { return (BundleSummary(items: []), [], false) }
            // the bundle is read to its end either way, so the link stays in step
            return accepted ? (summary, items, false) : (summary, [], true)
        }
    }

    func status() async throws -> BridgeStatusResult {
        let (hash, t) = (tokenHash, timeouts)
        return try await retrying { s in
            KitErrors.result(try await WiredSession.status(over: s, tokenHash: hash, timeouts: t, keepOpen: true), fallback: .wired)
        }
    }

    /// The link stays open for the next transfer.
    func close() async {}

    /// A link that died while idle fails on first use; the PC opens a new channel at once, so wait for
    /// the new link once and run again. Repeating a failed SEND is harmless.
    private func retrying<T: Sendable>(_ op: @Sendable (any ByteStream) async throws -> T) async throws -> T {
        do {
            return try await op(stream)
        } catch {
            if error is CancellationError { throw error }
            await hold.drop(stream)
            guard HeldWiredChannel.isLinkLoss(error), case .held(let fresh) = await hold.lease(timeout: HeldWiredChannel.relink) else {
                throw KitErrors.map(error, mode: .wired)
            }
            do {
                return try await op(fresh)
            } catch {
                if !(error is CancellationError) { await hold.drop(fresh) }
                throw KitErrors.map(error, mode: .wired)
            }
        }
    }

    static func isLinkLoss(_ error: Error) -> Bool {
        switch error {
        case BridgeError.io(_): return true
        case BridgeError.protocolError(let p): return p.isTruncated
        default: return false
        }
    }
}

struct WiredChannel: BridgeChannel {
    let stream: any ByteStream
    let tokenHash: Data
    let timeouts: Timeouts

    func send(_ items: [ClipItem]) async throws -> UInt64 {
        do {
            return try await WiredSession.send(items, over: stream, tokenHash: tokenHash, timeouts: timeouts).bytes
        } catch {
            throw KitErrors.map(error, mode: .wired)
        }
    }

    func receive(decide: @escaping @Sendable (BundleSummary) -> Bool) async throws -> (BundleSummary, [ClipItem], declined: Bool) {
        let seen = KitErrors.Box<(BundleSummary, Bool)?>(nil)
        let items: [ClipItem]
        do {
            items = try await WiredSession.receive(over: stream, tokenHash: tokenHash, timeouts: timeouts) { manifest in
                let s = KitErrors.summary(manifest)
                seen.set((s, decide(s)))
            }
        } catch {
            throw KitErrors.map(error, mode: .wired)
        }
        guard let (summary, accepted) = seen.get() else { return (BundleSummary(items: []), [], false) }
        // the wired session cannot stop the PC mid-bundle; a declined bundle is read and dropped
        return accepted ? (summary, items, false) : (summary, [], true)
    }

    func status() async throws -> BridgeStatusResult {
        do {
            let r = try await WiredSession.status(over: stream, tokenHash: tokenHash, timeouts: timeouts)
            return KitErrors.result(r, fallback: .wired)
        } catch {
            throw KitErrors.map(error, mode: .wired)
        }
    }

    func close() async { await stream.close() }
}

/// The probe is `GET /status`, which must say `mode: wireless`.
public struct WirelessLink: BridgeLink {
    public let mode = BridgeMode.wireless
    let http: any HTTPTransport
    let pairing: @Sendable () -> PairingRecord?
    let timeouts: Timeouts

    public init(http: any HTTPTransport, pairing: @escaping @Sendable () -> PairingRecord?, timeouts: Timeouts = Timeouts()) {
        self.http = http; self.pairing = pairing; self.timeouts = timeouts
    }

    public func probe(intent: Intent, timeout: Duration) async throws -> (any BridgeChannel)? {
        // unpaired counts as unreachable so the reply stays "PC not reachable (<mode>)"
        guard let p = pairing() else { return nil }
        let client = WirelessClient(pairing: p, http: http, timeouts: timeouts)
        do {
            let reply = try await client.status(timeout: timeout)
            guard reply.mode == .wireless else { return nil }
            return WirelessChannel(client: client, reply: reply)
        } catch is CancellationError {
            throw CancellationError()
        } catch BridgeError.auth {
            throw RouterError(.notPaired, "Pairing is no longer valid. Pair again")
        } catch {
            return nil
        }
    }
}

struct WirelessChannel: BridgeChannel {
    let client: WirelessClient
    let reply: StatusReply

    func send(_ items: [ClipItem]) async throws -> UInt64 {
        do {
            try await client.sendBundle(items)
            return BundleManifest(items: items).totalBytes
        } catch {
            throw KitErrors.map(error, mode: .wireless)
        }
    }

    func receive(decide: @escaping @Sendable (BundleSummary) -> Bool) async throws -> (BundleSummary, [ClipItem], declined: Bool) {
        do {
            let (manifest, capture) = try await client.fetchManifest()
            let summary = KitErrors.summary(manifest)
            if manifest.isEmpty { return (summary, [], false) }
            if !decide(summary) { return (summary, [], true) }
            let items: [ClipItem]
            do {
                items = try await client.fetchBundle(captureID: capture)
            } catch BridgeError.pcError(.unsupported, _) where capture != nil {
                // the 30 s capture expired (404); take a fresh one
                items = try await client.fetchBundle(captureID: nil)
            }
            return (items.isEmpty ? BundleSummary(items: []) : summary, items, false)
        } catch {
            throw KitErrors.map(error, mode: .wireless)
        }
    }

    func status() async throws -> BridgeStatusResult { KitErrors.result(reply, fallback: .wireless) }

    func close() async {}
}

enum KitErrors {
    static func map(_ error: Error, mode: BridgeMode) -> Error {
        if error is CancellationError { return error }
        if let r = error as? RouterError { return r }
        let b = BridgeError.from(error)
        let code = BridgeErrorCode(rawValue: b.code) ?? .pcError
        return RouterError(code, b.message(mode: mode))
    }

    static func summary(_ m: BundleManifest) -> BundleSummary {
        BundleSummary(itemCount: m.itemCount, repCount: m.reps.count, totalBytes: m.totalBytes,
                      needsForeground: m.needsForeground, hasWindowsEntries: m.hasWindowsEntries)
    }

    static func result(_ r: StatusReply, fallback: BridgeMode) -> BridgeStatusResult {
        BridgeStatusResult(reachable: true, mode: r.mode ?? fallback, pcName: r.pcName, protocol: r.protocol,
                           capabilities: r.capabilities)
    }

    final class Box<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ v: T) { value = v }
        func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
        func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
    }
}
