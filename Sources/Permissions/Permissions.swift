@_exported import PermissionsCore
import AVFoundation
import Contacts
import CoreBluetooth
import EventKit
import MediaPlayer
import Network
import Photos
import UIKit
import UserNotifications

/// One place that knows every permission the app can need.
///
///     let report = await Permissions.requestAll { p in ... }
///     if !report.allRequiredGranted { show(report.needsSettings); Permissions.openSettings() }
///
/// Nothing here runs by itself. `requestAll` shows one system dialog at a time and waits for each answer.
/// Every item is checked against the running bundle first: asking for a permission whose usage
/// description is missing from Info.plist would terminate the app, so such an item is reported as
/// `.missingFromPlist` and never asked.
@MainActor
public enum Permissions {
    /// Static data, one entry per item.
    public static var inventory: [PermissionItem] { PermissionInventory.items }

    // MARK: Status

    /// Current authorization. Local network keeps the last answer setup observed (the system has no API to read it).
    public static func status(_ id: PermissionID) async -> PermissionStatus {
        let item = PermissionInventory.item(id)
        if item.mechanism == .entitlement { return .unavailable }
        if item.necessity == .notNeeded { return .notApplicable }
        if !plistIsComplete(item) { return .missingFromPlist }
        switch id {
        case .camera:
            return map(AVCaptureDevice.authorizationStatus(for: .video))
        case .microphone:
            switch AVAudioApplication.shared.recordPermission {
            case .granted: return .granted
            case .denied: return .denied
            default: return .notDetermined
            }
        case .photos: return map(PHPhotoLibrary.authorizationStatus(for: .readWrite))
        case .photosAddOnly: return map(PHPhotoLibrary.authorizationStatus(for: .addOnly))
        case .contacts: return map(CNContactStore.authorizationStatus(for: .contacts))
        case .calendars: return map(EKEventStore.authorizationStatus(for: .event))
        case .reminders: return map(EKEventStore.authorizationStatus(for: .reminder))
        case .music: return map(MPMediaLibrary.authorizationStatus())
        case .bluetooth: return map(CBManager.authorization)
        case .notifications:
            let s = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            switch s {
            case .authorized, .provisional, .ephemeral: return .granted
            case .denied: return .denied
            default: return .notDetermined
            }
        case .localNetwork: return LocalNetworkMemory.last ?? .unknown
        case .pasteboard: return .unknown
        case .backgroundRefresh:
            switch UIApplication.shared.backgroundRefreshStatus {
            case .available: return .granted
            case .denied: return .denied
            case .restricted: return .restricted
            @unknown default: return .unknown
            }
        case .files: return .granted
        case .backgroundModes: return .granted
        default: return .notApplicable
        }
    }

    public static func statusAll() async -> [PermissionID: PermissionStatus] {
        var out: [PermissionID: PermissionStatus] = [:]
        for item in PermissionInventory.items { out[item.id] = await status(item.id) }
        return out
    }

    // MARK: Request

    /// Asks for one item and waits for the answer. An item that was decided before shows no dialog.
    public static func request(_ id: PermissionID) async -> PermissionResult {
        let item = PermissionInventory.item(id)
        let before = await status(id)

        if item.necessity == .notNeeded {
            return PermissionResult(id: id, outcome: .notNeeded, status: before, detail: "not used by the app")
        }
        if before == .missingFromPlist {
            return PermissionResult(id: id, outcome: .failed, status: before,
                                    detail: "Info.plist lacks \(missingKeys(item).joined(separator: ", "))")
        }
        switch item.mechanism {
        case .promptOnUse:
            return PermissionResult(id: id, outcome: .notRequestable, status: before,
                                    detail: "the system asks on first paste; change it in Settings")
        case .settingsToggle, .configuration, .entitlement:
            return PermissionResult(id: id, outcome: .notRequestable, status: before, detail: "nothing to ask")
        case .requestAPI, .triggerByUse:
            break
        }
        // a dialog that was answered once is never shown again; only Settings changes it
        if before == .granted || before == .limited {
            return PermissionResult(id: id, outcome: .alreadyGranted, status: before)
        }
        if before == .denied || before == .restricted {
            return PermissionResult(id: id, outcome: .alreadyDenied, status: before, detail: "change it in Settings")
        }
        // photos: read and write already covers add only
        if id == .photosAddOnly, PHPhotoLibrary.authorizationStatus(for: .readWrite).isGranted {
            return PermissionResult(id: id, outcome: .alreadyGranted, status: .granted)
        }

        await waitUntilActive()

        switch id {
        case .localNetwork:
            return await LocalNetworkProbe.run()
        case .bluetooth:
            return await BluetoothProbe.run()
        default:
            break
        }

        let granted: Bool
        switch id {
        case .camera:
            granted = await AVCaptureDevice.requestAccess(for: .video)
        case .microphone:
            granted = await withCheckedContinuation { c in
                AVAudioApplication.requestRecordPermission { c.resume(returning: $0) }
            }
        case .photos:
            granted = (await PHPhotoLibrary.requestAuthorization(for: .readWrite)).isGranted
        case .photosAddOnly:
            granted = (await PHPhotoLibrary.requestAuthorization(for: .addOnly)).isGranted
        case .contacts:
            granted = (try? await CNContactStore().requestAccess(for: .contacts)) ?? false
        case .calendars:
            granted = (try? await EKEventStore().requestFullAccessToEvents()) ?? false
        case .reminders:
            granted = (try? await EKEventStore().requestFullAccessToReminders()) ?? false
        case .music:
            granted = await withCheckedContinuation { c in
                MPMediaLibrary.requestAuthorization { c.resume(returning: $0 == .authorized) }
            }
        case .notifications:
            granted = (try? await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        default:
            return PermissionResult(id: id, outcome: .notRequestable, status: before)
        }
        let after = await status(id)
        let outcome: PermissionOutcome = after == .limited ? .limited : (granted ? .granted : .denied)
        return PermissionResult(id: id, outcome: outcome, status: after)
    }

    /// Asks for every required and optional item in `PermissionInventory.requestOrder`, one dialog at a time.
    /// Items that cannot be asked (paste, Settings toggles, configuration, entitlements, unused items) are in the
    /// report too, with the outcome that says why.
    public static func requestAll(progress: (@MainActor (PermissionProgress) -> Void)? = nil) async -> PermissionsReport {
        let order = PermissionInventory.requestOrder.filter { PermissionInventory.item($0).isRequestable }
        var results: [PermissionResult] = []
        for (i, id) in order.enumerated() {
            progress?(PermissionProgress(index: i + 1, total: order.count, id: id, stage: .willAsk))
            let r = await request(id)
            results.append(r)
            progress?(PermissionProgress(index: i + 1, total: order.count, id: id, stage: .finished(r)))
        }
        for item in PermissionInventory.items where !order.contains(item.id) {
            results.append(await request(item.id))
        }
        return PermissionsReport(results: results)
    }

    /// Opens the main Settings app through the private `App-Prefs:` scheme (sideloaded, so that is
    /// fine), else this app's page when iOS refuses it.
    @discardableResult
    public static func openSettings() async -> Bool {
        if let root = URL(string: "App-Prefs:"), await UIApplication.shared.open(root) { return true }
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return false }
        return await UIApplication.shared.open(url)
    }

    // MARK: Helpers

    private static func missingKeys(_ item: PermissionItem) -> [String] {
        let info = Bundle.main.infoDictionary ?? [:]
        var missing = item.plistKeys.filter { info[$0] == nil }
        let modes = (info["UIBackgroundModes"] as? [String]) ?? []
        missing += item.backgroundModes.filter { !modes.contains($0) }.map { "UIBackgroundModes/\($0)" }
        let services = (info["NSBonjourServices"] as? [String]) ?? []
        missing += item.bonjourServices.filter { !services.contains($0) }.map { "NSBonjourServices/\($0)" }
        return missing
    }

    private static func plistIsComplete(_ item: PermissionItem) -> Bool { missingKeys(item).isEmpty }

    /// System dialogs only show while the app is active; the previous dialog's dismissal takes a moment.
    private static func waitUntilActive(timeout: TimeInterval = 10) async {
        let deadline = Date().addingTimeInterval(timeout)
        while UIApplication.shared.applicationState != .active, Date() < deadline {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
    }

    private static func map(_ s: AVAuthorizationStatus) -> PermissionStatus {
        switch s {
        case .authorized: return .granted
        case .denied: return .denied
        case .restricted: return .restricted
        default: return .notDetermined
        }
    }

    private static func map(_ s: PHAuthorizationStatus) -> PermissionStatus {
        switch s {
        case .authorized: return .granted
        case .limited: return .limited
        case .denied: return .denied
        case .restricted: return .restricted
        default: return .notDetermined
        }
    }

    private static func map(_ s: CNAuthorizationStatus) -> PermissionStatus {
        // .limited (selected contacts) is iOS 18.0; the baseline is 17.0
        if #available(iOS 18.0, *), s == .limited { return .limited }
        switch s {
        case .authorized: return .granted
        case .denied: return .denied
        case .restricted: return .restricted
        default: return .notDetermined
        }
    }

    private static func map(_ s: EKAuthorizationStatus) -> PermissionStatus {
        switch s {
        case .fullAccess: return .granted
        case .writeOnly: return .limited
        case .denied: return .denied
        case .restricted: return .restricted
        default: return .notDetermined
        }
    }

    private static func map(_ s: MPMediaLibraryAuthorizationStatus) -> PermissionStatus {
        switch s {
        case .authorized: return .granted
        case .denied: return .denied
        case .restricted: return .restricted
        default: return .notDetermined
        }
    }

    private static func map(_ s: CBManagerAuthorization) -> PermissionStatus {
        switch s {
        case .allowedAlways: return .granted
        case .denied: return .denied
        case .restricted: return .restricted
        default: return .notDetermined
        }
    }
}

private extension PHAuthorizationStatus {
    var isGranted: Bool { self == .authorized || self == .limited }
}

// MARK: Local network

/// The system never says whether Local Network was allowed. Setup remembers what its probe saw.
enum LocalNetworkMemory {
    private static let key = "permissions.localNetwork.last"
    static var last: PermissionStatus? {
        get { UserDefaults.standard.string(forKey: key).flatMap(PermissionStatus.init(rawValue:)) }
        set { UserDefaults.standard.set(newValue?.rawValue, forKey: key) }
    }
}

/// Advertises and browses `_tetherly-link._tcp` for a moment. The first LAN use makes iOS show the dialog.
/// Allowed: the browser finds the probe's own service. Denied: the browser reports a DNS policy error
/// (kDNSServiceErr_PolicyDenied, -65570). The probe's instance name starts with `tetherly-ios`, so the PC
/// and the link probe both ignore it. Everything is cancelled when the answer arrives or the time is up.
@MainActor
enum LocalNetworkProbe {
    private static let policyDenied: Int32 = -65570

    static func run(timeout: TimeInterval = 60) async -> PermissionResult {
        let type = "_tetherly-link._tcp"
        let name = "tetherly-ios-perm-" + UUID().uuidString.prefix(6).lowercased()
        let queue = DispatchQueue(label: "com.tetherly.dev.permissions.localnetwork")
        let box = Box()

        let outcome: PermissionOutcome = await withCheckedContinuation { cont in
            box.onFinish = { outcome in cont.resume(returning: outcome) }

            let listener: NWListener
            do {
                listener = try NWListener(using: .tcp)
            } catch {
                box.finish(.failed); return
            }
            listener.service = NWListener.Service(name: name, type: type)
            listener.newConnectionHandler = { $0.cancel() }
            listener.stateUpdateHandler = { state in
                if case .waiting(let e) = state, case .dns(let code) = e, code == policyDenied { box.finish(.denied) }
                if case .failed = state { box.finish(.failed) }
            }
            let browser = NWBrowser(for: .bonjour(type: type, domain: nil), using: NWParameters())
            browser.stateUpdateHandler = { state in
                if case .waiting(let e) = state, case .dns(let code) = e, code == policyDenied { box.finish(.denied) }
                if case .failed = state { box.finish(.failed) }
            }
            browser.browseResultsChangedHandler = { results, _ in
                for r in results {
                    if case let .service(n, _, _, _) = r.endpoint, n == name { box.finish(.granted); return }
                }
            }
            box.cleanup = { listener.cancel(); browser.cancel() }
            listener.start(queue: queue)
            browser.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { box.finish(.timedOut) }
        }

        switch outcome {
        case .granted:
            LocalNetworkMemory.last = .granted
            return PermissionResult(id: .localNetwork, outcome: .granted, status: .granted)
        case .denied:
            LocalNetworkMemory.last = .denied
            return PermissionResult(id: .localNetwork, outcome: .denied, status: .denied, detail: "change it in Settings")
        case .timedOut:
            return PermissionResult(id: .localNetwork, outcome: .timedOut, status: .unknown, detail: "no answer yet")
        default:
            return PermissionResult(id: .localNetwork, outcome: .failed, status: .unknown, detail: "the probe could not start")
        }
    }

    /// Finishes once, from any queue, and tears the probe down.
    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        var onFinish: ((PermissionOutcome) -> Void)?
        var cleanup: (() -> Void)?

        func finish(_ outcome: PermissionOutcome) {
            lock.lock()
            if done { lock.unlock(); return }
            done = true
            let f = onFinish, c = cleanup
            lock.unlock()
            c?()
            f?(outcome)
        }
    }
}

// MARK: Bluetooth

/// Creates a central manager and waits until the system has an authorization answer.
/// The same "Bluetooth Always" permission covers the peripheral role (GATT server for link setup).
@MainActor
enum BluetoothProbe {
    static func run(timeout: TimeInterval = 60) async -> PermissionResult {
        let delegate = Delegate()
        let manager = CBCentralManager(delegate: delegate, queue: .main,
                                       options: [CBCentralManagerOptionShowPowerAlertKey: false])
        let finished: Bool = await withCheckedContinuation { cont in
            delegate.finish = { cont.resume(returning: $0) }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { delegate.complete(false) }
            // the answer may already be there
            if CBManager.authorization != .notDetermined { delegate.complete(true) }
        }
        manager.delegate = nil
        let auth = CBManager.authorization
        switch auth {
        case .allowedAlways:
            return PermissionResult(id: .bluetooth, outcome: .granted, status: .granted)
        case .denied:
            return PermissionResult(id: .bluetooth, outcome: .denied, status: .denied, detail: "change it in Settings")
        case .restricted:
            return PermissionResult(id: .bluetooth, outcome: .restricted, status: .restricted)
        default:
            return PermissionResult(id: .bluetooth, outcome: finished ? .failed : .timedOut, status: .notDetermined)
        }
    }

    private final class Delegate: NSObject, CBCentralManagerDelegate {
        var finish: ((Bool) -> Void)?
        private var done = false

        func complete(_ answered: Bool) {
            guard !done else { return }
            done = true
            finish?(answered)
        }

        func centralManagerDidUpdateState(_ central: CBCentralManager) {
            if CBManager.authorization != .notDetermined { complete(true) }
        }
    }
}
