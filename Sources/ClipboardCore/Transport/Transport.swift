import Foundation

/// A bidirectional byte pipe. Implementations must honor task cancellation in `read` and `write`.
public protocol ByteStream: Sendable {
    /// Up to `max` bytes; empty means EOF.
    func read(max: Int) async throws -> Data
    func write(_ d: Data) async throws
    /// Idempotent. Pending and later reads return EOF or throw.
    func close() async
}

/// Delivers received bytes from its own I/O callback, so a held link needs no reading task.
public protocol PushByteStream: ByteStream {
    /// Starts delivery: `sink` gets every received chunk in order, then nil once at EOF or on an error.
    /// Called at most once; `read` must not be used afterwards.
    func startPush(_ sink: @escaping @Sendable (Data?) -> Void)
}

/// A stream that knows its link's speed (a data link channel). The session budget scales with it.
public protocol RatedByteStream: ByteStream {
    /// Bytes per second of the link under the stream, current at the call; nil when unknown.
    var linkBytesPerSecond: Double? { get }
}

protocol BufferedByteStream: ByteStream {
    /// Buffered bytes (up to `max`), nil when none are waiting.
    func readAvailable(max: Int) -> Data?
}

public protocol WiredAcceptor: Sendable {
    /// Listens on 127.0.0.1:`port` and returns the first connection. Throws `BridgeError.noPC` if none arrives in time.
    func acceptOne(port: UInt16, timeout: Duration) async throws -> any ByteStream
}
