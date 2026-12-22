#if APP_INTENTS
import AppIntents
import ClipboardCore
import ClipboardFeature
import DataLink
import Foundation
import L10n
import UIKit

// App Intents need Xcode's metadata step (Metadata.appintents in the app), so they build only in CI:
// TETHERLY_APP_INTENTS=1 in Package.swift, scripts/appintents-metadata.sh after the xtool build.
// Titles and phrases are literals: the metadata step reads them at build time, not from en.json.

/// Set Clipboard: the iPhone clipboard to the PC, in the background.
struct SetClipboardIntent: AppIntent, ForegroundContinuableIntent {
    static var title: LocalizedStringResource = "Set Clipboard"
    static var description = IntentDescription("Sends the iPhone clipboard to the PC. Give it content to send that instead.")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "Content", description: "What to send. Empty sends the iPhone clipboard.")
    var content: IntentFile?

    static var parameterSummary: some ParameterSummary {
        Summary("Send \(\.$content) to the PC")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        do {
            let items = try await run()
            await ClipboardIntentActions.notify(sent: true, items)
        } catch {
            await ClipboardIntentActions.notifyFailed(sent: true, error.localizedDescription)
            throw error
        }
        return .result()
    }

    /// What was sent.
    @MainActor
    private func run() async throws -> [ClipItem] {
        try await IntentLaunch.ready()
        if let content {
            guard let item = ItemMapping.item(uti: content.type?.identifier ?? UTI.data,
                                              filename: content.filename, data: content.data) else {
                throw await Self.empty()
            }
            try await ClipboardIntentActions.send([item], path: "content parameter")
            return [item]
        }
        let items = await ClipboardIntentActions.readPasteboard()
        let foreground = ClipboardIntentActions.isForeground
        if !items.isEmpty {
            try await ClipboardIntentActions.send(items, path: foreground ? "pasteboard, foreground" : "pasteboard, background")
            return items
        }
        guard !foreground else { throw await Self.empty() }
        // iOS keeps the pasteboard from apps in the background
        ClipboardIntentActions.log("set clipboard: nothing readable in the background, continuing in the foreground")
        return try await requestToContinueInForeground {
            let items = await ClipboardIntentActions.readPasteboard()
            guard !items.isEmpty else { throw await Self.empty() }
            try await ClipboardIntentActions.send(items, path: "pasteboard, continued in foreground")
            return items
        }
    }

    @MainActor
    private static func empty() async -> ClipboardIntentError {
        let message = L("clipboard.runtime.clipboardEmpty")
        await ClipboardIntentActions.failed(send: true, message)
        return ClipboardIntentError(message)
    }
}

/// Get Clipboard: the PC clipboard onto the iPhone, in the background.
/// AudioPlaybackIntent makes iOS run it in the app, also from the Control Center control
/// (Sources/Controls), whose own copy of this type would otherwise run in the extension.
struct GetClipboardIntent: AudioPlaybackIntent, ForegroundContinuableIntent {
    static var title: LocalizedStringResource = "Get Clipboard"
    static var description = IntentDescription("Puts the PC clipboard on the iPhone.")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        do {
            let items = try await run()
            await ClipboardIntentActions.notify(sent: false, items)
        } catch {
            await ClipboardIntentActions.notifyFailed(sent: false, error.localizedDescription)
            throw error
        }
        return .result()
    }

    /// What was written.
    @MainActor
    private func run() async throws -> [ClipItem] {
        try await IntentLaunch.ready()
        let got = try await ClipboardIntentActions.receive()
        let foreground = ClipboardIntentActions.isForeground
        if ClipboardIntentActions.write(got.items) || foreground {
            await ClipboardIntentActions.didWrite(got.items, mode: got.mode, started: got.started,
                                                  path: foreground ? "foreground" : "background")
            return got.items
        }
        // the change count did not move: iOS dropped a background write
        ClipboardIntentActions.log("get clipboard: background write dropped, continuing in the foreground")
        try await requestToContinueInForeground {
            _ = ClipboardIntentActions.write(got.items)
            await ClipboardIntentActions.didWrite(got.items, mode: got.mode, started: got.started,
                                                  path: "continued in foreground")
        }
        return got.items
    }
}

struct TetherlyShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: GetClipboardIntent(),
            phrases: ["Get the PC clipboard with \(.applicationName)", "\(.applicationName) get clipboard"],
            shortTitle: "Get Clipboard",
            systemImageName: "square.and.arrow.down"
        )
        AppShortcut(
            intent: SetClipboardIntent(),
            phrases: ["Send my clipboard to the PC with \(.applicationName)", "\(.applicationName) set clipboard"],
            shortTitle: "Set Clipboard",
            systemImageName: "square.and.arrow.up"
        )
    }
}

/// An intent can be the app's first launch: no scene, so nothing has started the link or the features.
@MainActor
enum IntentLaunch {
    /// The PC has to reach the phone and confirm setup before the features start.
    static let featureWait: TimeInterval = 5

    static func ready() async throws {
        if TetherlyApp.startLink() {
            let state = UIApplication.shared.applicationState
            ClipboardIntentActions.log("intent: cold start, link started, app state \(state.rawValue)")
            if state == .background { DataLink.shared.appEnteredBackground() }
        }
        if let portal = TetherlyApp.sharedPortal { await portal.launch() }
        guard Setup.shared.done else { throw ClipboardIntentError(L("clipboard.intents.notSetUp")) }
        let deadline = Date().addingTimeInterval(featureWait)
        while !ClipboardIntentActions.isRunning {
            guard Date() < deadline else { throw ClipboardIntentError(L("clipboard.intents.notConnected")) }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}
#endif
