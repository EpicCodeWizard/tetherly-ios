import AVFoundation
import Common
import CameraRuntime
import CameraSettings
import Observation
import UIKit
import os
import L10n

private let log = Logger(subsystem: "com.tetherly.dev", category: "camera")

@MainActor
@Observable
final class AppModel {
    enum Phase: Equatable { case starting, unauthorized, noCamera, running }

    private(set) var phase: Phase = .starting
    private(set) var loadingStatus = L("camera.loading.starting")
    private(set) var notice: String?
    private(set) var cameraPaused = false
    /// Applies still running on the session queue; buttons spin and stay disabled above zero.
    private(set) var pendingApplies = 0
    var isApplying: Bool { pendingApplies > 0 }
    private(set) var devices: [DeviceInfo] = []
    private(set) var absentDeviceTypes: [String] = []
    private(set) var outputPixelFormats: [OSType] = []
    private(set) var applied: AppliedState?
    private(set) var lastError: String?
    private(set) var telemetry = TelemetrySnapshot()
    private(set) var thermal = ProcessInfo.processInfo.thermalState.name
    private(set) var pressure = "nominal"
    var previewEnabled = true {
        didSet { background.renderer.enabled = previewEnabled }
    }
    private(set) var backgroundStatus = ""
    private(set) var inBackground = false
    private(set) var transportError: String?
    private(set) var benchStatus: String?
    private(set) var benchResults: [String] = []
    private(set) var encoderSetup: EncoderSetup?
    private(set) var lastRebuildMillis: Double?

    @ObservationIgnored let engine = CaptureEngine()
    @ObservationIgnored let background = BackgroundCamera()
    @ObservationIgnored private let aggregator: TelemetryAggregator
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    // Watchdogs (main actor, 10 Hz telemetry tick).
    @ObservationIgnored private var lastFrames: UInt64 = 0
    @ObservationIgnored private var lastFrameAdvance = Date()
    @ObservationIgnored private var lastEncodeFailures: UInt64 = 0
    @ObservationIgnored private var pressureReduced = false
    @ObservationIgnored private var pressureObservation: NSKeyValueObservation?
    @ObservationIgnored private var booted = false
    @ObservationIgnored private var requestingAccess = false

    init() {
        aggregator = TelemetryAggregator(engine: engine)
    }

    var report: String {
        var parts = [DeviceCatalog.report(devices: devices, absent: absentDeviceTypes, pixelFormats: outputPixelFormats)]
        if let s = encoderSetup {
            parts.append("ENCODER \(s.config.label) \(s.width)×\(s.height)@\(s.rate.label) bitrate \(s.bitRate) sliceBytes \(s.sliceBytes) hardware \(s.hardware.map { "\($0)" } ?? "unknown") (\(s.hardwareSource)) encoder \(s.encoderID ?? "unknown")")
            if let w = s.hardwareWarning { parts.append("WARNING: " + w) }
            parts.append("properties: " + s.properties.joined(separator: "; "))
            parts.append("ENCODER DIAGNOSTICS\n" + s.diagnostics.joined(separator: "\n"))
            parts.append("warm-up µs: " + s.warmupMicros.map { String(format: "%.0f", $0) }.joined(separator: " "))
        }
        let gaps = engine.rebuildLog
        if !gaps.isEmpty {
            parts.append("REBUILD gaps ms: " + gaps.map { String(format: "%.1f", $0) }.joined(separator: " "))
        }
        parts.append("BACKGROUND " + backgroundStatus)
        parts.append(telemetryReport)
        parts.append(contentsOf: benchResults)
        return parts.joined(separator: "\n\n")
    }

    var telemetryReport: String {
        let t = telemetry
        var lines = ["TELEMETRY (\(TelemetryAggregator.warmupFrames) warm-up frames discarded, last ≤1200 frames per stage, µs)"]
        lines.append("stage                  count   mean    p50    p95    p99  p99.9    max")
        for s in t.stages {
            let st = s.stats
            lines.append(s.name.padding(toLength: 21, withPad: " ", startingAt: 0)
                         + String(format: "%7d %6.0f %6.0f %6.0f %6.0f %6.0f %6.0f", st.count, st.mean, st.p50, st.p95, st.p99, st.p999, st.max))
        }
        lines.append(String(format: "fps %.3f · %.1f Mbps · slices %.2f · level %u", t.measuredFPS, t.bitrateMbps, t.avgSlices, t.level))
        lines.append("encoded \(t.encodedFrames) idr \(t.idrFrames) extraCallbacks \(t.extraCallbacks) maxSpread \(String(format: "%.0f", t.maxCallbackSpreadMicros))µs encDrop \(t.encoderDropped) encErr \(t.encoderErrors) submitErr \(t.submitErrors)")
        lines.append("sent \(t.framesSent) sendFail \(t.sendFailures) awaitSkip \(t.awaitSkips) videoConnects \(t.videoConnects) sideConnects \(t.sidebandConnects) refused \(t.refused) sideDropped \(t.sidebandDropped) ringOvf \(t.ringOverflows) protoErr \(t.protocolErrors) pings \(t.pings) idrReq \(t.idrRequests)")
        return lines.joined(separator: "\n")
    }

    func device(_ id: String) -> DeviceInfo? { devices.first { $0.id == id } }

    func start() {
        bootCheckpoint("start: camera authorization \(AVCaptureDevice.authorizationStatus(for: .video).rawValue) booted \(booted)")
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            boot()
        case .notDetermined:
            guard !requestingAccess else { return }
            requestingAccess = true
            loadingStatus = L("camera.loading.waitingPermission")
            Task {
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                requestingAccess = false
                if granted { boot() } else { phase = .unauthorized }
            }
        default:
            phase = .unauthorized
        }
    }

    func stop() {
        let engine = engine
        engine.sessionQueue.async { engine.stop() }
        ScreenAwake.shared.set("camera", false)
    }

    /// A PC reads frames: the camera and its encoder start (the first time this also boots).
    func pcStarted() {
        let engine = engine
        engine.sessionQueue.async { engine.demandStarted() }
        start()
    }

    /// No PC reads frames any more: the camera and its encoder stop; the transport stays up.
    func pcStopped() {
        let engine = engine
        engine.sessionQueue.async { engine.demandEnded() }
        ScreenAwake.shared.set("camera", false)
    }

    func apply(_ sel: CaptureSelection) {
        pendingApplies += 1
        if phase == .starting { loadingStatus = L("camera.loading.startingCamera") }
        let engine = engine
        engine.sessionQueue.async {
            bootCheckpoint("apply: begin")
            let result = Result { try engine.apply(sel) }
            bootCheckpoint("apply: engine.apply returned, starting session")
            engine.start()
            bootCheckpoint("apply: session running \(engine.session.isRunning)")
            engine.reportSessionStart(reason: "apply")
            let pixelFormats = engine.availablePixelFormats
            let setup = engine.encoderSetup
            Task { @MainActor in self.finishApply(result, pixelFormats: pixelFormats, engineSetup: setup) }
        }
    }

    private func boot() {
        let engine = engine
        guard !booted else {
            engine.sessionQueue.async { engine.start() }
            ScreenAwake.shared.set("camera", true)
            return
        }
        booted = true
        FormatHealth.resolveCrashedAttempt()
        VideoEncoder.setupTimeout = SettingsEngine.shared.double("enc.setupTimeout") ?? 10
        SettingsEngine.shared.onChange = { [weak self] d in
            Task { @MainActor in self?.settingChanged(d) }
        }
        engine.onEncoderChanged = { [weak self] setup, error in
            Task { @MainActor in
                self?.encoderSetup = setup
                self?.lastError = error
            }
        }
        engine.setPreview(background.renderer)
        engine.installSessionObservers()
        background.onChange = { [weak self] in self?.refreshBackgroundStatus() }
        background.start()
        engine.onProgress = { [weak self] status in
            Task { @MainActor in
                if self?.phase == .starting { self?.loadingStatus = status }
            }
        }
        loadingStatus = L("camera.loading.startingConnection")
        bootCheckpoint("boot: starting transport")
        let err = engine.startTransport(deviceName: UIDevice.current.name)
        bootCheckpoint("boot: transport started, status \(err)")
        if err != 0 {
            transportError = L("camera.errors.connectionFailed")
            log.error("Transport start failed: \(String(cString: strerror(err)), privacy: .public)")
        } else {
            // the data link's "camera" channels go to the transport from now on
            CameraLink.shared.attach(engine.video)
        }
        loadingStatus = L("camera.loading.findingCameras")
        aggregator.start { [weak self] snap in
            Task { @MainActor in self?.telemetryUpdated(snap) }
        }
        NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            let name = ProcessInfo.processInfo.thermalState.name
            MainActor.assumeIsolated { self?.thermal = name }
        }
        engine.sessionQueue.async {
            // default camera first; the full catalogue is probed after the first apply
            bootCheckpoint("boot: default camera probe begin")
            if let first = DeviceCatalog.probeDefault() {
                bootCheckpoint("boot: default camera probe done, \(first.formats.count) formats")
                Task { @MainActor in self.catalogLoaded([first], absent: [], partial: true) }
            } else {
                let catalog = DeviceCatalog.probe()
                bootCheckpoint("boot: catalog probe done, \(catalog.devices.count) devices")
                Task { @MainActor in self.catalogLoaded(catalog.devices, absent: catalog.absent) }
            }
        }
    }

    private func probeFullCatalog(thenApply: Bool) {
        let engine = engine
        engine.sessionQueue.async {
            let catalog = DeviceCatalog.probe()
            bootCheckpoint("boot: catalog probe done, \(catalog.devices.count) devices")
            Task { @MainActor in
                if thenApply {
                    self.catalogLoaded(catalog.devices, absent: catalog.absent)
                } else {
                    self.devices = catalog.devices
                    self.absentDeviceTypes = catalog.absent
                }
            }
        }
    }

    // MARK: Settings

    var idleTimerWanted: Bool { SettingsEngine.shared.bool("app.idleTimerDisabled") ?? false }

    /// Gated settings run under a watchdog; one that hangs or fails is never re-applied automatically.
    func settingChanged(_ d: SettingDescriptor) {
        let engine = engine
        let id = d.id
        let gated = d.gate != nil
        switch d.scope {
        case .nextLaunch, .buildTime, .readOnly, .unavailable:
            return
        case .live where id.hasPrefix("app."):
            background.applySettings()
            ScreenAwake.shared.set("camera", phase == .running && idleTimerWanted)
            return
        case .live where id == "enc.setupTimeout":
            VideoEncoder.setupTimeout = SettingsEngine.shared.double("enc.setupTimeout") ?? 10
            return
        case _ where id == "ll.enabled" || id == "ll.sensorStage" || id == "ll.codec" || id == "exp.sensor120":
            // one full apply (single encoder session); the phone's switch wins over the computer's request
            if id == "ll.enabled" { SettingsEngine.shared.remoteProfile = nil }
            applyProfileSelection(reason: "setting \(id)")
            return
        case _ where id.hasPrefix("ll.") && !SettingsEngine.shared.lowLatency:
            return
        case _ where id == "dev.preferBinned":
            if let sel = applied?.selection, let dev = device(sel.deviceID) {
                let cur = dev.formats[sel.formatIndex]
                let want = SettingsEngine.shared.bool("dev.preferBinned") ?? false
                if let twin = dev.formats.first(where: { $0.width == cur.width && $0.height == cur.height && $0.subtype == cur.subtype
                                                    && $0.isBinned == want && $0.supports(sel.frameRate) }), twin.index != sel.formatIndex {
                    var next = sel
                    next.formatIndex = twin.index
                    apply(next)
                }
            }
            return
        default:
            break
        }
        let done = DispatchSemaphore(value: 0)
        pendingApplies += 1
        engine.sessionQueue.async {
            var failure: String?
            switch d.scope {
            case _ where id == "ll.smallSendBuffer":
                engine.applySocketSettings()
            case .live where id.hasPrefix("sock.") || id.hasPrefix("proto."):
                engine.applySocketSettings()
            case .live where id.hasPrefix("thr.") || id == "enc.flushEachFrame" || id == "enc.maxInFlight":
                engine.applyThreadSettings()
            case .live:
                engine.reapplyDeviceSettings()
            case .sessionReconfigure:
                engine.reapplySessionSettings()
            case .encoderRebuild:
                do { try engine.reapplyEncoderSettings() } catch { failure = error.localizedDescription }
            default:
                break
            }
            if let failure {
                bootCheckpoint("settings: \(id) apply failed: \(failure)")
                if gated { SettingsEngine.shared.store.markFailed(id, failure) }
                engine.onEncoderChanged?(engine.encoderSetup, "SETTING \(id): \(failure)")
            }
            done.signal()
            Task { @MainActor in self.pendingApplies = max(0, self.pendingApplies - 1) }
        }
        guard gated else { return }
        // watchdog for gated applies (encoder rebuilds have their own)
        DispatchQueue.global(qos: .utility).async {
            if done.wait(timeout: .now() + 8) == .timedOut {
                SettingsEngine.shared.store.markFailed(id, "apply did not finish within 8 s")
                bootCheckpoint("settings: gated \(id) apply hung > 8 s; marked failed on this device")
                Task { @MainActor in
                    let message = L("camera.errors.settingFroze")
                    self.lastError = message
                    self.notice = message
                }
            }
        }
    }

    func settingsChanged(_ ds: [SettingDescriptor]) {
        var seen = Set<String>()
        for d in ds {
            let group: String
            switch d.scope {
            case .live where d.id.hasPrefix("app."): group = "app"
            case .live where d.id.hasPrefix("sock.") || d.id.hasPrefix("proto."): group = "sock"
            case .live where d.id.hasPrefix("thr.") || d.id == "enc.flushEachFrame" || d.id == "enc.maxInFlight": group = "thr"
            case _ where d.id == "dev.preferBinned": group = "binned"
            case _ where d.id.hasPrefix("ll.") || d.id.hasPrefix("exp."): group = "profile:" + d.id
            case .live: group = "device"
            default: group = d.scope.rawValue
            }
            if seen.insert(group).inserted { settingChanged(d) }
        }
    }

    var userMessage: String? {
        if let transportError { return transportError }
        if let notice { return notice }
        if phase == .running, encoderSetup == nil, benchStatus == nil {
            if let first = lastError?.split(separator: "\n").first.map(String.init) {
                let trimmed = first.range(of: #"^[A-Z ]+: "#, options: .regularExpression).map { String(first[$0.upperBound...]) } ?? first
                return L("camera.errors.streamingStopped", ["reason": trimmed])
            }
            return L("camera.errors.streamingStoppedRestart")
        }
        return nil
    }

    func dismissNotice() { notice = nil }

    func previewTorchLevel(_ level: Double) {
        let engine = engine
        engine.sessionQueue.async {
            guard let d = engine.currentDevice, d.hasTorch, d.torchMode == .on else { return }
            let clamped = Float(min(max(level, 0.01), Double(AVCaptureDevice.maxAvailableTorchLevel)))
            guard (try? d.lockForConfiguration()) != nil else { return }
            try? d.setTorchModeOn(level: clamped)
            d.unlockForConfiguration()
        }
    }

    /// Applies dev.torchMode and dev.torchLevel now; returns once the session queue has, so an
    /// answer built afterwards carries the result (iOS refuses the torch when the phone is hot).
    func applyTorchNow() async {
        let engine = engine
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            engine.sessionQueue.async {
                engine.torchFollowSession()
                done.resume()
            }
        }
    }

    func settingsBulkChanged() {
        background.applySettings()
        ScreenAwake.shared.set("camera", phase == .running && idleTimerWanted)
        VideoEncoder.setupTimeout = SettingsEngine.shared.double("enc.setupTimeout") ?? 10
        let engine = engine
        pendingApplies += 1
        engine.sessionQueue.async {
            engine.applySocketSettings()
            engine.applyThreadSettings()
            engine.reapplySessionSettings()
            do { try engine.reapplyEncoderSettings() } catch {
                engine.onEncoderChanged?(engine.encoderSetup, "SETTINGS: \(error.localizedDescription)")
            }
            Task { @MainActor in self.pendingApplies = max(0, self.pendingApplies - 1) }
        }
    }

    private func pressureChanged(_ level: AVCaptureDevice.SystemPressureState.Level) {
        let policy = SettingsEngine.shared.string("app.pressurePolicy") ?? "none"
        guard policy != "none" else { return }
        bootCheckpoint("pressure: \(level.rawValue) (policy \(policy))")
        let engine = engine
        if level == .critical, pressureReduced == false, policy != "warn" {
            pressureReduced = true
            engine.sessionQueue.async { engine.pressureReduce(policy) }
        } else if (level == .nominal || level == .fair), pressureReduced {
            pressureReduced = false
            engine.sessionQueue.async { engine.pressureRestore() }
        }
    }

    // MARK: Background operation

    func enteredBackground() {
        inBackground = true
        bootCheckpoint("scene: background (\(engine.multitaskingStatus), \(background.statusLine), capture running \(engine.session.isRunning))")
        if backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "com.tetherly.dev.camera.background-grace") { [weak self] in
                MainActor.assumeIsolated {
                    bootCheckpoint("scene: background grace expired (PiP \(self?.background.pipActive == true ? "active" : "inactive"))")
                    self?.endBackgroundTask()
                }
            }
        }
        // no multitasking camera access (below iOS 18): keep the link up, pause the stream
        if phase == .running, !engine.session.isMultitaskingCameraAccessSupported {
            KeepAlive.shared.acquire(Self.backgroundKeepAliveOwner, .engine)
            let engine = engine
            engine.sessionQueue.async { engine.pauseForBackground(reason: "app in the background without multitasking camera access") }
        }
        refreshBackgroundStatus()
    }

    /// Kept apart from the module id "camera", whose PiP yield must survive a release.
    static let backgroundKeepAliveOwner = "camera.background"

    func enteredForeground() {
        let wasBackground = inBackground
        inBackground = false
        endBackgroundTask()
        KeepAlive.shared.release(Self.backgroundKeepAliveOwner)
        guard booted else { return }
        if wasBackground { bootCheckpoint("scene: foreground") }
        if !background.audioActive, SettingsEngine.shared.string("app.audioSession") != nil { background.activateAudio() }
        let engine = engine
        engine.sessionQueue.async {
            engine.resetRecoveryBudget()
            engine.resumeAfterBackground(reason: "returned to foreground")
            engine.ensureRunning(reason: "returned to foreground")
        }
        ScreenAwake.shared.set("camera", true)
        refreshBackgroundStatus()
    }

    /// Without app.audioSession iOS can't start PiP by itself (verified): take the pop-out path once.
    @ObservationIgnored private var autoPopOutStarted = false

    func leavingForeground() {
        guard phase == .running, !autoPopOutStarted, !background.pipActive,
              SettingsEngine.shared.string("app.audioSession") == nil,
              SettingsEngine.shared.bool("app.pipAutoStart") == true else { return }
        autoPopOutStarted = true
        bootCheckpoint("scene: leaving the foreground with no audio session; starting PiP through pop-out")
        background.popOut()
    }

    func returnedToForeground() {
        guard autoPopOutStarted else { return }
        autoPopOutStarted = false
        if background.pipActive { background.togglePiP() }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    func refreshBackgroundStatus() {
        var parts = [engine.multitaskingStatus, background.statusLine, inBackground ? "app in background" : "app in foreground"]
        let interruption = engine.interruption
        if let i = interruption { parts.append("interrupted: " + i) }
        backgroundStatus = parts.joined(separator: " · ")
        if cameraPaused != (interruption != nil) { cameraPaused = interruption != nil }
    }

    private func telemetryUpdated(_ snap: TelemetrySnapshot) {
        telemetry = snap
        pollProfileRequest()
        watchdogs(snap)
        refreshBackgroundStatus()
        // During a bench the bench owns the rebuild measurements (it pairs each with its switch).
        if benchStatus == nil, let ms = engine.collectRebuild() { lastRebuildMillis = ms }
        let slices = UInt32(snap.avgSlices.rounded())
        guard slices > 0 else { return }
        let engine = engine
        engine.sessionQueue.async { engine.setMeasuredSlices(slices) }
    }

    func runEncoderBench() {
        guard benchStatus == nil else { return }
        benchStatus = L("camera.bench.encoderStarting")
        let engine = engine
        let aggregator = aggregator
        engine.sessionQueue.async {
            let result = Benchmarks.runEncoder(engine: engine, aggregator: aggregator) { status in
                Task { @MainActor in self.benchStatus = status }
            }
            let setup = engine.encoderSetup
            Task { @MainActor in self.benchFinished(result, setup: setup) }
        }
    }

    private func watchdogs(_ snap: TelemetrySnapshot) {
        guard phase == .running, benchStatus == nil else { return }
        let now = Date()
        if snap.framesTotal != lastFrames {
            lastFrames = snap.framesTotal
            lastFrameAdvance = now
        } else if now.timeIntervalSince(lastFrameAdvance) > 2, engine.interruption == nil {
            lastFrameAdvance = now
            let engine = engine
            engine.sessionQueue.async { engine.ensureRunning(reason: "no frames for 2 s") }
        }
        let failures = snap.submitErrors + snap.encoderErrors
        if failures > lastEncodeFailures {
            let delta = failures - lastEncodeFailures
            lastEncodeFailures = failures
            if delta >= 5 {
                let engine = engine
                engine.sessionQueue.async { engine.recoverEncoder(reason: "\(delta) encoder errors in 0.1 s") }
            }
        }
    }

    func runLatencyBench() {
        guard benchStatus == nil, let base = applied?.selection else { return }
        benchStatus = L("camera.bench.latencyStarting")
        let engine = engine
        let aggregator = aggregator
        let preview = background.renderer
        engine.sessionQueue.async {
            let result = Benchmarks.runLatency(engine: engine, aggregator: aggregator, base: base, preview: preview) { status in
                Task { @MainActor in self.benchStatus = status }
            }
            let setup = engine.encoderSetup
            Task { @MainActor in self.benchFinished(result, setup: setup) }
        }
    }

    func runFPSLadder() {
        guard benchStatus == nil else { return }
        benchStatus = L("camera.bench.fpsLadderStarting")
        let engine = engine
        let aggregator = aggregator
        engine.sessionQueue.async {
            let result = Benchmarks.runLadder(engine: engine, aggregator: aggregator) { status in
                Task { @MainActor in self.benchStatus = status }
            }
            let setup = engine.encoderSetup
            Task { @MainActor in self.benchFinished(result, setup: setup) }
        }
    }

    func runSwitchBench() {
        guard benchStatus == nil else { return }
        benchStatus = L("camera.bench.switchStarting")
        let engine = engine
        engine.sessionQueue.async {
            let result = Benchmarks.runSwitches(engine: engine) { status in
                Task { @MainActor in self.benchStatus = status }
            }
            let setup = engine.encoderSetup
            Task { @MainActor in self.benchFinished(result, setup: setup) }
        }
    }

    func runTransportBench() {
        guard benchStatus == nil else { return }
        benchStatus = L("camera.bench.transportStarting")
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Benchmarks.runTransport { status in
                Task { @MainActor in self.benchStatus = status }
            }
            Task { @MainActor in self.benchFinished(result, setup: nil) }
        }
    }

    private func benchFinished(_ result: String, setup: EncoderSetup?) {
        benchStatus = nil
        if let setup { encoderSetup = setup }
        benchResults.append(result)
        for line in result.split(separator: "\n") { log.info("\(line, privacy: .public)") }
    }

    func applyProfileSelection(reason: String) {
        let s = SettingsEngine.shared
        let current = applied?.selection.deviceID
        let sel = s.lowLatency ? DeviceCatalog.lowLatencySelection(devices, deviceID: current) : DeviceCatalog.defaultSelection(devices)
        guard let sel else { return }
        bootCheckpoint("profile: \(reason): low latency \(s.lowLatency) (\(s.lowLatencyHEVC ? "HEVC" : "H.264")), sensor 120 \(s.bool("exp.sensor120") == true), format \(sel.formatIndex) @\(sel.frameRate.label)")
        let engine = engine
        engine.sessionQueue.async { engine.applySocketSettings() }
        apply(sel)
    }

    /// 0 = the phone's setting, 1 = low latency, 2 = low latency HEVC. Applied only when it changes
    /// what streams, so a computer that sends it on every connect never causes a rebuild loop.
    private func pollProfileRequest() {
        // a rebuild encodes warm-up frames: the request stays latched until the camera is back
        if inBackground && cameraPaused { return }
        var p: UInt32 = 0
        guard cf_transport_take_profile_request(engine.video, &p) else { return }
        let s = SettingsEngine.shared
        var wanted: Int? = p == 0 ? nil : Int(p)
        if wanted == 2, !VideoEncoder.hardwareHEVC {
            bootCheckpoint("profile: computer asked for HEVC but this phone lists no hardware HEVC encoder; using H.264")
            wanted = 1
        }
        let before = (s.lowLatency, s.lowLatencyHEVC)
        s.remoteProfile = wanted
        bootCheckpoint("profile: computer requested \(p)")
        if (s.lowLatency, s.lowLatencyHEVC) != before, phase == .running { applyProfileSelection(reason: "computer request \(p)") }
    }

    private func catalogLoaded(_ devices: [DeviceInfo], absent: [String], partial: Bool = false) {
        self.devices = devices
        absentDeviceTypes = absent
        // the camera and format picked from the PC win; its camera may need the full probe first
        let preference = CapturePreference.load()
        let saved = preference?.selection(in: devices)
        if partial, saved == nil, let preference, !devices.contains(where: { $0.id == preference.deviceID }) {
            bootCheckpoint("catalog: saved camera \(preference.deviceID) not in the first probe; probing all")
            probeFullCatalog(thenApply: true)
            return
        }
        let first = saved ?? (SettingsEngine.shared.lowLatency
            ? DeviceCatalog.lowLatencySelection(devices, deviceID: nil) : DeviceCatalog.defaultSelection(devices))
        guard let sel = first else {
            bootCheckpoint("catalog: no default selection")
            if partial { probeFullCatalog(thenApply: true) } else { phase = .noCamera }
            return
        }
        bootCheckpoint("catalog: default \(sel.deviceID) format \(sel.formatIndex) \(sel.frameRate.label)")
        apply(sel)
        if partial { probeFullCatalog(thenApply: false) }
    }

    private func finishApply(_ result: Result<AppliedState, any Error>, pixelFormats: [OSType], engineSetup: EncoderSetup?) {
        pendingApplies = max(0, pendingApplies - 1)
        bootCheckpoint("finishApply on main")
        let firstApply = outputPixelFormats.isEmpty
        outputPixelFormats = pixelFormats
        switch result {
        case .success(let state):
            applied = state
            encoderSetup = engineSetup
            lastError = nil
            observePressure(deviceID: state.selection.deviceID)
            for w in state.warnings { log.warning("\(w, privacy: .public)") }
        case .failure(let error):
            lastError = error.localizedDescription
            log.error("apply failed: \(error.localizedDescription, privacy: .public)")
        }
        phase = applied == nil ? .noCamera : .running
        ScreenAwake.shared.set("camera", phase == .running && idleTimerWanted)
        // syslog truncates long messages, so the report goes out line by line.
        if firstApply {
            for line in report.split(separator: "\n") { log.info("\(line, privacy: .public)") }
        }
        if let s = encoderSetup {
            log.info("encoder \(s.config.label, privacy: .public) \(s.width)×\(s.height)@\(s.rate.label, privacy: .public) warm-up \(s.warmupMicros.count) frames")
            for p in s.failedProperties { log.warning("encoder property rejected: \(p, privacy: .public)") }
            if let w = s.hardwareWarning { log.warning("encoder: \(w, privacy: .public)") }
            for d in s.diagnostics { log.info("encoder diag: \(d, privacy: .public)") }
        }
    }

    private func observePressure(deviceID: String) {
        guard let device = AVCaptureDevice(uniqueID: deviceID) else { return }
        pressureObservation = device.observe(\.systemPressureState, options: [.initial, .new]) { [weak self] dev, _ in
            let level = dev.systemPressureState.level
            Task { @MainActor in
                // always logged: pressure explains a lower rate in the next run's log
                if self?.pressure != level.rawValue { bootCheckpoint("pressure: system pressure \(level.rawValue), thermal \(ProcessInfo.processInfo.thermalState.name)") }
                self?.pressure = level.rawValue
                self?.pressureChanged(level)
            }
        }
    }
}

extension ProcessInfo.ThermalState {
    var name: String {
        switch self {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }
}
