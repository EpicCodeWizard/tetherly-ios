import AVFoundation
import TetherlyKit
import CMicRT
import CMicSettings
import Observation
import UIKit
import os
import L10n

private let log = Logger(subsystem: "org.continuitymicrophone.ios", category: "app")

@MainActor
@Observable
final class AppModel {
    enum Phase: Equatable { case starting, unauthorized, noInput, running }

    private(set) var phase: Phase = .starting
    private(set) var loadingStatus = L("microphone.loading.starting")
    private(set) var notice: String?
    private(set) var micPaused = false
    private(set) var interruption: String?
    /// Restarts still running on the audio queue (buttons show a spinner while above zero).
    private(set) var pendingApplies = 0
    var isApplying: Bool { pendingApplies > 0 }
    private(set) var engineState = EngineState()
    private(set) var inputs: [InputInfo] = []
    private(set) var lastError: String?
    private(set) var transportError: String?
    private(set) var telemetry = TelemetrySnapshot()
    private(set) var thermal = ProcessInfo.processInfo.thermalState.name
    private(set) var muted = false
    private(set) var recordingURL: URL?
    private(set) var benchStatus: String?
    private(set) var benchResults: [String] = []
    private(set) var inBackground = false

    @ObservationIgnored let engine = AudioEngine()
    @ObservationIgnored private let aggregator: TelemetryAggregator
    @ObservationIgnored let recorder: Recorder
    @ObservationIgnored private var booted = false
    /// the C transport is up, so the data link service can be served
    @ObservationIgnored private var transportUp = false
    @ObservationIgnored private var requestingAccess = false
    @ObservationIgnored private var lastCallbacks: UInt64 = 0
    @ObservationIgnored private var lastAdvance = Date()

    init() {
        aggregator = TelemetryAggregator(engine: engine)
        recorder = Recorder(engine: engine)
    }

    var isRecording: Bool { recordingURL != nil }

    var formatLabel: String {
        guard engineState.running else { return L("microphone.format.input") }
        return formatText(detail: false)
    }

    /// The format with a dot before mono or stereo, for the streaming overlay.
    var formatDetailLabel: String {
        guard engineState.running else { return L("microphone.format.input") }
        return formatText(detail: true)
    }

    private func formatText(detail: Bool) -> String {
        let khz = engineState.sampleRate / 1000
        let rate = L("microphone.format.kHz", ["rate": khz == khz.rounded() ? "\(Int(khz))" : String(format: "%.1f", khz)])
        switch engineState.channels {
        case 1: return detail ? L("microphone.format.monoDetail", ["rate": rate]) : L("microphone.format.mono", ["rate": rate])
        case 2: return detail ? L("microphone.format.stereoDetail", ["rate": rate]) : L("microphone.format.stereo", ["rate": rate])
        default: return L("microphone.format.channels", ["rate": rate, "count": "\(engineState.channels)"])
        }
    }

    var report: String {
        var parts = ["CONTINUITYMICROPHONE \(UIDevice.current.model) iOS \(UIDevice.current.systemVersion) \(BuildFlags.summary)"]
        let s = engineState
        parts.append("CAPTURE \(s.running ? "running" : "stopped") \(s.unitName) \(AudioEngine.formatName(s.sampleFormat)) \(s.channels) ch "
                     + String(format: "%.0f Hz, IO %.2f ms (%d frames), input latency %.2f ms", s.sampleRate, s.ioBuffer * 1000, s.ioFrames, s.inputLatency * 1000))
        parts.append("REQUESTED vs GRANTED\n" + s.grants.map { "\($0.name): \($0.requested) -> \($0.granted)" }.joined(separator: "\n"))
        if !s.warnings.isEmpty { parts.append("WARNINGS\n" + s.warnings.joined(separator: "\n")) }
        parts.append(InputCatalog.report(inputs))
        parts.append(telemetryReport)
        parts.append(contentsOf: benchResults)
        return parts.joined(separator: "\n\n")
    }

    var telemetryReport: String {
        let t = telemetry
        var lines = ["TELEMETRY (\(TelemetryAggregator.warmupBuffers) warm-up buffers discarded, last ≤4000 buffers per stage, µs)"]
        lines.append("stage                  count   mean    p50    p95    p99  p99.9    max")
        for st in t.stages {
            let x = st.stats
            lines.append(st.name.padding(toLength: 21, withPad: " ", startingAt: 0)
                         + String(format: "%7d %6.0f %6.0f %6.0f %6.0f %6.0f %6.0f", x.count, x.mean, x.p50, x.p95, x.p99, x.p999, x.max))
        }
        lines.append(String(format: "%.0f buffers/s · %.0f kbit/s · frames %llu..%llu", t.buffersPerSecond, t.kbps, t.minFrames, t.maxFrames))
        lines.append("callbacks \(t.callbacks) renderErr \(t.renderErrors) discont \(t.discontinuities) sent \(t.packetsSent) dropped \(t.dropped) spills \(t.spills) unsent \(t.unsent) sendErr \(t.sendErrors) handoffOvf \(t.handoffOverflows) ringOvf \(t.ringOverflows)")
        lines.append("audioConnects \(t.audioConnects) sideConnects \(t.sidebandConnects) refused \(t.refused) sideDropped \(t.sidebandDropped) protoErr \(t.protocolErrors) pings \(t.pings) interruptions \(t.interruptions) routeChanges \(t.routeChanges) recDropped \(t.recordingDropped)")
        return lines.joined(separator: "\n")
    }

    // MARK: Boot

    func start() {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            boot()
        case .undetermined:
            guard !requestingAccess else { return }
            requestingAccess = true
            loadingStatus = L("microphone.loading.waitingPermission")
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
            let inputs = InputCatalog.probe()
            Task { @MainActor in self?.engineUpdated(state, error: error, inputs: inputs) }
        }
        engine.onInterruption = { [weak self] why in
            Task { @MainActor in
                self?.interruption = why
                self?.micPaused = why != nil
            }
        }
        loadingStatus = L("microphone.loading.startingConnection")
        let err = engine.startTransport(deviceName: UIDevice.current.name)
        bootCheckpoint("boot: transport started, status \(err)")
        if err != 0 {
            transportError = L("microphone.errors.connectionFailed")
            log.error("transport thread failed: \(String(cString: strerror(err)), privacy: .public)")
        } else {
            transportUp = true
            LinkService.register(engine.rt)
        }
        aggregator.start { [weak self] snap in
            Task { @MainActor in self?.telemetryUpdated(snap) }
        }
        NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            let name = ProcessInfo.processInfo.thermalState.name
            MainActor.assumeIsolated { self?.thermal = name }
        }
        loadingStatus = L("microphone.loading.startingMicrophone")
        pendingApplies += 1
        let wanted = captureWanted
        engine.queue.async {
            engine.installObservers()
            // the transport and service are up; capture waits for a PC to read
            if wanted { engine.start(reason: "a PC is reading") }
            Task { @MainActor in self.pendingApplies = max(0, self.pendingApplies - 1) }
        }
        applyAppSettings()
    }

    private func engineUpdated(_ state: EngineState, error: String?, inputs: [InputInfo]) {
        engineState = state
        self.inputs = inputs
        lastError = error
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
        pendingApplies += 1
        engine.queue.async {
            engine.restart(reason: reason)
            Task { @MainActor in self.pendingApplies = max(0, self.pendingApplies - 1) }
        }
    }

    func refreshInputs() {
        let engine = engine
        engine.queue.async {
            let inputs = InputCatalog.probe()
            engine.readBack()
            let state = engine.state
            Task { @MainActor in
                self.inputs = inputs
                self.engineState = state
            }
        }
    }

    // MARK: Controls

    func toggleMute() {
        muted.toggle()
        let on = muted
        let engine = engine
        engine.queue.async { engine.setMuted(on) }
    }

    func toggleRecording() {
        if let url = recorder.stop() {
            recordingURL = nil
            notice = L("microphone.notices.saved", ["file": url.lastPathComponent])
            return
        }
        let s = engineState
        guard s.running else { return }
        recordingURL = recorder.start(sampleRate: Int(s.sampleRate.rounded()), channels: s.channels, sampleFormat: s.sampleFormat)
    }

    var userMessage: String? {
        if let transportError { return transportError }
        if let notice { return notice }
        if phase == .running, !engineState.running, benchStatus == nil {
            if let first = lastError?.split(separator: "\n").first.map(String.init) { return L("microphone.errors.stopped", ["reason": first]) }
            return L("microphone.errors.stoppedRestart")
        }
        return nil
    }

    func dismissNotice() { notice = nil }

    // MARK: Background

    func enteredBackground() {
        inBackground = true
        bootCheckpoint("scene: background (capture running \(engineState.running))")
        if isRecording, SettingsEngine.shared.bool("app.backgroundCapture") == false { toggleRecording() }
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

    /// The HUD is on screen: stage percentiles every 100 ms instead of once a second.
    func setStagesLive(_ on: Bool) { aggregator.setStagesLive(on) }

    private func telemetryUpdated(_ snap: TelemetrySnapshot) {
        telemetry = snap
        // Watchdog: a running unit whose callbacks stopped without an interruption is restarted.
        let now = Date()
        if snap.callbacks != lastCallbacks {
            lastCallbacks = snap.callbacks
            lastAdvance = now
        } else if engineState.running, interruption == nil, benchStatus == nil, now.timeIntervalSince(lastAdvance) > 2 {
            lastAdvance = now
            bootCheckpoint("watchdog: no audio callbacks for 2 s; restarting")
            restartEngine(reason: "no callbacks for 2 s")
        }
    }

    // MARK: Benchmarks

    func runBufferLadder() {
        guard benchStatus == nil else { return }
        benchStatus = L("microphone.bench.bufferLadderStarting")
        let engine = engine, aggregator = aggregator
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Benchmarks.runBufferLadder(engine: engine, aggregator: aggregator) { s in
                Task { @MainActor in self.benchStatus = s }
            }
            Task { @MainActor in self.benchFinished(result) }
        }
    }

    func runTransportBench() {
        guard benchStatus == nil else { return }
        benchStatus = L("microphone.bench.transportStarting")
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Benchmarks.runTransport { s in
                Task { @MainActor in self.benchStatus = s }
            }
            Task { @MainActor in self.benchFinished(result) }
        }
    }

    private func benchFinished(_ result: String) {
        benchStatus = nil
        benchResults.append(result)
        for line in result.split(separator: "\n") { log.info("\(line, privacy: .public)") }
    }
}
