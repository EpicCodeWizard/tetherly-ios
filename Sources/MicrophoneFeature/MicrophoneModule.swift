import AVFoundation
import SwiftUI
import TetherlyKit
import UIKit
import L10n

/// The microphone as a Tetherly feature, served on the data link as "microphone": audio on a
/// realtime channel, the sideband on an interactive one. The C transport thread stays up until
/// the app quits (it has no shutdown); switching off only withdraws the service.
@MainActor
public final class MicrophoneModule: FeatureModule {
    public static let shared = MicrophoneModule()

    public let id = "microphone"
    public var title: String { L("microphone.title") }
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

    private init() {
        // the PC's microphone window changes settings even while the microphone is off
        MicSettingsLink.register()
    }

    /// Open microphone channels from the PC (sideband and audio).
    private var pcChannels = 0
    private(set) var capturing = false
    private var idleStop: DispatchWorkItem?

    /// Gets ready only: the transport and the "microphone" service come up, capture starts when
    /// the PC opens the service (`LinkService`), so the microphone indicator stays off until then.
    public func start() {
        guard !isRunning else { return }
        isRunning = true
        model.start()
        model.setServed(true)
        if pcChannels > 0 { beginCapture() }
        refreshStatus()
    }

    /// From `LinkService` as each PC channel opens and ends.
    func pcChannel(opened: Bool) {
        pcChannels = max(0, pcChannels + (opened ? 1 : -1))
        if pcChannels > 0 {
            idleStop?.cancel()
            idleStop = nil
            if isRunning && !capturing { beginCapture() }
            return
        }
        guard capturing, idleStop == nil else { return }
        // a link move closes and reopens the channels within a moment: keep capturing through it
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
        // claimed on the main thread so the shared keep-alive stands aside before the session is set up
        if AVAudioApplication.shared.recordPermission == .granted {
            AudioSessionPolicy.shared.claim("microphone", .exclusive)
        }
        model.setCapture(true)
        refreshStatus()
    }

    private func endCapture() {
        guard capturing else { return }
        capturing = false
        _model?.setCapture(false)
        refreshStatus()
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        capturing = false
        idleStop?.cancel()
        idleStop = nil
        _model?.setCapture(false)
        if let m = _model {
            m.setServed(false)
            if m.isRecording { m.toggleRecording() }
            let engine = m.engine
            engine.queue.async { engine.stop(reason: "switched off in Tetherly") }
        }
        refreshStatus()
    }

    public func currentStatus() -> FeatureStatus {
        guard let m = _model else { return .starting(L("microphone.status.starting")) }
        if !capturing, m.phase != .unauthorized, m.transportError == nil {
            return .running(L("microphone.status.ready"))
        }
        switch m.phase {
        case .starting: return .starting(m.loadingStatus)
        case .unauthorized: return .error(L("microphone.status.accessOff"))
        case .noInput: return .error(L("microphone.status.noMicrophone"))
        case .running:
            if let e = m.transportError { return .error(e) }
            if m.micPaused { return .attention(L("microphone.status.paused")) }
            if !m.engineState.running { return .attention(L("microphone.status.captureStopped")) }
            return m.telemetry.audioConnected ? .connected(L("microphone.status.streaming")) : .running(L("microphone.status.waiting"))
        }
    }

    /// Capture keeps running on leaving the app unless background capture is off.
    public func scenePhaseChanged(_ phase: ScenePhase) {
        let m = model
        switch phase {
        case .active:
            m.start()  // boots once; capture itself waits for a PC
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
