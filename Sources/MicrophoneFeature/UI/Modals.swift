import Foundation
import L10n

/// Alert titles and messages; the text lives in en.json under microphone.modals.
enum Modals {
    static let resetSettings = "resetSettings"
    static let applyWhileStreaming = "applyWhileStreaming"
    static let settingsImported = "settingsImported"
    static let settingsImportFailed = "settingsImportFailed"
    static let deleteRecordings = "deleteRecordings"
    static let changeWhileStreaming = "changeWhileStreaming"

    static func title(_ key: String) -> String {
        switch key {
        case resetSettings: return L("microphone.modals.resetSettings.title")
        case applyWhileStreaming: return L("microphone.modals.applyWhileStreaming.title")
        case settingsImported: return L("microphone.modals.settingsImported.title")
        case settingsImportFailed: return L("microphone.modals.settingsImportFailed.title")
        case deleteRecordings: return L("microphone.modals.deleteRecordings.title")
        case changeWhileStreaming: return L("microphone.modals.changeWhileStreaming.title")
        default: return key
        }
    }

    static func message(_ key: String) -> String {
        switch key {
        case resetSettings: return L("microphone.modals.resetSettings.message")
        case applyWhileStreaming: return L("microphone.modals.applyWhileStreaming.message")
        case settingsImported: return L("microphone.modals.settingsImported.message")
        case settingsImportFailed: return L("microphone.modals.settingsImportFailed.message")
        case deleteRecordings: return L("microphone.modals.deleteRecordings.message")
        case changeWhileStreaming: return L("microphone.modals.changeWhileStreaming.message")
        default: return ""
        }
    }
}
