import Foundation
import L10n

/// Alert titles and messages; the text lives in en.json under camera.modals.
enum Modals {
    static let resetSettings = "resetSettings"
    static let applyWhileStreaming = "applyWhileStreaming"
    static let settingsImported = "settingsImported"
    static let settingsImportFailed = "settingsImportFailed"

    static func title(_ key: String) -> String {
        switch key {
        case resetSettings: return L("camera.modals.resetSettings.title")
        case applyWhileStreaming: return L("camera.modals.applyWhileStreaming.title")
        case settingsImported: return L("camera.modals.settingsImported.title")
        case settingsImportFailed: return L("camera.modals.settingsImportFailed.title")
        default: return key
        }
    }

    static func message(_ key: String) -> String {
        switch key {
        case resetSettings: return L("camera.modals.resetSettings.message")
        case applyWhileStreaming: return L("camera.modals.applyWhileStreaming.message")
        case settingsImported: return L("camera.modals.settingsImported.message")
        case settingsImportFailed: return L("camera.modals.settingsImportFailed.message")
        default: return ""
        }
    }
}
