import MicrophoneRuntime
import MicrophoneSettings
import Foundation

/// Thread-safe: read from the audio queue, the telemetry queue and the main actor.
final class SettingsEngine: @unchecked Sendable {
    static let shared = SettingsEngine()

    let store: SettingsStore
    let staticByID: [String: SettingDescriptor]
    private let lock = NSLock()
    private var readbacks: [String: String] = [:]
    var onChange: (@Sendable (SettingDescriptor) -> Void)?

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = SettingsStore(url: dir.appendingPathComponent("microphone-settings.json"))
        staticByID = Dictionary(uniqueKeysWithValues: StaticCatalogue.all.map { ($0.id, $0) })
    }

    // MARK: Descriptors

    func descriptor(_ id: String) -> SettingDescriptor? { staticByID[id] }
    var allDescriptors: [SettingDescriptor] { StaticCatalogue.all }
    /// The microphone has no private API settings, so every user sees the whole list.
    var userDescriptors: [SettingDescriptor] { allDescriptors }
    var descriptorsByID: [String: SettingDescriptor] { staticByID }

    // MARK: Values

    /// The value to apply, or nil for "not set" (or a gated setting that is off / failed here).
    func value(_ id: String) -> SettingValue? {
        guard let d = descriptor(id) else { return nil }
        return store.shouldApply(d)
    }

    func bool(_ id: String) -> Bool? { value(id)?.boolValue }
    func int(_ id: String) -> Int? { value(id)?.intValue.map { Int($0) } }
    func double(_ id: String) -> Double? { value(id)?.doubleValue }
    func string(_ id: String) -> String? { value(id)?.stringValue }

    func setReadback(_ id: String, _ text: String) { lock.withLock { readbacks[id] = text } }
    func readback(_ id: String) -> String? { lock.withLock { readbacks[id] } }

    func record(_ id: String, _ error: String?) {
        if let error {
            store.recordResult(id, .unsupported(error))
            bootCheckpoint("settings: \(id) not applied: \(error)")
        } else {
            store.recordResult(id, .applied)
        }
    }

    // MARK: Changes (from the UI)

    func change(_ d: SettingDescriptor, to state: SettingState) {
        let old = store.state(d)
        store.set(d, state)
        bootCheckpoint("settings: \(d.id) \(old) -> \(state) (\(d.scope.label))")
        onChange?(d)
    }

    func clear(_ d: SettingDescriptor) {
        let old = store.state(d)
        store.clear(d)
        bootCheckpoint("settings: \(d.id) \(old) -> default \(d.shipped)")
        onChange?(d)
    }

    /// Stores without onChange; the caller re-applies once per scope afterwards.
    func setQuietly(_ d: SettingDescriptor, to state: SettingState?) {
        let old = store.state(d)
        if let state { store.set(d, state) } else { store.clear(d) }
        bootCheckpoint("settings: \(d.id) \(old) -> \(state.map { "\($0)" } ?? "default \(d.shipped)") (batch)")
    }

    func resetAll() {
        store.reset()
        bootCheckpoint("settings: reset to defaults (gated settings off)")
    }

    // MARK: Builders

    func sockOpts() -> cm_sock_opts {
        func i32(_ id: String) -> Int32 { int(id).map { Int32(clamping: $0) } ?? -1 }
        func b32(_ id: String) -> Int32 { bool(id).map { $0 ? 1 : 0 } ?? -1 }
        return cm_sock_opts(nodelay: b32("sock.nodelay"), sndbuf: i32("sock.sndbuf"), notsent_lowat: i32("sock.notsentLowat"),
                            service_type: i32("sock.serviceType"), stats: bool("proto.stats") == false ? 0 : 1,
                            queue_bytes: bool("sock.queueWhenBlocked") == true ? 512 << 10 : 0)
    }

    func qosClass(_ id: String) -> UInt32 {
        switch string(id) {
        case "background": return QOS_CLASS_BACKGROUND.rawValue
        case "utility": return QOS_CLASS_UTILITY.rawValue
        case "userInitiated": return QOS_CLASS_USER_INITIATED.rawValue
        case "userInteractive": return QOS_CLASS_USER_INTERACTIVE.rawValue
        case "default": return QOS_CLASS_DEFAULT.rawValue
        default: return 0
        }
    }

    var sampleFormat: UInt8 {
        switch string("fmt.sampleFormat") {
        case "s16": return UInt8(CM_FMT_S16)
        case "s24": return UInt8(CM_FMT_S24)
        case "s32": return UInt8(CM_FMT_S32)
        default: return UInt8(CM_FMT_F32)
        }
    }

    func systemStateLines() -> [String] {
        [
            "Low Power Mode: \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "on" : "off")",
            "Thermal state: \(ProcessInfo.processInfo.thermalState.name)",
        ]
    }
}

extension ProcessInfo.ThermalState {
    var name: String {
        switch self {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }
}

enum BuildFlags {
    static var summary: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let modes = (info["UIBackgroundModes"] as? [String]) ?? []
        return "background modes [\(modes.joined(separator: ", "))]"
    }
}
