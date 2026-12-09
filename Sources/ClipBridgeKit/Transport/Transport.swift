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

public enum HTTPBody: Sendable, Equatable {
    case none
    case data(Data)
    case file(URL)
}

public struct HTTPRequestSpec: Sendable, Equatable {
    public var method: String
    public var url: URL
    public var headers: [String: String]
    public var body: HTTPBody
    /// Whole-request timeout; nil leaves it to the transport.
    public var timeout: Duration?

    public init(method: String, url: URL, headers: [String: String] = [:], body: HTTPBody = .none,
                timeout: Duration? = nil) {
        self.method = method; self.url = url; self.headers = headers; self.body = body; self.timeout = timeout
    }
}

public struct HTTPResponseSpec: Sendable, Equatable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data
    /// Set instead of `body` when the transport downloaded to a file.
    public var bodyFile: URL?

    public init(status: Int, headers: [String: String] = [:], body: Data = Data(), bodyFile: URL? = nil) {
        self.status = status; self.headers = headers; self.body = body; self.bodyFile = bodyFile
    }

    public func header(_ name: String) -> String? {
        let n = name.lowercased()
        return headers.first { $0.key.lowercased() == n }?.value
    }

    public func bodyData() throws -> Data {
        if let bodyFile { return try Data(contentsOf: bodyFile) }
        return body
    }
}

/// Performs HTTP requests (URLSession in the app, a fake in tests). Connection failures throw.
public protocol HTTPTransport: Sendable {
    func send(_ req: HTTPRequestSpec) async throws -> HTTPResponseSpec
}
