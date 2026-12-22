#if APP_INTENTS
import Foundation
import UIKit
import ClipboardCore
import L10n

/// A failure Shortcuts shows as is.
public struct ClipboardIntentError: LocalizedError, CustomLocalizedStringResourceConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
    public var localizedStringResource: LocalizedStringResource { LocalizedStringResource(stringLiteral: message) }
}

/// What the app's Get Clipboard and Set Clipboard intents call. Same paths as the share extension's
/// full fidelity send: the data link and PasteboardBridge, never the local HTTP server.
@MainActor
public enum ClipboardIntentActions {
    public static var isForeground: Bool { UIApplication.shared.applicationState == .active }

    public static var isRunning: Bool { ClipboardModule.shared.isRunning }

    /// Every type of every pasteboard item. Empty when the clipboard is empty, and also when iOS keeps
    /// it from an app in the background.
    public static func readPasteboard() async -> [ClipItem] {
        await PasteboardBridge.read()
    }

    public static func send(_ items: [ClipItem], path: String) async throws {
        try await AppRuntime.shared.intentSend(items, path: path)
    }

    public static func receive() async throws -> (items: [ClipItem], mode: BridgeMode, started: Date) {
        try await AppRuntime.shared.intentReceive()
    }

    /// Writes the pasteboard. False when the change count did not move: iOS dropped the write.
    public static func write(_ items: [ClipItem]) -> Bool {
        let before = UIPasteboard.general.changeCount
        PasteboardBridge.write(items)
        return UIPasteboard.general.changeCount != before
    }

    public static func didWrite(_ items: [ClipItem], mode: BridgeMode, started: Date, path: String) async {
        await AppRuntime.shared.intentDidWrite(items, mode: mode, started: started, path: path)
    }

    public static func failed(send: Bool, _ message: String) async {
        await AppRuntime.shared.intentFailed(kind: send ? .send : .receive, message: message)
    }

    public static func log(_ message: String) { Log.info(message) }
}
#endif
