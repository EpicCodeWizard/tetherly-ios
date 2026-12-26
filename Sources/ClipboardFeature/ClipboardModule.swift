import ClipboardCore
import SwiftUI
import Common

/// The clipboard feature: runtime start and stop, and tetherly:// (and legacy clipbridge://) URLs.
@MainActor
public final class ClipboardModule: FeatureModule {
    public static let shared = ClipboardModule()

    public let id = "clipboard"
    public private(set) var isRunning = false

    private init() {
        // at launch and while off too: the PC's channel waits instead of being refused
        ClipboardChannel.register()
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        let runtime = AppRuntime.shared
        runtime.featureEnabled = true
        runtime.start()
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        AppRuntime.shared.stop()
    }

    public func scenePhaseChanged(_ phase: ScenePhase) {
        if phase == .active { AppRuntime.shared.start() }
    }

    /// Re-pair to Windows: the clipboard's own saved pairing with the PC goes too.
    public func forgetPC() { AppRuntime.shared.forgetPairing() }

    public func accepts(_ url: URL) -> Bool { PairingURL.accepts(url) }

    public func handle(_ url: URL) -> Bool {
        AppRuntime.shared.handle(url: url)
        return true
    }
}
