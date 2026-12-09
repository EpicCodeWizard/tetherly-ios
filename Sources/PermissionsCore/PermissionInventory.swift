import Foundation

/// The whole inventory. Static data; the platform code is in the `Permissions` target.
///
/// Source of truth for what Info.plist must contain (a host test checks `Info.plist` against it) and for
/// the table in `app/docs/setup-architecture.md`. Minimum iOS versions come from Apple's documentation.
public enum PermissionInventory {
    /// Every Bonjour type the app browses or advertises. Must equal `NSBonjourServices` in Info.plist.
    public static let bonjourServices: [String] = [
        "_smb._tcp", "_afpovertcp._tcp", "_webdav._tcp", "_ftp._tcp", "_nfs._tcp",
        "_tetherbench._tcp", "_tetherly-link._tcp", "_tetherly-link._udp",
    ]

    /// UIBackgroundModes in Info.plist.
    public static let backgroundModes: [String] = ["audio", "voip", "processing", "bluetooth-peripheral"]

    /// The order `requestAll` asks in: the cable features first (camera, microphone), then the network, then
    /// Bluetooth, then the library permissions from the most to the least used, notifications last.
    public static let requestOrder: [PermissionID] = [
        .camera, .microphone, .localNetwork, .bluetooth,
        .photos, .photosAddOnly, .contacts, .calendars, .reminders, .music, .notifications,
    ]

    public static func item(_ id: PermissionID) -> PermissionItem {
        items.first { $0.id == id }!
    }

    private static func make(
        _ id: PermissionID, _ title: String, _ necessity: PermissionNecessity, _ mechanism: PermissionMechanism,
        keys: [String] = [], modes: [String] = [], bonjour: [String] = [],
        api: String, min: String, feature: String,
        freeTeam: Bool = true, entitlement: String? = nil, fallback: String, notes: String = ""
    ) -> PermissionItem {
        PermissionItem(id: id, title: title, necessity: necessity, mechanism: mechanism, plistKeys: keys,
                       backgroundModes: modes, bonjourServices: bonjour, api: api, minIOS: min, feature: feature,
                       freeTeam: freeTeam, entitlement: entitlement, fallback: fallback, notes: notes)
    }

    public static let items: [PermissionItem] = [
        make(.camera, "Camera", .required, .requestAPI,
             keys: ["NSCameraUsageDescription"],
             api: "AVCaptureDevice.requestAccess(for: .video)", min: "7.0",
             feature: "Camera (stream to the PC); Clipboard pairing QR scanner",
             fallback: "Camera cannot start; the QR scanner offers pasting the pairing link instead",
             notes: "Background streaming needs the voip mode and the iOS 18 SDK link (COMPATIBILITY.md)."),
        make(.microphone, "Microphone", .required, .requestAPI,
             keys: ["NSMicrophoneUsageDescription"],
             api: "AVAudioApplication.requestRecordPermission", min: "17.0",
             feature: "Microphone (send audio to the PC)",
             fallback: "Microphone cannot start",
             notes: "AVAudioSession.requestRecordPermission (7.0) is deprecated from iOS 17."),
        make(.photos, "Photos (read and write)", .optional, .requestAPI,
             keys: ["NSPhotoLibraryUsageDescription"],
             api: "PHPhotoLibrary.requestAuthorization(for: .readWrite)", min: "14.0",
             feature: "Files: Photos library as files, preview, export, delete; Photos: browse, download and upload from the PC",
             fallback: "Files hides the Photos library and shows a banner with a Settings link",
             notes: "Limited access (selected photos) is a granted state; PHPhotoLibrary.presentLimitedLibraryPicker changes it."),
        make(.photosAddOnly, "Photos (add only)", .optional, .requestAPI,
             keys: ["NSPhotoLibraryAddUsageDescription"],
             api: "PHPhotoLibrary.requestAuthorization(for: .addOnly)", min: "14.0",
             feature: "Files: save received files into the photo library; Photos: uploads from the PC",
             fallback: "Received photos and videos stay in the Documents folder of the app",
             notes: "Already satisfied when read and write was granted."),
        make(.contacts, "Contacts", .optional, .requestAPI,
             keys: ["NSContactsUsageDescription"],
             api: "CNContactStore.requestAccess(for: .contacts)", min: "9.0",
             feature: "Files: contacts as vCard files; Contacts: the PC's searchable copy and caller names",
             fallback: "Files hides Contacts; the PC keeps its last copy and shows the access hint",
             notes: "CNAuthorizationStatus.limited exists from iOS 18.0 and is read behind #available."),
        make(.calendars, "Calendars", .optional, .requestAPI,
             keys: ["NSCalendarsFullAccessUsageDescription"],
             api: "EKEventStore.requestFullAccessToEvents", min: "17.0",
             feature: "Files: calendars as iCalendar files",
             fallback: "Files hides Calendars",
             notes: "NSCalendarsUsageDescription (the pre iOS 17 key) stays in Info.plist; the baseline ignores it."),
        make(.reminders, "Reminders", .optional, .requestAPI,
             keys: ["NSRemindersFullAccessUsageDescription"],
             api: "EKEventStore.requestFullAccessToReminders", min: "17.0",
             feature: "Files: reminder lists as iCalendar files",
             fallback: "Files hides Reminders",
             notes: "NSRemindersUsageDescription (the pre iOS 17 key) stays in Info.plist; the baseline ignores it."),
        make(.music, "Media library", .optional, .requestAPI,
             keys: ["NSAppleMusicUsageDescription"],
             api: "MPMediaLibrary.requestAuthorization", min: "9.3",
             feature: "Files: music library as files",
             fallback: "Files hides Music"),
        make(.localNetwork, "Local network", .required, .triggerByUse,
             keys: ["NSLocalNetworkUsageDescription", "NSBonjourServices"],
             bonjour: bonjourServices,
             api: "First NWBrowser, NWListener service or LAN connection (no request API, no status API)", min: "14.0",
             feature: "Clipboard over Wi-Fi, wireless Files, speed test, link probe, file server discovery",
             fallback: "Every Wi-Fi path fails; the cable (loopback over usbmux) still works",
             notes: "Loopback (127.0.0.1) never prompts, so the cable features and the share extension do not need it. Setup triggers it with a short advertise and browse of _tetherly-link._tcp."),
        make(.bluetooth, "Bluetooth", .required, .triggerByUse,
             keys: ["NSBluetoothAlwaysUsageDescription"], modes: ["bluetooth-peripheral"],
             api: "CBCentralManager or CBPeripheralManager creation; CBManager.authorization reads it", min: "13.1",
             feature: "Link setup over Bluetooth: BLE GATT peripheral, service 8B1F5A00-6C2D-4E37-9A41-7D5E0C3B2F10 (LinkProbe)",
             fallback: "Link setup over Bluetooth is unavailable; the cable and Wi-Fi paths still work",
             notes: "NSBluetoothAlwaysUsageDescription is the only key on iOS 13 and later; NSBluetoothPeripheralUsageDescription is the pre iOS 13 key. CBManager.authorization (class property) is iOS 13.1."),
        make(.notifications, "Notifications", .optional, .requestAPI,
             api: "UNUserNotificationCenter.requestAuthorization(options:)", min: "10.0",
             feature: "Planned: alerts for the PC link and phone notification mirroring (no code asks today)",
             fallback: "No alerts; the in-app status lines still update",
             notes: "No Info.plist key. Local notifications need no entitlement; remote push needs aps-environment (pushEntitlement)."),
        make(.pasteboard, "Paste from other apps", .optional, .promptOnUse,
             api: "UIPasteboard.general reads (string, itemProviders, data) while another app owns the content", min: "16.0",
             feature: "Clipboard: send the phone's clipboard to the PC",
             fallback: "Use PasteButton (16.0, no prompt) or UIPasteboard.detectPatterns(for:) (14.0, no prompt, no content), or send from the share extension",
             notes: "The alert (Allow Paste) cannot be requested. Settings > Tetherly > Paste from Other Apps holds Ask, Deny, Allow once the app has read it. Setup does not trigger it."),
        make(.files, "Files and documents", .required, .configuration,
             keys: ["UIFileSharingEnabled", "LSSupportsOpeningDocumentsInPlace", "CFBundleDocumentTypes"],
             api: "UIDocumentPickerViewController and SwiftUI fileImporter grant access per picked item", min: "14.0",
             feature: "Files locations, Open in and share sheet, Documents shown in the Files app",
             fallback: "none needed; no permission dialog exists for the picker",
             notes: "Security scoped bookmarks keep picked locations."),
        make(.backgroundModes, "Background modes", .required, .configuration,
             keys: ["UIBackgroundModes", "BGTaskSchedulerPermittedIdentifiers"], modes: backgroundModes,
             api: "Info.plist only", min: "4.0 (processing: 13.0)",
             feature: "audio: keep-alive, PiP, microphone; voip: background camera; processing: Files scan; bluetooth-peripheral: BLE link setup",
             fallback: "Features stop when the app is not in front",
             notes: "voip is only used to unlock multitasking camera access (iOS 18 SDK link); there is no CallKit or PushKit. No entitlement is involved."),
        make(.backgroundRefresh, "Background app refresh", .optional, .settingsToggle,
             api: "UIApplication.backgroundRefreshStatus", min: "7.0",
             feature: "Files: BGProcessingTask scan",
             fallback: "The scan runs only while the app is open"),
        make(.liveActivities, "Live Activities", .notNeeded, .settingsToggle,
             api: "ActivityAuthorizationInfo().areActivitiesEnabled", min: "16.1",
             feature: "none (needs a widget extension target, which the package does not have)",
             fallback: "none",
             notes: "If added: NSSupportsLiveActivities = true in Info.plist and a widget extension in xtool.yml."),
        make(.location, "Location", .notNeeded, .requestAPI,
             api: "CLLocationManager.requestWhenInUseAuthorization (key NSLocationWhenInUseUsageDescription)", min: "8.0",
             feature: "none. Only reading the Wi-Fi name would need it, together with the Wi-Fi info entitlement",
             fallback: "The link probe identifies the network by subnet, not SSID",
             notes: "Do not add NSLocationWhenInUseUsageDescription until something needs it."),
        make(.motion, "Motion", .notNeeded, .requestAPI,
             api: "CMMotionActivityManager (key NSMotionUsageDescription)", min: "7.0",
             feature: "none", fallback: "none"),
        make(.speech, "Speech recognition", .notNeeded, .requestAPI,
             api: "SFSpeechRecognizer.requestAuthorization (key NSSpeechRecognitionUsageDescription)", min: "10.0",
             feature: "none", fallback: "none"),
        make(.faceID, "Face ID", .notNeeded, .requestAPI,
             api: "LAContext.evaluatePolicy (key NSFaceIDUsageDescription)", min: "11.0",
             feature: "none (pairing secrets use the Keychain without biometrics)", fallback: "none"),
        make(.tracking, "App Tracking Transparency", .notNeeded, .requestAPI,
             api: "ATTrackingManager.requestTrackingAuthorization (key NSUserTrackingUsageDescription)", min: "14.0",
             feature: "none; the app has no ads, analytics or tracking", fallback: "none"),
        make(.multicastEntitlement, "Multicast networking entitlement", .notNeeded, .entitlement,
             api: "com.apple.developer.networking.multicast (needs Apple approval)", min: "14.0",
             feature: "Link probe: broadcast, directed broadcast, multicast, LLMNR, SSDP, WS-Discovery methods",
             freeTeam: false, entitlement: "com.apple.developer.networking.multicast",
             fallback: "Those methods report 'not available: needs entitlement'; unicast, Bonjour and the other methods still work"),
        make(.wifiInfoEntitlement, "Wi-Fi information entitlement", .notNeeded, .entitlement,
             api: "com.apple.developer.networking.wifi-info with NEHotspotNetwork.fetchCurrent (14.0) or CNCopyCurrentNetworkInfo", min: "12.0",
             feature: "Reading the Wi-Fi name (SSID); not used",
             freeTeam: false, entitlement: "com.apple.developer.networking.wifi-info",
             fallback: "The subnet and local address identify the network"),
        make(.pushEntitlement, "Push notifications entitlement", .notNeeded, .entitlement,
             api: "aps-environment (Apple Developer Program)", min: "10.0",
             feature: "Remote push; not used",
             freeTeam: false, entitlement: "aps-environment",
             fallback: "Local notifications only; the PC reaches the phone over USB or Wi-Fi"),
    ]
}
