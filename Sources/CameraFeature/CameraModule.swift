import SwiftUI
import TetherlyKit
import UIKit

/// The camera as a Tetherly feature, served on the data link as "camera" (video realtime,
/// sideband interactive). The transport stays up until the app quits: it has no shutdown.
@MainActor
public final class CameraModule: FeatureModule {
    public static let shared = CameraModule()
    static let audioOwner = "camera"

    public let id = "camera"
    public let title = "Camera"
    public let systemImage = "camera"
    public let portraitOnly = true
    public let feed = StatusFeed()
    public private(set) var isRunning = false

    private var _model: AppModel?
    var model: AppModel {
        if let _model { return _model }
        UIScrollView.appearance().delaysContentTouches = false
        let m = AppModel()
        _model = m
        return m
    }

    private init() {
        CameraLink.shared.register()
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        KeepAlive.shared.yieldPiP(id, true)
        model.start()
        refreshStatus()
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        if let m = _model {
            if m.background.pipActive { m.background.togglePiP() }
            m.stop()
        }
        AudioSessionPolicy.shared.release(Self.audioOwner)
        KeepAlive.shared.release(AppModel.backgroundKeepAliveOwner)
        KeepAlive.shared.yieldPiP(id, false)
        refreshStatus()
    }

    public func currentStatus() -> FeatureStatus {
        guard let m = _model else { return .starting("Starting") }
        switch m.phase {
        case .starting: return .starting(m.loadingStatus)
        case .unauthorized: return .error("Camera access is off in Settings")
        case .noCamera: return .error("No camera found")
        case .running:
            if let e = m.transportError { return .error(e) }
            if m.cameraPaused { return .attention("Camera paused") }
            return m.telemetry.videoConnected ? .connected("Streaming to the PC") : .running("Waiting for the PC")
        }
    }

    /// Never stops the camera on leaving the app: it keeps streaming in PiP or the background.
    public func scenePhaseChanged(_ phase: ScenePhase) {
        let m = model
        switch phase {
        case .active:
            m.start()
            m.enteredForeground()
            m.returnedToForeground()
        case .inactive:
            m.leavingForeground()
        case .background:
            m.leavingForeground()
            m.enteredBackground()
        @unknown default:
            break
        }
    }

    public var pipSourceView: UIView? {
        guard isRunning, let m = _model, m.phase == .running else { return nil }
        return m.background.previewView
    }

    public func makeRootView() -> AnyView {
        AnyView(ContentView())
    }
}
