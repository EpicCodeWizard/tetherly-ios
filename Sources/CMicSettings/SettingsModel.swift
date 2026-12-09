import Foundation

// Settings model shared by the app and the host tests (Foundation only).
// Not set / set / unsupported; nothing is ever removed; gated settings are opt-in, confirmed
// twice, and never re-applied after a failure.

/// A concrete value. Integers are Int64 so 64-bit socket and session values round-trip.
public enum SettingValue: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case list([SettingValue])
    case dict([String: SettingValue])

    public var description: String {
        switch self {
        case .bool(let b): return b ? "on" : "off"
        case .int(let i): return String(i)
        case .double(let d): return String(d)
        case .string(let s): return s
        case .list(let l): return "[" + l.map(\.description).joined(separator: ", ") + "]"
        case .dict(let d): return "{" + d.keys.sorted().map { "\($0): \(d[$0]!.description)" }.joined(separator: ", ") + "}"
        }
    }

    public var boolValue: Bool? { if case .bool(let b) = self { return b } else { return nil } }
    public var intValue: Int64? {
        switch self {
        case .int(let i): return i
        case .double(let d): return Int64(exactly: d.rounded()) ?? nil
        case .bool(let b): return b ? 1 : 0
        default: return nil
        }
    }
    public var doubleValue: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }
    public var stringValue: String? { if case .string(let s) = self { return s } else { return nil } }
}

public enum SettingState: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    case notSet
    case set(SettingValue)

    public var value: SettingValue? { if case .set(let v) = self { return v } else { return nil } }
    public var isSet: Bool { value != nil }
    public var description: String { value.map { $0.description } ?? "not set" }
}

public enum ApplyResult: Codable, Equatable, Sendable {
    case notApplied
    case applied
    case unsupported(String)  // the device/OS lacks it or rejected it (with the error)
    case failed(String)       // it was attempted and broke something (hang, crash, error)
}

public enum SettingStatus: Equatable, Sendable {
    case notSet
    case set(SettingValue)
    case unsupported(String)
    case failedOnDevice(String)

    /// A failed or unsupported result wins: that is what happened on this device.
    public static func resolve(_ state: SettingState, _ result: ApplyResult) -> SettingStatus {
        switch result {
        case .unsupported(let why): return .unsupported(why)
        case .failed(let why): return .failedOnDevice(why)
        case .notApplied, .applied:
            if case .set(let v) = state { return .set(v) }
            return .notSet
        }
    }
}

public enum ApplyScope: String, Codable, Sendable, CaseIterable {
    case live                // applied immediately
    case sessionReconfigure  // AVAudioSession preferences re-applied (the unit restarts)
    case unitRebuild         // the input audio unit is rebuilt
    case nextLaunch          // read at startup (e.g. dispatch queue QoS)
    case buildTime           // Info.plist key: changed with tools/build-switch.sh, then rebuild
    case readOnly            // shown, never written
    case unavailable         // needs an entitlement a free Apple ID cannot sign

    public var label: String {
        switch self {
        case .live: return "live"
        case .sessionReconfigure: return "session reconfigure"
        case .unitRebuild: return "audio unit rebuild"
        case .nextLaunch: return "next launch"
        case .buildTime: return "build-time"
        case .readOnly: return "read-only"
        case .unavailable: return "unavailable"
        }
    }
}

public enum GateKind: String, Codable, Sendable {
    case hangsThisDevice      // known to stop capture or need an app restart on this iPhone
    case privateAPI
    case realTimePolicy
    case receiverMayMisparse  // changes the wire format
}

/// Off by default, double confirmation, never in presets or reset, never re-applied after a failure.
public struct Gate: Codable, Equatable, Sendable {
    public var kind: GateKind
    public var label: String
    public var evidence: String

    public init(_ kind: GateKind, _ label: String, evidence: String) {
        self.kind = kind
        self.label = label
        self.evidence = evidence
    }
}

public enum ValueKind: Codable, Equatable, Sendable {
    case bool
    case int(min: Int64?, max: Int64?, unit: String?)
    case double(min: Double?, max: Double?, unit: String?)
    case choice([Choice])  // enum: stored as .int(raw) or .string(name)
    case string
    case json              // complex (dictionary/array) values, edited as JSON

    public struct Choice: Codable, Equatable, Sendable, Hashable {
        public var title: String
        public var value: SettingValue
        public init(_ title: String, _ value: SettingValue) {
            self.title = title
            self.value = value
        }
    }
}

public struct SettingDescriptor: Codable, Equatable, Sendable, Identifiable {
    public var id: String          // stable forever; never reused or removed
    public var group: String
    public var title: String
    public var info: String        // what it does, plus measured effect on this device
    public var kind: ValueKind
    public var scope: ApplyScope
    public var shipped: SettingState  // default: .notSet, or the known-good build's value
    public var gate: Gate?
    public var perDevice: Bool     // stored per input port (AVAudioSessionPortDescription uid)

    public init(_ id: String, group: String, title: String, info: String = "", kind: ValueKind, scope: ApplyScope,
                shipped: SettingState = .notSet, gate: Gate? = nil, perDevice: Bool = false) {
        self.id = id
        self.group = group
        self.title = title
        self.info = info
        self.kind = kind
        self.scope = scope
        self.shipped = shipped
        self.gate = gate
        self.perDevice = perDevice
    }

    public var searchText: String { "\(id) \(group) \(title) \(info)".lowercased() }
}
