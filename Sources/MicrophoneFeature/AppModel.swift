import AVFoundation
import Common
import MicrophoneRuntime
import MicrophoneSettings
import Observation
import UIKit
import os
import L10n

private let log = Logger(subsystem: "com.tetherly.dev", category: "microphone")

@MainActor
@Observable
final class AppModel {
    enum Phase: Equatable { case starting, unauthorized, noInput, running }

    private(set) var phase: Phase = .starting
    private(set) var interruption: String?
    private(set) var engineState = EngineState()
    private(set) var inBackground = false

    @ObservationIgnored let engine = AudioEngine()
    @ObservationIgnored private let aggregator: TelemetryAggregator
    @ObservationIgnored private var booted = false
    /// the C transport is up, so the data link service can be served
    @ObservationIgnored private var transportUp = false
    @ObservationIgnored private var requestingAccess = false
    @ObservationIgnored private var lastCallbacks: UInt64 = 0
    @ObservationIgnored private var lastAdvance = Date()

    init() {
        aggregator = TelemetryAggregator(engine: engine)
    }

    // MARK: Boot

    func start() {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            boot()
        case .undetermined:
            guard !requestingAccess else { return }
            requestingAccess = true
            AVAudioApplication.requestRecordPermission { granted in
                Task { @MainActor in
                    self.requestingAccess = false
                    if granted { self.boot() } else { self.phase = .unauthorized }
                }
            }
        default:
            phase = .unauthorized
        }
    }

    private func boot() {
        let engine = engine
        guard !booted else {
            if captureWanted { engine.queue.async { engine.start(reason: "app active") } }
            return
        }
        booted = true
        SettingsEngine.shared.onChange = { [weak self] d in
            Task { @MainActor in self?.settingChanged(d) }
        }
        engine.onState = { [weak self] state, error in
            Task { @MainActor in self?.engineUpdated(state, error: error) }
        }
        engine.onInterruption = { [weak self] why in
            Task { @MainActor in self?.interruption = why }
        }
        let err = engine.startTransport(deviceName: UIDevice.current.name)
        bootCheckpoint("boot: transport started, status \(err)")
        if err != 0 {
            log.error("transport thread failed: \(String(cString: strerror(err)), privacy: .public)")
        } else {
            transportUp = true
            LinkService.register(engine.rt)
        }
        aggregator.start { [weak self] snap in
            Task { @MainActor in self?.telemetryUpdated(snap) }
        }
        let wanted = captureWanted
        engine.queue.async {
            engine.installObservers()
            // the transport and service are up; capture waits for a PC to read
            if wanted { engine.start(reason: "a PC is reading") }
        }
        applyAppSettings()
    }

    private func engineUpdated(_ state: EngineState, error: String?) {
        engineState = state
        if state.running {
            phase = .running
        } else if phase == .starting {
            phase = error == nil ? .starting : .noInput
        }
        for w in state.warnings { log.warning("\(w, privacy: .public)") }
        if let error { log.error("capture: \(error, privacy: .public)") }
        applyAppSettings()
    }

    // MARK: Settings

    var idleTimerWanted: Bool { SettingsEngine.shared.bool("app.idleTimerDisabled") ?? false }

    private func applyAppSettings() {
        ScreenAwake.shared.set("microphone", phase == .running && idleTimerWanted)
    }

    func settingChanged(_ d: SettingDescriptor) {
        let engine = engine
        switch d.scope {
        case .nextLaunch, .buildTime, .readOnly, .unavailable:
            return
        case .live where d.id.hasPrefix("app."):
            applyAppSettings()
            if d.id == "app.keepUnitWarm" { engine.queue.async { engine.dropParkedUnit() } }
            return
        case .live where d.id.hasPrefix("sock.") || d.id.hasPrefix("proto."):
            engine.queue.async { engine.applySocketSettings() }
            return
        case .live where d.id == "sess.inputGain":
            engine.queue.async { engine.applyGainLive() }
            return
        default:
            break
        }
        restartEngine(reason: "setting \(d.id)")
    }

    /// Several settings stored together: one restart covers every session and unit change.
    func settingsChanged(_ ds: [SettingDescriptor]) {
        var restart = false
        for d in ds {
            switch d.scope {
            case .sessionReconfigure, .unitRebuild: restart = true
            default: settingChanged(d)
            }
        }
        if restart { restartEngine(reason: "settings changed") }
    }

    func settingsBulkChanged() {
        applyAppSettings()
        let engine = engine
        engine.queue.async { engine.applySocketSettings() }
        restartEngine(reason: "settings bulk change")
    }

    func restartEngine(reason: String) {
        let engine = engine
        engine.queue.async { engine.restart(reason: reason) }
    }

    // MARK: Background

    func enteredBackground() {
        inBackground = true
        bootCheckpoint("scene: background (capture running \(engineState.running))")
        if SettingsEngine.shared.bool("app.backgroundCapture") == false {
            let engine = engine
            engine.queue.async { engine.stop(reason: "background capture is off") }
        }
    }

    /// Offers or withdraws the data link service (the feature switched on or off in Tetherly).
    /// A PC reads the microphone. Only then does capture (and the microphone indicator) run.
    @ObservationIgnored private(set) var captureWanted = false

    func setCapture(_ on: Bool) {
        captureWanted = on
        guard booted else { return }
        let engine = engine
        engine.queue.async {
            if on { engine.start(reason: "a PC is reading") } else { engine.stop(reason: "no PC is reading") }
        }
    }

    func setServed(_ on: Bool) {
        guard transportUp else { return }
        if on { LinkService.register(engine.rt) } else { LinkService.unregister() }
    }

    /// The data link owns the sockets now (it rebinds its own after a suspension).
    func enteredForeground() {
        let was = inBackground
        inBackground = false
        guard booted else { return }
        if was { bootCheckpoint("scene: foreground") }
        let engine = engine
        if captureWanted { engine.queue.async { engine.start(reason: "returned to foreground") } }
        applyAppSettings()
    }

    private func telemetryUpdated(_ snap: TelemetrySnapshot) {
        // Watchdog: a running unit whose callbacks stopped without an interruption is restarted.
        let now = Date()
        if snap.callbacks != lastCallbacks {
            lastCallbacks = snap.callbacks
            lastAdvance = now
        } else if engineState.running, interruption == nil, now.timeIntervalSince(lastAdvance) > 2 {
            lastAdvance = now
            bootCheckpoint("watchdog: no audio callbacks for 2 s; restarting")
            restartEngine(reason: "no callbacks for 2 s")
        }
    }
}
