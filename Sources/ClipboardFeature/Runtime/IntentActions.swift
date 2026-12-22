#if APP_INTENTS
import Foundation
import UIKit
import UserNotifications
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
        PasteboardBridge.writeNow(items)
        return UIPasteboard.general.changeCount != before
    }

    /// A notification once the run is done: Control Center and the Action button show nothing else.
    public static func notify(sent: Bool, _ items: [ClipItem]) async {
        let title = L(sent ? "clipboard.intents.notice.sent" : "clipboard.intents.notice.received")
        await post(title: title, body: describe(items))
    }

    public static func notifyFailed(sent: Bool, _ message: String) async {
        let title = L(sent ? "clipboard.intents.notice.sendFailed" : "clipboard.intents.notice.receiveFailed")
        await post(title: title, body: message)
    }

    private static func post(title: String, body: String) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.threadIdentifier = "clipboard"
        // one notification per action: a new run replaces the last one
        let request = UNNotificationRequest(identifier: "clipboard.\(title)", content: content, trigger: nil)
        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            Log.error("intent notification failed: \((error as NSError).code)")
        }
    }

    static func describe(_ items: [ClipItem]) -> String {
        if items.count == 1, let rep = ItemMapping.bestNative(items[0]) {
            switch ItemMapping.kind(of: rep) {
            case .text, .html, .rtf: return L("clipboard.intents.notice.text")
            case .url: return L("clipboard.intents.notice.link")
            case .image: return L("clipboard.intents.notice.image")
            case .file: return rep.name ?? L("clipboard.intents.notice.file")
            }
        }
        return L("clipboard.intents.notice.items", ["count": String(items.count)])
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
