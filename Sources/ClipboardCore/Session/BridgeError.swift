import Foundation

/// Failure of a bridge operation, with a short sentence-case `message` for the user.
public enum BridgeError: Error, Sendable, Equatable {
    /// Nobody answered: no wired connection in time, or the wireless server is unreachable or in Wired mode.
    case noPC
    case timeout
    case pcError(ErrorCode, String)
    case auth
    case protocolError(ProtocolError)
    /// The connection failed mid-session. The text is diagnostic only and never holds content or addresses.
    case io(String)

    public var message: String {
        switch self {
        case .noPC: return "PC not reachable"
        case .timeout: return "PC took too long to answer"
        case .auth: return "Not paired with this PC"
        case .io: return "Connection to the PC was lost"
        case .pcError(let code, _):
            switch code {
            case .busy: return "PC is busy with another transfer"
            case .empty: return "PC clipboard is empty"
            case .tooLarge: return "Clipboard is too large"
            case .timeout: return "PC timed out"
            case .auth: return "Not paired with this PC"
            case .unsupported: return "PC does not support this"
            default: return "PC reported an error (code \(code.rawValue))"
            }
        case .protocolError(let e):
            if e.code == .tooLarge { return "Clipboard is too large" }
            if e.isTruncated { return "Connection to the PC was lost" }
            return "Unexpected reply from the PC (code \(e.code?.rawValue ?? 0))"
        }
    }

    public func message(mode: BridgeMode?) -> String {
        if case .noPC = self, let mode { return "PC not reachable (\(mode.rawValue))" }
        return message
    }

    public var code: String {
        switch self {
        case .noPC: return "no_pc"
        case .timeout: return "timeout"
        case .auth: return "not_paired"
        case .io: return "pc_error"
        case .pcError(let c, _):
            switch c {
            case .busy: return "busy"
            case .tooLarge: return "too_large"
            case .auth: return "not_paired"
            case .timeout: return "timeout"
            default: return "pc_error"
            }
        case .protocolError(let e): return e.code == .tooLarge ? "too_large" : "pc_error"
        }
    }

    /// Maps any error to a BridgeError; cancellation is not mapped (check `Task.isCancelled` first).
    public static func from(_ error: any Error) -> BridgeError {
        if let b = error as? BridgeError { return b }
        if let p = error as? ProtocolError { return .protocolError(p) }
        if let p = error as? POSIXTransportError { return .io(p.description) }
        return .io("transport error")
    }

    static func fromPeer(_ f: Frame) -> BridgeError {
        guard let info = f.errorInfo else { return .protocolError(ProtocolError(.badFrame, "bad ERROR")) }
        let code = ErrorCode(rawValue: info.code) ?? .internalError
        if code == .auth { return .auth }
        return .pcError(code, info.message)
    }
}

public struct Timeouts: Sendable, Equatable {
    /// Mode probe window: wired accept, wireless `GET /status`.
    public var probe: Duration = .milliseconds(500)
    /// Longest wait for any progress on a frame.
    public var noProgress: Duration = .seconds(2)
    /// Session budget for the first `freeBytes` of payload.
    public var total: Duration = .seconds(5)
    public var freeBytes: UInt64 = 1 << 20
    /// One extra second per this many payload bytes above `freeBytes` (when the link speed is unknown).
    public var bytesPerExtraSecond: UInt64 = 8 << 20
    /// With a known link speed: `total` of slack plus this many times the bytes' time at that speed.
    public var speedFactor: Double = 2

    public init() {}

    public init(probe: Duration = .milliseconds(500), noProgress: Duration = .seconds(2), total: Duration = .seconds(5)) {
        self.probe = probe; self.noProgress = noProgress; self.total = total
    }

    /// `bytesPerSecond`: the link's speed, when the stream knows it.
    public func totalBudget(forBytes bytes: UInt64, bytesPerSecond: Double? = nil) -> Duration {
        if let r = bytesPerSecond, r > 0 {
            return total + .milliseconds(Int64((Double(bytes) / r * speedFactor * 1000).rounded(.up)))
        }
        guard bytes > freeBytes, bytesPerExtraSecond > 0 else { return total }
        let extra = (bytes - freeBytes + bytesPerExtraSecond - 1) / bytesPerExtraSecond
        return total + .seconds(Int64(extra))
    }
}
