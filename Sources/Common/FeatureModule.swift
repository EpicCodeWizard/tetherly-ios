import SwiftUI

/// The contract between the portal and each feature. Nothing runs until `start()`; `stop()`
/// stops what it can without changing wire behaviour.
@MainActor
public protocol FeatureModule: AnyObject {
    /// Stable key, used for the persisted switch (`tetherly.feature.<id>.on`).
    var id: String { get }
    var isRunning: Bool { get }

    func start()
    func stop()
    /// Scene phase changes, only while running.
    func scenePhaseChanged(_ phase: ScenePhase)
    /// URLs this feature handles.
    func accepts(_ url: URL) -> Bool
    /// Only called while running.
    func handle(_ url: URL) -> Bool
}

public extension FeatureModule {
    func accepts(_ url: URL) -> Bool { false }
    func handle(_ url: URL) -> Bool { false }
}
