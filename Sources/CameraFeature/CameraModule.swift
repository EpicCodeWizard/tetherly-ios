import SwiftUI
import TetherlyKit
import UIKit
import L10n

/// The camera as a Tetherly feature, served on the data link as "camera" (video realtime,
/// sideband interactive). The transport stays up until the app quits: it has no shutdown.
@MainActor
public final class CameraModule: FeatureModule {
    public static let shared = CameraModule()
    static let audioOwner = "camera"

    public let id = "camera"
    public var title: String { L("camera.title") }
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
        CameraSettingsLink.register()
    }

    /// Open camera channels from the PC (sideband and video).
    private var pcChannels = 0
    /// The camera captures because a PC reads frames.
    private(set) var capturing = false
    /// The webcam feature holds the camera now: setup's code scanner stays off.
    public var isCapturing: Bool { capturing }
    private var idleStop: DispatchWorkItem?

    /// Gets ready only: the service waits on the data link, and the camera starts when the PC
    /// opens it (`CameraLink`), so the camera indicator stays off while nothing on the PC reads.
    public func start() {
        guard !isRunning else { return }
        isRunning = true
        if pcChannels > 0 { beginCapture() }
        refreshStatus()
    }

    /// From `CameraLink` as each PC channel opens and ends.
    func pcChannel(opened: Bool) {
        pcChannels = max(0, pcChannels + (opened ? 1 : -1))
        if pcChannels > 0 {
            idleStop?.cancel()
            idleStop = nil
            if isRunning && !capturing { beginCapture() }
            return
        }
        guard capturing, idleStop == nil else { return }
        // a link move closes and reopens the channels within a moment: keep the camera through it
        let w = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.idleStop = nil
                if self.pcChannels == 0 { self.endCapture() }
            }
        }
        idleStop = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
    }

    private func beginCapture() {
        capturing = true
        KeepAlive.shared.yieldPiP(id, true)
        model.pcStarted()
        refreshStatus()
    }

    private func endCapture() {
        guard capturing else { return }
        capturing = false
        if let m = _model {
            if m.background.pipActive { m.background.togglePiP() }
            m.pcStopped()
        }
        AudioSessionPolicy.shared.release(Self.audioOwner)
        KeepAlive.shared.release(AppModel.backgroundKeepAliveOwner)
        KeepAlive.shared.yieldPiP(id, false)
        refreshStatus()
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        capturing = false
        idleStop?.cancel()
        idleStop = nil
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
        guard capturing else { return .running(L("camera.status.ready")) }
        guard let m = _model else { return .starting(L("camera.status.starting")) }
        switch m.phase {
        case .starting: return .starting(m.loadingStatus)
        case .unauthorized: return .error(L("camera.status.accessOff"))
        case .noCamera: return .error(L("camera.status.noCamera"))
        case .running:
            if let e = m.transportError { return .error(e) }
            if m.cameraPaused { return .attention(L("camera.status.paused")) }
            return m.telemetry.videoConnected ? .connected(L("camera.status.streaming")) : .running(L("camera.status.waiting"))
        }
    }

    /// Never stops the camera on leaving the app: it keeps streaming in PiP or the background.
    public func scenePhaseChanged(_ phase: ScenePhase) {
        let m = model
        switch phase {
        case .active:
            // only a PC reading frames starts the camera
            if capturing { m.start() }
            m.enteredForeground()
            m.returnedToForeground()
        case .inactive:
            if capturing { m.leavingForeground() }
        case .background:
            // PiP and the background keep-alive matter only while the camera runs
            if capturing {
                m.leavingForeground()
                m.enteredBackground()
            }
        @unknown default:
            break
        }
    }

    public var pipSourceView: UIView? {
        guard isRunning, capturing, let m = _model, m.phase == .running else { return nil }
        return m.background.previewView
    }

    public func makeRootView() -> AnyView {
        AnyView(ContentView())
    }
}
