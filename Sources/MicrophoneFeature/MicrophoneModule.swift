import AVFoundation
import SwiftUI
import TetherlyKit
import UIKit

/// The microphone as a Tetherly feature, served on the data link as "microphone": audio on a
/// realtime channel, the sideband on an interactive one. The C transport thread stays up until
/// the app quits (it has no shutdown); switching off only withdraws the service.
@MainActor
public final class MicrophoneModule: FeatureModule {
    public static let shared = MicrophoneModule()

    public let id = "microphone"
    public let title = "Microphone"
    public let systemImage = "mic"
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

    private init() {}

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        // claimed on the main thread so the shared keep-alive stands aside before the session is set up
        if AVAudioApplication.shared.recordPermission == .granted {
            AudioSessionPolicy.shared.claim("microphone", .exclusive)
        }
        model.start()
        model.setServed(true)
        refreshStatus()
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        if let m = _model {
            m.setServed(false)
            if m.isRecording { m.toggleRecording() }
            let engine = m.engine
            engine.queue.async { engine.stop(reason: "switched off in Tetherly") }
        }
        refreshStatus()
    }

    public func currentStatus() -> FeatureStatus {
        guard let m = _model else { return .starting("Starting") }
        switch m.phase {
        case .starting: return .starting(m.loadingStatus)
        case .unauthorized: return .error("Microphone access is off in Settings")
        case .noInput: return .error("No microphone found")
        case .running:
            if let e = m.transportError { return .error(e) }
            if m.micPaused { return .attention("Microphone paused") }
            if !m.engineState.running { return .attention("Capture stopped") }
            return m.telemetry.audioConnected ? .connected("Streaming to the PC") : .running("Waiting for the PC")
        }
    }

    /// Capture keeps running on leaving the app unless background capture is off.
    public func scenePhaseChanged(_ phase: ScenePhase) {
        let m = model
        switch phase {
        case .active:
            m.start()
            m.enteredForeground()
        case .background:
            m.enteredBackground()
        default:
            break
        }
    }

    public func makeRootView() -> AnyView {
        AnyView(ContentView())
    }
}
