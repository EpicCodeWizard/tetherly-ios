import Foundation

/// The app keeps the token in the Keychain; this only carries it in memory.
public struct PairingRecord: Sendable, Equatable, Codable {
    public var pcName: String
    public var host: String
    public var port: UInt16
    public var token: String
    public init(pcName: String, host: String, port: UInt16, token: String) {
        self.pcName = pcName; self.host = host; self.port = port; self.token = token
    }
}

public struct AppSettings: Sendable, Equatable, Codable {
    public enum FullFidelity: String, Sendable, Codable, CaseIterable { case auto, always }
    public enum KeepWindowsFormats: String, Sendable, Codable, CaseIterable { case auto, always }
    public var fullFidelity: FullFidelity = .auto
    /// `always`: a RECEIVE carrying Windows entries goes foreground so they are stored losslessly.
    public var keepWindowsFormats: KeepWindowsFormats = .auto
    public init() {}
}

/// Sizes, types and timings only; never content.
public struct RunRecord: Sendable, Equatable, Codable, Identifiable {
    public enum Kind: String, Sendable, Codable { case send, receive, status }
    public var id: Int
    public var kind: Kind
    public var at: Date
    /// "sent", "sent-full-fidelity", "ready", "done", "empty", "error"
    public var status: String
    public var mode: BridgeMode?
    public var items: Int
    public var bytes: Int64
    public var utis: [String]
    public var ms: Int
    public var message: String?
    /// The `run` a shortcut put in a tetherly:// link, so `/wait?run=` can find this run.
    public var tag: String?
    public init(id: Int, kind: Kind, at: Date, status: String, mode: BridgeMode?, items: Int, bytes: Int64,
                utis: [String], ms: Int, message: String? = nil, tag: String? = nil) {
        self.id = id; self.kind = kind; self.at = at; self.status = status; self.mode = mode
        self.items = items; self.bytes = bytes; self.utis = utis; self.ms = ms; self.message = message; self.tag = tag
    }
}

public struct BridgeStatusResult: Sendable, Equatable, Codable {
    public var reachable: Bool
    public var mode: BridgeMode?
    public var pcName: String?
    public var `protocol`: Int?
    public var capabilities: [String]
    public var message: String?
    public init(reachable: Bool, mode: BridgeMode? = nil, pcName: String? = nil, protocol: Int? = nil,
                capabilities: [String] = [], message: String? = nil) {
        self.reachable = reachable; self.mode = mode; self.pcName = pcName; self.protocol = `protocol`
        self.capabilities = capabilities; self.message = message
    }
}
