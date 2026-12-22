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

    /// Adds Get Clipboard, then Set Clipboard.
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
