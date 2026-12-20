import Foundation
import L10n

/// The iCloud links of the two shortcuts, from `https://tetherly.tools/shortcuts.json`
/// (`{"set": "...", "get": "..."}`), so they can change without an app update.
public struct ShortcutLinks: Sendable, Equatable, Codable {
    /// iPhone to PC (the share icon), key "set"
    public var sendURL: URL?
    /// PC to iPhone (the download icon), key "get"
    public var receiveURL: URL?

    public init(sendURL: URL? = nil, receiveURL: URL? = nil) {
        self.sendURL = sendURL
        self.receiveURL = receiveURL
    }

    public var hasAny: Bool { sendURL != nil || receiveURL != nil }

    public func url(for key: ShortcutGuide.Key) -> URL? { key == .set ? sendURL : receiveURL }

    /// Decodes the JSON. Only https links are kept; nil when neither is usable.
    public static func decode(_ data: Data) -> ShortcutLinks? {
        guard let wire = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let links = ShortcutLinks(sendURL: httpsURL(wire[ShortcutGuide.Key.set.rawValue] as? String),
                                  receiveURL: httpsURL(wire[ShortcutGuide.Key.get.rawValue] as? String))
        return links.hasAny ? links : nil
    }

    public func encoded() -> Data {
        let wire = [ShortcutGuide.Key.set.rawValue: sendURL?.absoluteString ?? "",
                    ShortcutGuide.Key.get.rawValue: receiveURL?.absoluteString ?? ""]
        return (try? JSONSerialization.data(withJSONObject: wire, options: [.sortedKeys])) ?? Data()
    }

    static func httpsURL(_ string: String?) -> URL? {
        guard let string = string?.trimmingCharacters(in: .whitespacesAndNewlines), !string.isEmpty,
              let url = URL(string: string), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }
}

public enum ShortcutLinksConfig {
    public static let remoteURL = URL(string: "https://tetherly.tools/shortcuts.json")!
    public static let cacheKey = "shortcutLinks.cache.v2"
    /// Fetch timeout in seconds.
    public static let timeout: TimeInterval = 8
}

public enum ShortcutGuide {
    public struct Entry: Sendable, Equatable {
        public var title: String
        public var summary: String
        public var addButton: String
        public var glyph: String
        public var key: Key
    }

    /// The key of each shortcut in shortcuts.json.
    public enum Key: String, Sendable { case set, get }

    public static var send: Entry {
        Entry(
            title: L("shortcuts.send.title"),
            summary: L("shortcuts.send.summary"),
            addButton: L("shortcuts.send.addButton"),
            glyph: "square.and.arrow.up",
            key: .set)
    }
    public static var receive: Entry {
        Entry(
            title: L("shortcuts.receive.title"),
            summary: L("shortcuts.receive.summary"),
            addButton: L("shortcuts.receive.addButton"),
            glyph: "square.and.arrow.down",
            key: .get)
    }

    public static var intro: String { L("shortcuts.intro") }
    public static var setupButton: String { L("shortcuts.setup.button") }
    public static var setupTitle: String { L("shortcuts.setup.title") }
    public static var installTitle: String { L("shortcuts.setup.installTitle") }
    public static var installFooter: String { L("shortcuts.setup.installFooter") }
    public static var controlCenterTitle: String { L("shortcuts.addToControlCenter") }
    public static var linksLoading: String { L("shortcuts.setup.linksLoading") }
    public static var linksFailed: String { L("shortcuts.setup.linksFailed") }
    public static var retry: String { L("shortcuts.setup.retry") }

    /// The steps that open the Control Center editor, before picking each shortcut.
    public static var controlCenterOpenSteps: [String] {
        [L("shortcuts.controlCenter.step1"), L("shortcuts.controlCenter.step2"), L("shortcuts.controlCenter.step3")]
    }

    /// The last step for one shortcut: which one to pick. Its icon comes with the shortcut.
    public static func controlCenterPick(for entry: Entry) -> String {
        L("shortcuts.controlCenter.step4", ["title": entry.title])
    }

    public static func controlCenterSteps(for entry: Entry) -> [String] {
        controlCenterOpenSteps + [controlCenterPick(for: entry)]
    }

    /// The shortcuts check `heartbeat.txt` in this app's folder before each run. A folder picked for the old
    /// clipboard app is not this app's folder, so the check fails and every run starts the app first (about 2 s).
    public static var fasterTitle: String { L("shortcuts.faster.title") }
    public static var fasterSummary: String { L("shortcuts.faster.summary") }
    public static var fasterSteps: [String] {
        [
            L("shortcuts.faster.step1"),
            L("shortcuts.faster.step2"),
            L("shortcuts.faster.step3"),
            L("shortcuts.faster.step4"),
            L("shortcuts.faster.step5"),
        ]
    }
    public static var heartbeatCurrent: String { L("shortcuts.heartbeat.current") }
    public static var heartbeatMissing: String { L("shortcuts.heartbeat.missing") }
}

public enum SettingsText {
    public static var fullFidelityTitle: String { L("clipboard.settings.fullFidelity.title") }
    public static func fullFidelity(_ value: AppSettings.FullFidelity) -> (label: String, detail: String) {
        switch value {
        case .auto: return (L("clipboard.settings.fullFidelity.autoLabel"), L("clipboard.settings.fullFidelity.autoDetail"))
        case .always: return (L("clipboard.settings.fullFidelity.alwaysLabel"), L("clipboard.settings.fullFidelity.alwaysDetail"))
        }
    }

    public static var keepWindowsFormatsTitle: String { L("clipboard.settings.keepWindowsFormats.title") }
    public static func keepWindowsFormats(_ value: AppSettings.KeepWindowsFormats) -> (label: String, detail: String) {
        switch value {
        case .auto: return (L("clipboard.settings.keepWindowsFormats.autoLabel"), L("clipboard.settings.keepWindowsFormats.autoDetail"))
        case .always: return (L("clipboard.settings.keepWindowsFormats.alwaysLabel"), L("clipboard.settings.keepWindowsFormats.alwaysDetail"))
        }
    }
}
