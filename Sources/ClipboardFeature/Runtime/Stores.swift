import Foundation
import Security
import ClipBridgeKit

/// Pairing profiles in the Keychain. Account "profiles" holds the JSON list; the single record of older
/// builds (account "pairing") is migrated once.
enum PairingKeychain {
    static let service = "com.epiccodewizard.clipbridge.dev"
    static let legacyAccount = "pairing"
    static let account = "profiles"

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static func read(_ account: String) -> Data? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        guard status == errSecSuccess, let data = out as? Data else {
            if status != errSecItemNotFound { Log.error("keychain read failed: \(status)") }
            return nil
        }
        return data
    }

    static func loadProfiles() -> [PairingProfile] {
        if let d = read(account), let list = try? JSONDecoder().decode([PairingProfile].self, from: d) { return list }
        guard let d = read(legacyAccount), let record = try? JSONDecoder().decode(PairingRecord.self, from: d) else { return [] }
        let list = ProfileList.upsert(record, into: []).list
        if saveProfiles(list) { SecItemDelete(query(legacyAccount) as CFDictionary) }
        return list
    }

    @discardableResult
    static func saveProfiles(_ list: [PairingProfile]) -> Bool {
        guard let data = try? JSONEncoder().encode(list) else { return false }
        SecItemDelete(query(account) as CFDictionary)
        var item = query(account)
        item[kSecValueData as String] = data
        // readable in the background after the first unlock, so a locked-phone shortcut run can use it
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        if status != errSecSuccess { Log.error("keychain write failed: \(status)") }
        return status == errSecSuccess
    }

    static func deleteAll() {
        for a in [account, legacyAccount] {
            let status = SecItemDelete(query(a) as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound { Log.error("keychain delete failed: \(status)") }
        }
    }
}

enum Defaults {
    static let settingsKey = "cb.settings.v1"
    static let modeKey = "cb.mode.v1"
    static let runsKey = "cb.runs.v1"
    static let activeProfileKey = "cb.activeProfile.v1"

    static var store: UserDefaults { .standard }

    static func loadSettings() -> AppSettings {
        guard let d = store.data(forKey: settingsKey), let s = try? JSONDecoder().decode(AppSettings.self, from: d) else {
            return AppSettings()
        }
        return s
    }

    static func saveSettings(_ s: AppSettings) {
        if let d = try? JSONEncoder().encode(s) { store.set(d, forKey: settingsKey) }
    }

    static func loadRuns() -> [RunRecord] {
        guard let d = store.data(forKey: runsKey), let r = try? JSONDecoder().decode([RunRecord].self, from: d) else { return [] }
        return r
    }

    static func saveRuns(_ runs: [RunRecord]) {
        if let d = try? JSONEncoder().encode(Array(runs.suffix(RunLog.capacity))) { store.set(d, forKey: runsKey) }
    }
}

final class DefaultsModeCache: ModeCacheStore, @unchecked Sendable {
    private let onChange: @Sendable (BridgeMode) -> Void
    /// The router reads the mode twice per transfer; UserDefaults is read once.
    private let memory: Locked<BridgeMode?>

    init(onChange: @escaping @Sendable (BridgeMode) -> Void) {
        self.onChange = onChange
        memory = Locked(Defaults.store.string(forKey: Defaults.modeKey).flatMap(BridgeMode.init(rawValue:)))
    }

    func load() -> BridgeMode? { memory.get() }

    func save(_ mode: BridgeMode) {
        memory.set(mode)
        Defaults.store.set(mode.rawValue, forKey: Defaults.modeKey)
        onChange(mode)
    }
}

/// Thread-safe holder for values the background services read (settings, pairing).
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ v: Value) { lock.lock(); value = v; lock.unlock() }
    func exchange(_ replacement: Value) -> Value { lock.lock(); defer { lock.unlock() }; let v = value; value = replacement; return v }
}
