import Foundation
import L10n

/// The clipboard setup sheet: the app's Get Clipboard and Set Clipboard actions, added to Control Center.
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

    /// get clipboard first, then set clipboard
    public static var controlCenterSteps: [String] {
        [
            L("shortcuts.controlCenter.step1"),
            L("shortcuts.controlCenter.step2"),
            L("shortcuts.controlCenter.step3"),
            L("shortcuts.controlCenter.step4", ["title": receive.title]),
            L("shortcuts.controlCenter.step5", ["title": send.title]),
        ]
    }
}
