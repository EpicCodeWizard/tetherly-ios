import SwiftUI
import TetherlyKit
import L10n

/// Status Mirror as a portal feature: battery, charging, low power and time as JSON lines on the
/// data link's "status" service.
@MainActor
public final class StatusModule: FeatureModule {
    public static let shared = StatusModule()

    public let id = "status"
    public var title: String { L("status.title") }
    public let systemImage = "battery.75percent"
    public let portraitOnly = true
    public let feed = StatusFeed()
    public private(set) var isRunning = false

    private init() {
        // registered while off too, so the PC's channel waits instead of being refused
        StatusServer.shared.register()
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        StatusModel.shared.start()
        KeepAlive.shared.start()
        refreshStatus()
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        StatusModel.shared.stop()
        KeepAlive.shared.stop()
        refreshStatus()
    }

    public func currentStatus() -> FeatureStatus {
        StatusModel.shared.pcCount > 0 ? .connected(L("status.pcConnected")) : .running(L("status.waitingForPC"))
    }

    public func scenePhaseChanged(_ phase: ScenePhase) {
        if phase == .active {
            KeepAlive.shared.start()
            StatusModel.shared.refresh()
        }
    }

    public func makeRootView() -> AnyView {
        AnyView(ContentView(model: StatusModel.shared))
    }
}
