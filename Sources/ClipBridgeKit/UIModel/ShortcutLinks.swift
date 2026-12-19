import Foundation
import L10n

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

    public static var send: Entry {
        Entry(
            title: L("shortcuts.send.title"),
            summary: L("shortcuts.send.summary"),
            addButton: L("shortcuts.send.addButton"),
            glyph: "square.and.arrow.up",
            glyphName: L("shortcuts.send.glyphName"))
    }
    public static var receive: Entry {
        Entry(
            title: L("shortcuts.receive.title"),
            summary: L("shortcuts.receive.summary"),
            addButton: L("shortcuts.receive.addButton"),
            glyph: "square.and.arrow.down",
            glyphName: L("shortcuts.receive.glyphName"))
    }

    public static var intro: String { L("shortcuts.intro") }
    public static var linksNotSet: String { L("shortcuts.linksNotSet") }

    public static func controlCenterSteps(for entry: Entry) -> [String] {
        [
            L("shortcuts.controlCenter.step1"),
            L("shortcuts.controlCenter.step2"),
            L("shortcuts.controlCenter.step3"),
            L("shortcuts.controlCenter.step4", ["title": entry.title, "glyph": entry.glyphName]),
        ]
    }

    public static var pasteTitle: String { L("shortcuts.paste.title") }
    public static var pasteSummary: String { L("shortcuts.paste.summary") }
    public static var pasteSteps: [String] {
        [
            L("shortcuts.paste.step1"),
            L("shortcuts.paste.step2"),
            L("shortcuts.paste.step3"),
        ]
    }
    public static var pasteButton: String { L("shortcuts.paste.button") }

    /// The shortcuts check `heartbeat.txt` in this app's folder before each run. A folder picked for the old
    /// ClipBridge app is not this app's folder, so the check fails and every run starts the app first (about 2 s).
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
