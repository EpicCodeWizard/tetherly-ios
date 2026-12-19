import ClipBridgeKit
import L10n
import Observation
import SwiftUI
import TetherlyKit

/// The clipboard feature: runtime start and stop, clipbridge:// URLs and the shortcut launch card.
@MainActor
public final class ClipboardModule: FeatureModule {
    public static let shared = ClipboardModule()

    public let id = "clipboard"
    public var title: String { L("clipboard.title") }
    public let systemImage = "doc.on.clipboard"
    public let portraitOnly = false
    public let feed = StatusFeed()
    public private(set) var isRunning = false

    /// The launch card, kept here so it survives leaving the screen.
    let launchState = LaunchState()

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
        refreshStatus()
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        AppRuntime.shared.stop()
        launchState.launch = nil
        refreshStatus()
    }

    public func currentStatus() -> FeatureStatus {
        let runtime = AppRuntime.shared
        guard runtime.serverRunning else { return .starting(L("clipboard.status.starting")) }
        if !runtime.keepAliveRunning { return .attention(L("clipboard.status.readyKeepAliveOff")) }
        return .running(L("clipboard.status.ready"))
    }

    public func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active: AppRuntime.shared.start()
        case .background: launchState.launch = nil
        default: break
        }
    }

    /// Re-pair to Windows: the clipboard's own saved pairing with the PC goes too.
    public func forgetPC() { AppRuntime.shared.forgetPairing() }

    public func accepts(_ url: URL) -> Bool { url.scheme?.lowercased() == PairingURL.scheme }

    public func handle(_ url: URL) -> Bool {
        let runtime = AppRuntime.shared
        let route = LaunchRoute(url: url)
        let baseline = runtime.recentRuns.map(\.id).max() ?? Int.min
        runtime.handle(url: url)
        // clipbridge://start goes straight back to the Home Screen, so it gets no card
        if route.fromShortcut && route != .start {
            launchState.launch = LaunchContext(route: route, baselineRunID: baseline)
        }
        return route != .start
    }

    public func makeRootView() -> AnyView {
        AnyView(ClipboardRoot(state: launchState).environmentObject(AppRuntime.shared))
    }
}

@MainActor @Observable
final class LaunchState {
    var launch: LaunchContext?
}

private struct ClipboardRoot: View {
    @Bindable var state: LaunchState

    var body: some View {
        RootView(launch: $state.launch)
    }
}
