import Foundation
import L10n

/// The clipboard setup sheet: Get Clipboard as a Control Center control, Set Clipboard as a shortcut.
public enum ShortcutGuide {
    public struct Entry: Sendable, Equatable {
        public var title: String
        public var summary: String
        public var glyph: String
    }

    /// Set Clipboard: iPhone to PC.
    public static var send: Entry {
        Entry(title: L("shortcuts.send.title"), summary: L("shortcuts.send.summary"), glyph: "square.and.arrow.up")
    }
    /// Get Clipboard: PC to iPhone.
    public static var receive: Entry {
        Entry(title: L("shortcuts.receive.title"), summary: L("shortcuts.receive.summary"), glyph: "square.and.arrow.down")
    }

    public static var intro: String { L("shortcuts.intro") }
    public static var setupButton: String { L("shortcuts.setup.button") }
    public static var setupTitle: String { L("shortcuts.setup.title") }

    public static var controlCenterTitle: String { L("shortcuts.addToControlCenter") }
    public static var controlCenterFooter: String { L("shortcuts.controlCenter.footer") }
    /// adds the app's Get Clipboard control (Sources/Controls)
    public static var controlCenterSteps: [String] {
        [
            L("shortcuts.controlCenter.step1"),
            L("shortcuts.controlCenter.step2"),
            L("shortcuts.controlCenter.step3", ["title": receive.title]),
        ]
    }

    public static var sendShortcutTitle: String { L("shortcuts.sendShortcut.title") }
    public static var sendShortcutFooter: String { L("shortcuts.sendShortcut.footer") }
    /// Shortcuts' own Get Clipboard, then the app's Set Clipboard: only Shortcuts can read the
    /// clipboard in the background
    public static var sendShortcutSteps: [String] {
        let name = L("shortcuts.sendShortcut.name")
        return [
            L("shortcuts.sendShortcut.step1"),
            L("shortcuts.sendShortcut.step2"),
            L("shortcuts.sendShortcut.step3", ["title": send.title]),
            L("shortcuts.sendShortcut.step4", ["name": name]),
            L("shortcuts.sendShortcut.step5", ["name": name]),
        ]
    }
}
