import SwiftUI
import Common

/// Status Mirror as a portal feature: Low Power Mode, thermal state and time as JSON lines on the
/// data link's "status" service.
@MainActor
public final class StatusModule: FeatureModule {
    public static let shared = StatusModule()

    public let id = "status"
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
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        StatusModel.shared.stop()
        KeepAlive.shared.stop()
    }

    public func scenePhaseChanged(_ phase: ScenePhase) {
        if phase == .active {
            KeepAlive.shared.start()
            StatusModel.shared.refresh()
        }
    }
}
