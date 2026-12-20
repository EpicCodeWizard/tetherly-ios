import Foundation

/// Versioned; unknown keys are kept so nothing another build wrote is lost.
public struct SettingsFile: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var schemaVersion: Int
    /// Explicit choices only; an explicit `.notSet` overrides a shipped default.
    public var values: [String: SettingState]
    /// Gated settings that hung or failed on this device: never re-applied automatically.
    public var failedOnDevice: [String: String]
    public var lastResults: [String: ApplyResult]

    public init(schemaVersion: Int = SettingsFile.currentVersion, values: [String: SettingState] = [:],
                failedOnDevice: [String: String] = [:], lastResults: [String: ApplyResult] = [:]) {
        self.schemaVersion = schemaVersion
        self.values = values
        self.failedOnDevice = failedOnDevice
        self.lastResults = lastResults
    }
}

/// Thread-safe store of setting choices. Keys of per-device settings are "id|<device uniqueID>".
public final class SettingsStore: @unchecked Sendable {
    private let lock = NSLock()
    private var file: SettingsFile
    private let url: URL?

    public init(url: URL?) {
        self.url = url
        if let url, let data = try? Data(contentsOf: url), let decoded = try? SettingsStore.decode(data) {
            file = decoded
        } else {
            file = SettingsFile()
        }
    }

    public static func key(_ id: String, device: String?) -> String { device.map { "\(id)|\($0)" } ?? id }

    public func state(_ d: SettingDescriptor, device: String? = nil) -> SettingState {
        lock.withLock { file.values[Self.key(d.id, device: d.perDevice ? device : nil)] } ?? d.shipped
    }

    public func isExplicit(_ d: SettingDescriptor, device: String? = nil) -> Bool {
        lock.withLock { file.values[Self.key(d.id, device: d.perDevice ? device : nil)] != nil }
    }

    /// Choosing a gated setting by hand clears its failure mark; that is the only way back.
    /// `persist: false` changes it in memory only, for values that change many times a second.
    public func set(_ d: SettingDescriptor, _ state: SettingState, device: String? = nil, persist: Bool = true) {
        let k = Self.key(d.id, device: d.perDevice ? device : nil)
        lock.withLock {
            file.values[k] = state
            if d.gate != nil, state.isSet { file.failedOnDevice[d.id] = nil }
        }
        if persist { save() }
    }

    public func clear(_ d: SettingDescriptor, device: String? = nil, persist: Bool = true) {
        let k = Self.key(d.id, device: d.perDevice ? device : nil)
        lock.withLock { _ = file.values.removeValue(forKey: k) }
        if persist { save() }
    }

    /// Clears a setting for every device and the device-independent value.
    public func clearEveryDevice(_ id: String) {
        let changed: Bool = lock.withLock {
            let keys = file.values.keys.filter { $0 == id || $0.hasPrefix(id + "|") }
            for k in keys { file.values.removeValue(forKey: k) }
            return !keys.isEmpty
        }
        if changed { save() }
    }

    public func markFailed(_ id: String, _ why: String) {
        lock.withLock {
            file.failedOnDevice[id] = why
            file.lastResults[id] = .failed(why)
        }
        save()
    }

    public func failure(_ id: String) -> String? { lock.withLock { file.failedOnDevice[id] } }

    /// The user cleared the mark: the setting applies again if it is still chosen.
    public func clearFailure(_ id: String) {
        lock.withLock {
            file.failedOnDevice[id] = nil
            file.lastResults[id] = nil
        }
        save()
    }

    public func recordResult(_ id: String, _ result: ApplyResult) {
        lock.withLock { file.lastResults[id] = result }
    }

    public func result(_ id: String) -> ApplyResult { lock.withLock { file.lastResults[id] } ?? .notApplied }

    /// Failed gated settings are never re-applied; a gated setting applies only if the user set it.
    public func shouldApply(_ d: SettingDescriptor, device: String? = nil) -> SettingValue? {
        let s = state(d, device: device)
        guard let v = s.value else { return nil }
        if d.gate != nil {
            guard isExplicit(d, device: device) else { return nil }
            if failure(d.id) != nil { return nil }
        }
        return v
    }

    /// Removes every choice, so gated settings are off. Failure records stay.
    public func reset() {
        lock.withLock { file.values.removeAll() }
        save()
    }

    /// Applies a preset after the UI showed its diff. Gated keys are refused, whatever the preset says.
    @discardableResult
    public func apply(preset: Preset, descriptors: [String: SettingDescriptor]) -> [String] {
        var refused: [String] = []
        lock.withLock {
            for (id, state) in preset.values {
                guard let d = descriptors[id], d.gate == nil else {
                    refused.append(id)
                    continue
                }
                file.values[id] = state
            }
        }
        save()
        return refused
    }

    public func diff(preset: Preset, descriptors: [String: SettingDescriptor]) -> [(id: String, from: SettingState, to: SettingState)] {
        preset.values.keys.sorted().compactMap { id in
            guard let d = descriptors[id] else { return nil }
            let from = state(d)
            let to = preset.values[id]!
            return from == to ? nil : (id, from, to)
        }
    }

    // MARK: Persistence, export, import

    public func snapshot() -> SettingsFile { lock.withLock { file } }

    public func exportData() throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(snapshot())
    }

    /// Keeps this device's failure records: another phone's file must not re-arm a setting that hung this one.
    public func importData(_ data: Data) throws {
        var incoming = try Self.decode(data)
        lock.withLock {
            incoming.failedOnDevice.merge(file.failedOnDevice) { _, mine in mine }
            incoming.lastResults = file.lastResults
            file = incoming
        }
        save()
    }

    public static func decode(_ data: Data) throws -> SettingsFile {
        let f = try JSONDecoder().decode(SettingsFile.self, from: data)
        guard f.schemaVersion <= SettingsFile.currentVersion else {
            throw NSError(domain: "com.tetherly.dev.camera.settings", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "settings file version \(f.schemaVersion) is newer than this build (\(SettingsFile.currentVersion))"])
        }
        return f
    }

    public func save() {
        guard let url else { return }
        let data: Data? = lock.withLock {
            let enc = JSONEncoder()
            enc.outputFormatting = [.sortedKeys]
            return try? enc.encode(file)
        }
        if let data { try? data.write(to: url, options: .atomic) }
    }
}

public struct Preset: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var info: String
    public var values: [String: SettingState]

    public init(id: String, title: String, info: String, values: [String: SettingState]) {
        self.id = id
        self.title = title
        self.info = info
        self.values = values
    }
}
