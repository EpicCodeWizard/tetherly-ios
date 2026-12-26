import Foundation
import L10n

/// The iCloud links of the two shortcuts, from `https://tetherly.tools/shortcuts.json`
/// (`{"set": "...", "get": "..."}`), so they can change without an app update.
public struct ShortcutLinks: Sendable, Equatable {
    /// iPhone to PC, key "set"
    public var sendURL: URL?
    /// PC to iPhone, key "get"
    public var receiveURL: URL?

    public init(sendURL: URL? = nil, receiveURL: URL? = nil) {
        self.sendURL = sendURL
        self.receiveURL = receiveURL
    }

    public var hasAny: Bool { sendURL != nil || receiveURL != nil }

    public func url(for key: ShortcutGuide.Key) -> URL? { key == .set ? sendURL : receiveURL }

    /// Only https links are kept; nil when neither is usable.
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

/// The clipboard setup sheet: install both shortcuts from their links, add them to Control Center, and point
/// Send Clipboard's heartbeat check at this app's folder.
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

    /// Send Clipboard: iPhone to PC.
    public static var send: Entry {
        Entry(title: L("shortcuts.send.title"), summary: L("shortcuts.send.summary"),
              addButton: L("shortcuts.send.addButton"), glyph: "square.and.arrow.up", key: .set)
    }
    /// Get Clipboard: PC to iPhone.
    public static var receive: Entry {
        Entry(title: L("shortcuts.receive.title"), summary: L("shortcuts.receive.summary"),
              addButton: L("shortcuts.receive.addButton"), glyph: "square.and.arrow.down", key: .get)
    }

    public static var intro: String { L("shortcuts.intro") }
    public static var setupButton: String { L("shortcuts.setup.button") }
    public static var setupTitle: String { L("shortcuts.setup.title") }
    public static var installTitle: String { L("shortcuts.setup.installTitle") }
    public static var installFooter: String { L("shortcuts.setup.installFooter") }
    public static var linksFailed: String { L("shortcuts.setup.linksFailed") }
    public static var retry: String { L("shortcuts.setup.retry") }

    public static var controlCenterTitle: String { L("shortcuts.addToControlCenter") }
    public static var controlCenterFooter: String { L("shortcuts.controlCenter.footer") }

    /// iOS's own Shortcut control: open the editor, then pick each installed shortcut.
    public static var controlCenterOpenSteps: [String] {
        [L("shortcuts.controlCenter.step1"), L("shortcuts.controlCenter.step2"), L("shortcuts.controlCenter.step3")]
    }

    public static func controlCenterPick(for entry: Entry) -> String {
        L("shortcuts.controlCenter.step4", ["title": entry.title])
    }

    public static func controlCenterSteps(for entry: Entry) -> [String] {
        controlCenterOpenSteps + [controlCenterPick(for: entry)]
    }

    /// Send Clipboard reads `heartbeat.txt` with Get File before each run and opens the app first when it
    /// is missing or stale. A shortcut made for the old clipboard app points at that app's folder, so the
    /// check always fails and every run starts the app (about 2 s) until the folder is picked again.
    public static var folderTitle: String { L("shortcuts.folder.title") }
    public static var folderSummary: String { L("shortcuts.folder.summary") }
    public static var folderSteps: [String] {
        [L("shortcuts.folder.step1"), L("shortcuts.folder.step2"), L("shortcuts.folder.step3"), L("shortcuts.folder.step4")]
    }
    public static var heartbeatCurrent: String { L("shortcuts.heartbeat.current") }
    public static var heartbeatMissing: String { L("shortcuts.heartbeat.missing") }
}
