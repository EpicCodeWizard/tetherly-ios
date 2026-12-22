import AppIntents
import L10n
import SwiftUI
import WidgetKit

// Control Center, Lock Screen and Action button controls. Built only in CI (TETHERLY_APP_INTENTS=1):
// the control's App Intents metadata comes from scripts/appintents-metadata.sh, like the app's.
// Titles are literals: the metadata step reads them at build time, not from en.json.

@main
struct TetherlyControls: WidgetBundle {
    var body: some Widget {
        if #available(iOS 18.0, *) {
            GetClipboardControl()
        }
    }
}

@available(iOS 18.0, *)
struct GetClipboardControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.tetherly.dev.controls.get-clipboard") {
            ControlWidgetButton(action: GetClipboardIntent()) {
                Label("Get Clipboard", systemImage: "square.and.arrow.down")
            }
        }
        .displayName("Get Clipboard")
        .description("Puts the PC clipboard on the iPhone.")
    }
}

/// The app's GetClipboardIntent (Sources/Tetherly/ClipboardIntents.swift), declared again here so the
/// control can name it. Same name, title and conformances: as an AudioPlaybackIntent iOS runs the
/// app's copy, in the app, so this perform only runs if that fails.
struct GetClipboardIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Get Clipboard"
    static var description = IntentDescription("Puts the PC clipboard on the iPhone.")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult {
        if ControlError.always { throw ControlError() }
        return .result()
    }
}

struct ControlError: LocalizedError {
    // a perform with only a throw can't name its result type
    static let always = true
    var errorDescription: String? { L("clipboard.intents.openOnce") }
}
