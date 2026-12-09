import Foundation

/// One entry per permission, capability or restricted entitlement the app has, or may get.
public enum PermissionID: String, CaseIterable, Sendable, Codable {
    case camera, microphone
    case photos, photosAddOnly
    case contacts, calendars, reminders, music
    case localNetwork, bluetooth, notifications, pasteboard
    case files, backgroundModes, backgroundRefresh
    case liveActivities, location, motion, speech, faceID, tracking
    case multicastEntitlement, wifiInfoEntitlement, pushEntitlement
}

/// Whether the app needs the item.
public enum PermissionNecessity: String, Sendable, Codable {
    /// A feature does not work without it (or the app cannot run correctly without it).
    case required
    /// A feature gets better with it; the app works without.
    case optional
    /// Nothing uses it. Listed so nobody adds a prompt for it by accident.
    case notNeeded
}

/// How the system asks, and whether the app can ask on its own.
public enum PermissionMechanism: String, Sendable, Codable {
    /// A request API shows the system dialog.
    case requestAPI
    /// No request API; a short probe of the protected resource makes the system show the dialog.
    case triggerByUse
    /// The dialog appears on the first real use and cannot be asked for. Setup does not trigger it.
    case promptOnUse
    /// No dialog; a switch in Settings.
    case settingsToggle
    /// Info.plist or capability only; nothing to ask.
    case configuration
    /// A restricted entitlement in the provisioning profile; not a user choice.
    case entitlement
}

/// Current authorization of an item.
public enum PermissionStatus: String, Sendable, Codable {
    case notDetermined
    case granted
    /// Limited photos, limited contacts, write-only calendar.
    case limited
    case denied
    /// Blocked by parental controls or a profile; the user cannot change it.
    case restricted
    /// The system gives no way to read it (local network, paste).
    case unknown
    /// Not a user permission, or not used by the app.
    case notApplicable
    /// The running bundle has no usage description for it; asking would crash the app, so it is never asked.
    case missingFromPlist
    /// A restricted entitlement this signing identity does not have.
    case unavailable

    /// True when the feature can use the resource.
    public var isUsable: Bool { self == .granted || self == .limited }
}

/// What a request did.
public enum PermissionOutcome: String, Sendable, Codable {
    case granted
    case limited
    /// The user said no (now).
    case denied
    case restricted
    /// It was decided before; no dialog was shown.
    case alreadyGranted
    case alreadyDenied
    /// The probe ran and the dialog was shown, but the answer cannot be read back.
    case triggered
    /// No dialog came back in time (the user did not answer, or the app was not in front).
    case timedOut
    /// Nothing to ask: paste, Settings toggles, configuration and entitlements.
    case notRequestable
    /// Not used by the app; never asked.
    case notNeeded
    /// Could not ask (for example the usage description is missing).
    case failed
}

public struct PermissionItem: Sendable, Identifiable {
    public let id: PermissionID
    public let title: String
    public let necessity: PermissionNecessity
    public let mechanism: PermissionMechanism
    /// Info.plist keys the app bundle must have for this item (usage descriptions and the like).
    public let plistKeys: [String]
    /// Values of UIBackgroundModes this item needs.
    public let backgroundModes: [String]
    /// Values of NSBonjourServices this item needs.
    public let bonjourServices: [String]
    /// The API that shows the prompt or reads the state.
    public let api: String
    /// Minimum iOS of the prompt or the API (checked against Apple's documentation).
    public let minIOS: String
    /// Which feature needs it.
    public let feature: String
    /// False when a free-team xtool signing identity cannot have it.
    public let freeTeam: Bool
    public let entitlement: String?
    /// What happens without it (or when it is denied).
    public let fallback: String
    public let notes: String

    /// True when setup has something to ask: the item is needed and the app can trigger the dialog.
    public var isRequestable: Bool {
        necessity != .notNeeded && (mechanism == .requestAPI || mechanism == .triggerByUse)
    }
}

public struct PermissionResult: Sendable, Identifiable {
    public let id: PermissionID
    public let outcome: PermissionOutcome
    /// Status after the request.
    public let status: PermissionStatus
    /// One line for a log or a label.
    public let detail: String

    public init(id: PermissionID, outcome: PermissionOutcome, status: PermissionStatus, detail: String = "") {
        self.id = id; self.outcome = outcome; self.status = status; self.detail = detail
    }
}

public struct PermissionProgress: Sendable {
    public enum Stage: Sendable { case willAsk, finished(PermissionResult) }
    /// 1-based position among the items being asked.
    public let index: Int
    public let total: Int
    public let id: PermissionID
    public let stage: Stage

    public init(index: Int, total: Int, id: PermissionID, stage: Stage) {
        self.index = index; self.total = total; self.id = id; self.stage = stage
    }
}

public struct PermissionsReport: Sendable {
    public let results: [PermissionResult]

    public init(results: [PermissionResult]) { self.results = results }

    public func result(_ id: PermissionID) -> PermissionResult? { results.first { $0.id == id } }

    /// Required items that are not usable. Empty means the app can do everything it must.
    public var requiredMissing: [PermissionID] { missing(.required) }
    /// Optional items that are not usable.
    public var optionalMissing: [PermissionID] { missing(.optional) }
    /// Items the user can only fix in Settings (denied or restricted).
    public var needsSettings: [PermissionID] {
        results.filter { $0.status == .denied || $0.status == .restricted }.map(\.id)
    }
    public var allRequiredGranted: Bool { requiredMissing.isEmpty }

    private func missing(_ n: PermissionNecessity) -> [PermissionID] {
        let wanted = Set(PermissionInventory.items.filter { $0.necessity == n && $0.isRequestable }.map(\.id))
        return results.filter { wanted.contains($0.id) && !$0.status.isUsable && $0.outcome != .triggered }.map(\.id)
    }
}
