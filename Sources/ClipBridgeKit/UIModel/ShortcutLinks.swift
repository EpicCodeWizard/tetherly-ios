import Foundation

/// iCloud links for the two universal shortcuts. Nil means not set yet.
public struct ShortcutLinks: Sendable, Equatable, Codable {
    public var sendURL: URL?
    public var receiveURL: URL?

    public init(sendURL: URL? = nil, receiveURL: URL? = nil) {
        self.sendURL = sendURL; self.receiveURL = receiveURL
    }

    public var hasAny: Bool { sendURL != nil || receiveURL != nil }

    /// Decodes `{"sendURL":"...","receiveURL":"..."}`. Only https links are kept; returns nil if none is usable.
    public static func decode(_ data: Data) -> ShortcutLinks? {
        struct Wire: Decodable { var sendURL: String?; var receiveURL: String? }
        guard let wire = try? JSONDecoder().decode(Wire.self, from: data) else { return nil }
        let links = ShortcutLinks(sendURL: httpsURL(wire.sendURL), receiveURL: httpsURL(wire.receiveURL))
        return links.hasAny ? links : nil
    }

    public func encoded() -> Data {
        let wire = ["sendURL": sendURL?.absoluteString ?? "", "receiveURL": receiveURL?.absoluteString ?? ""]
        return (try? JSONSerialization.data(withJSONObject: wire, options: [.sortedKeys])) ?? Data()
    }

    public static func resolve(remote: ShortcutLinks?, cached: ShortcutLinks?, bundled: ShortcutLinks) -> ShortcutLinks {
        if let remote, remote.hasAny { return remote }
        if let cached, cached.hasAny { return cached }
        return bundled
    }

    static func httpsURL(_ string: String?) -> URL? {
        guard let string = string?.trimmingCharacters(in: .whitespacesAndNewlines), !string.isEmpty,
              let url = URL(string: string), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }
}

/// Where the shortcut links come from. The remote JSON lets the links change without an app update.
public enum ShortcutLinksConfig {
    // TODO: set to the https URL of the links JSON, for example a raw file in the repo.
    /// URL of `{"sendURL":"...","receiveURL":"..."}`. Empty means no remote fetch.
    public static let remoteURL = ""
    public static let bundled = ShortcutLinks()
    public static let cacheKey = "shortcutLinks.cache.v1"
    /// Fetch timeout in seconds.
    public static let timeout: TimeInterval = 8

    public static var remoteEndpoint: URL? { ShortcutLinks.httpsURL(remoteURL) }
}

public enum ShortcutGuide {
    public struct Entry: Sendable, Equatable {
        public var title: String
        public var summary: String
        public var addButton: String
        public var glyph: String
        public var glyphName: String
    }

    public static let send = Entry(
        title: "Universal Send",
        summary: "Sends your iPhone clipboard to the PC.",
        addButton: "Add Send shortcut",
        glyph: "square.and.arrow.up",
        glyphName: "share")
    public static let receive = Entry(
        title: "Universal Receive",
        summary: "Copies the PC clipboard to your iPhone.",
        addButton: "Add Receive shortcut",
        glyph: "square.and.arrow.down",
        glyphName: "download")

    public static let intro = "Two shortcuts do the work. They talk to this app on your phone, so they work for anyone and hold no personal data."
    public static let linksNotSet = "Links not set yet"

    public static func controlCenterSteps(for entry: Entry) -> [String] {
        [
            "Swipe down from the top right corner to open Control Center.",
            "Touch and hold an empty area, then tap Edit Control Center.",
            "Tap Add a Control, then tap Shortcuts.",
            "Pick \(entry.title) and choose the \(entry.glyphName) glyph.",
        ]
    }

    public static let pasteTitle = "Paste from other apps"
    public static let pasteSummary = "Full fidelity sends read the clipboard in the app. Allow it once so iOS stops asking."
    public static let pasteSteps = [
        "Open Settings and tap ClipBridge.",
        "Tap Paste from Other Apps.",
        "Choose Allow.",
    ]
    public static let pasteButton = "Open ClipBridge settings"

    /// The shortcuts check `heartbeat.txt` in this app's folder before each run. A folder picked for the old
    /// ClipBridge app is not this app's folder, so the check fails and every run starts the app first (about 2 s).
    public static let fasterTitle = "Start faster"
    public static let fasterSummary = "If every run opens Tetherly first, the shortcut checks an old folder. Pick this app's folder once."
    public static let fasterSteps = [
        "Open the Shortcuts app, touch and hold Universal Send, then tap Edit.",
        "Find the Get File action that reads heartbeat.txt.",
        "Tap its folder and pick On My iPhone, then Tetherly.",
        "Keep the path heartbeat.txt and Error If Not Found off, then tap Done.",
        "Do the same in Universal Receive.",
    ]
    public static let heartbeatCurrent = "Heartbeat file is current."
    public static let heartbeatMissing = "Heartbeat file is missing. Turn Clipboard on."
}

public enum SettingsText {
    public static let fullFidelityTitle = "Full fidelity"
    public static func fullFidelity(_ value: AppSettings.FullFidelity) -> (label: String, detail: String) {
        switch value {
        case .auto: return ("Auto", "Sends what the shortcut passes. Fast and stays in the background.")
        case .always: return ("Always", "Opens ClipBridge to read every format. Slower but lossless.")
        }
    }

    public static let keepWindowsFormatsTitle = "Keep Windows formats"
    public static func keepWindowsFormats(_ value: AppSettings.KeepWindowsFormats) -> (label: String, detail: String) {
        switch value {
        case .auto: return ("Auto", "Pastes the best iPhone format. Windows only formats are dropped.")
        case .always: return ("Always", "Opens ClipBridge to keep Windows formats for pasting back on a PC.")
        }
    }
}
