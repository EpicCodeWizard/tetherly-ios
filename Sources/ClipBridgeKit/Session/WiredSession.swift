import Foundation

public struct SendResult: Sendable, Equatable {
    public var items: Int
    public var representations: Int
    public var bytes: UInt64
    public var elapsed: Duration
    public init(items: Int, representations: Int, bytes: UInt64, elapsed: Duration) {
        self.items = items; self.representations = representations; self.bytes = bytes; self.elapsed = elapsed
    }
}

/// Every call closes the stream, except with `keepOpen` (a held link) where only a failure closes it.
public enum WiredSession {
    public static func send(_ items: [ClipItem], over stream: any ByteStream, tokenHash: Data,
                            timeouts: Timeouts = Timeouts(), limits: FrameLimits = .standard,
                            keepOpen: Bool = false) async throws -> SendResult {
        let ch = FrameChannel(stream: stream, timeouts: timeouts, limits: limits)
        return try await ch.run(keepOpen: keepOpen) {
            let manifest = BundleManifest(items: items)
            do throws(ProtocolError) { try BundleAssembler.checkLimits(manifest, limits: limits) } catch {
                throw BridgeError.protocolError(error)
            }
            let frames = BundleEncoder.frames(for: items, manifest: manifest)
            ch.budgetBytes = manifest.totalBytes
            do {
                // small frames go out together (one write, one usbmux segment); a large payload goes out uncopied
                var batch = Data()
                batch.reserveCapacity(min(FrameChannel.chunk, 4096 + frames.reduce(0) { $0 + FrameCodec.headLength($1) + $1.payload.count }))
                let hello = Frame.hello(Hello(intent: .send, role: Hello.rolePhone, tokenHash: tokenHash))
                FrameCodec.appendHead(hello, to: &batch)
                batch.append(hello.payload)
                for f in frames {
                    let size = FrameCodec.headLength(f) + f.payload.count
                    if f.payload.count >= FrameChannel.chunk {
                        FrameCodec.appendHead(f, to: &batch)
                        try await ch.write(batch)
                        batch = Data()
                        try await ch.write(f.payload)
                        continue
                    }
                    if batch.count + size > FrameChannel.chunk {
                        try await ch.write(batch)
                        batch = Data()
                    }
                    FrameCodec.appendHead(f, to: &batch)
                    batch.append(f.payload)
                }
                if !batch.isEmpty { try await ch.write(batch) }
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                // the PC may have rejected us (AUTH, BUSY) and closed; prefer its ERROR over the write failure
                if let f = try? await ch.readFrame(timeout: .milliseconds(300)), f.type == .error {
                    throw BridgeError.fromPeer(f)
                }
                throw error
            }
            let reply = try await ch.readFrame()
            switch reply.type {
            case .ack:
                return SendResult(items: manifest.itemCount, representations: manifest.reps.count,
                                  bytes: manifest.totalBytes, elapsed: ch.elapsed)
            case .error:
                throw BridgeError.fromPeer(reply)
            default:
                throw BridgeError.protocolError(ProtocolError(.sequence, "expected ACK"))
            }
        }
    }

    /// `decide` sees the manifest before any payload; `ERROR(EMPTY)` returns no items.
    public static func receive(over stream: any ByteStream, tokenHash: Data, timeouts: Timeouts = Timeouts(),
                               limits: FrameLimits = .standard, keepOpen: Bool = false,
                               decide: @Sendable (BundleManifest) -> Void = { _ in }) async throws -> [ClipItem] {
        let ch = FrameChannel(stream: stream, timeouts: timeouts, limits: limits)
        return try await ch.run(keepOpen: keepOpen) {
            try await ch.send(.hello(Hello(intent: .receive, role: Hello.rolePhone, tokenHash: tokenHash)))
            var assembler = BundleAssembler(limits: limits)
            var gotHello = false
            while true {
                let f = try await ch.readFrame()
                if f.type == .error {
                    let e = BridgeError.fromPeer(f)
                    if case .pcError(.empty, _) = e { return [] }
                    throw e
                }
                if !gotHello {
                    guard f.type == .hello, let h = try? Hello(decoding: f.payload),
                          h.intent == .receive, h.role == Hello.rolePC else {
                        throw BridgeError.protocolError(ProtocolError(.sequence, "expected PC HELLO"))
                    }
                    gotHello = true
                    continue
                }
                let done: Bool
                do throws(ProtocolError) { done = try assembler.consume(f) } catch { throw BridgeError.protocolError(error) }
                if f.type == .bundleManifest, let m = assembler.manifest {
                    ch.budgetBytes = m.totalBytes
                    decide(m)
                }
                if done {
                    try await ch.send(.ack)
                    return assembler.items
                }
            }
        }
    }

    public static func status(over stream: any ByteStream, tokenHash: Data = Hello.zeroHash,
                              timeouts: Timeouts = Timeouts(), keepOpen: Bool = false) async throws -> StatusReply {
        try await status(over: stream, tokenHash: tokenHash, features: Hello.allFeatures, timeouts: timeouts, keepOpen: keepOpen)
    }

    /// The stream stays open only when the PC agreed; an older PC answers and closes.
    public static func requestHold(over stream: any ByteStream, tokenHash: Data,
                                   timeouts: Timeouts = Timeouts()) async throws -> (StatusReply, granted: Bool) {
        let reply = try await status(over: stream, tokenHash: tokenHash, features: Hello.allFeatures | Hello.featureHold,
                                     timeouts: timeouts, keepOpen: true)
        let granted = reply.capabilities.contains(ClipBridgeProtocol.capabilityHold)
        if !granted { await stream.close() }
        return (reply, granted)
    }

    static func status(over stream: any ByteStream, tokenHash: Data, features: UInt16,
                       timeouts: Timeouts, keepOpen: Bool) async throws -> StatusReply {
        let ch = FrameChannel(stream: stream, timeouts: timeouts, limits: .standard)
        return try await ch.run(keepOpen: keepOpen) {
            try await ch.write(FrameCodec.encode([.hello(Hello(intent: .status, role: Hello.rolePhone, features: features,
                                                               tokenHash: tokenHash)), .statusRequest]))
            let f = try await ch.readFrame()
            switch f.type {
            case .statusReply:
                do throws(ProtocolError) { return try StatusReply.decode(f.payload) } catch { throw BridgeError.protocolError(error) }
            case .error:
                throw BridgeError.fromPeer(f)
            default:
                throw BridgeError.protocolError(ProtocolError(.sequence, "expected STATUS_REPLY"))
            }
        }
    }
}

/// Races `op` against a timer; throws `BridgeError.timeout` when the timer wins. `op` must honor cancellation.
func withTimeout<T: Sendable>(_ d: Duration, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T?.self) { g in
        g.addTask { try await op() }
        g.addTask { try await Task.sleep(for: d); return nil }
        defer { g.cancelAll() }
        if let first = try await g.next(), let v = first { return v }
        throw BridgeError.timeout
    }
}

/// Frame I/O over a ByteStream with the session timeouts. Used from a single task.
final class FrameChannel {
    let stream: any ByteStream
    let timeouts: Timeouts
    var decoder: FrameDecoder
    let start = ContinuousClock.now
    /// Payload bytes the session is expected to move (extends the total budget).
    var budgetBytes: UInt64 = 0
    private var moved: UInt64 = 0
    static let chunk = 256 * 1024

    /// Set when the stream can hand over bytes it already holds (a held link): those are read without a timer.
    private let buffered: (any BufferedByteStream)?
    /// Set when the stream knows its link's speed: the total budget scales with it.
    private let rated: (any RatedByteStream)?

    init(stream: any ByteStream, timeouts: Timeouts, limits: FrameLimits) {
        self.stream = stream; self.timeouts = timeouts; self.decoder = FrameDecoder(limits: limits)
        buffered = stream as? any BufferedByteStream
        rated = stream as? any RatedByteStream
    }

    var elapsed: Duration { start.duration(to: .now) }

    private func opTimeout() throws -> Duration {
        let deadline = start + timeouts.totalBudget(forBytes: max(budgetBytes, moved), bytesPerSecond: rated?.linkBytesPerSecond)
        let left = ContinuousClock.now.duration(to: deadline)
        guard left > .zero else { throw BridgeError.timeout }
        return min(left, timeouts.noProgress)
    }

    func readFrame(timeout: Duration? = nil) async throws -> Frame {
        while true {
            do {
                if let f = try decoder.next() { return f }
            } catch {
                throw BridgeError.protocolError(error)
            }
            if let b = buffered, let data = b.readAvailable(max: FrameChannel.chunk) {
                moved += UInt64(data.count)
                decoder.append(data)
                continue
            }
            var t = try opTimeout()
            if let timeout { t = min(t, timeout) }
            let s = stream
            let data = try await withTimeout(t) { try await s.read(max: FrameChannel.chunk) }
            if data.isEmpty {
                if decoder.bufferedByteCount > 0 {
                    throw BridgeError.protocolError(ProtocolError(nil, "stream ended mid-frame"))
                }
                throw BridgeError.io("connection closed")
            }
            moved += UInt64(data.count)
            decoder.append(data)
        }
    }

    func send(_ f: Frame) async throws { try await write(FrameCodec.encode(f)) }

    func write(_ data: Data) async throws {
        var off = 0
        let s = stream
        while off < data.count {
            let end = min(off + FrameChannel.chunk, data.count)
            // a slice shares the buffer, no copy
            let piece = data[(data.startIndex + off)..<(data.startIndex + end)]
            try await withTimeout(try opTimeout()) { try await s.write(piece) }
            moved += UInt64(piece.count)
            off = end
        }
    }

    /// Closes the stream on failure, and on success unless `keepOpen`.
    func run<T: Sendable>(keepOpen: Bool = false, _ body: () async throws -> T) async throws -> T {
        do {
            let v = try await body()
            if !keepOpen { await stream.close() }
            return v
        } catch {
            if error is CancellationError || Task.isCancelled {
                await stream.close()
                throw CancellationError()
            }
            let b = BridgeError.from(error)
            if case .protocolError(let p) = b, let code = p.code {
                let s = stream
                _ = try? await withTimeout(.milliseconds(200)) { try await s.write(FrameCodec.encode(.error(code, p.message))) }
            }
            await stream.close()
            throw b
        }
    }
}
