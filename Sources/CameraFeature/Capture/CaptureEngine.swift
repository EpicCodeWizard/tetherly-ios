import AVFoundation
import CameraRuntime
import CameraSettings
import VideoToolbox
import L10n

struct CaptureSelection: Hashable, Sendable {
    var deviceID: String
    var formatIndex: Int
    var frameRate: FrameRate
    var pixelFormat: OSType
    /// The user confirmed a risky format after the warning (never set by the computer or a fallback).
    var allowRefused = false
}

struct AppliedState: Sendable {
    let selection: CaptureSelection
    let achievedMinFPS: Double
    let achievedMaxFPS: Double
    let pixelFormat: OSType
    let stabilization: String
    let warnings: [String]
    var captureRate: FrameRate? = nil
}

enum CaptureError: LocalizedError {
    case deviceMissing, formatMissing, rateUnsupported(String), cannotAddInput, cannotAddOutput, unstreamable(String)

    var errorDescription: String? {
        switch self {
        case .unstreamable: "This iPhone can't stream that format."
        case .deviceMissing: "Camera not found."
        case .formatMissing: "That format isn't available."
        case .rateUnsupported: "That frame rate isn't available."
        case .cannotAddInput: "Couldn't open the camera."
        case .cannotAddOutput: "Couldn't start the camera."
        }
    }
}

/// Owns the capture session. Everything except the frame callbacks runs on `sessionQueue`.
final class CaptureEngine: @unchecked Sendable {
    let session = AVCaptureSession()
    let sessionQueue = DispatchQueue(label: "com.tetherly.dev.camera.session",
                                     qos: SettingsEngine.shared.string("thr.sessionQueueQoS") == nil ? .userInitiated : SettingsEngine.shared.qos("thr.sessionQueueQoS"))
    private let startQueue = DispatchQueue(label: "com.tetherly.dev.camera.start", qos: .userInitiated)
    let ring: UnsafeMutablePointer<cf_ring>
    let counters: UnsafeMutablePointer<UInt64>
    let video: OpaquePointer

    private let videoQueue = DispatchQueue(label: "com.tetherly.dev.camera.video", qos: SettingsEngine.shared.qos("out.queueQoS"))
    private let output = AVCaptureVideoDataOutput()
    private let sink: VideoSink
    private var input: AVCaptureDeviceInput?

    // Confined to sessionQueue.
    private var encoder: VTCompressionSession?
    private(set) var encoderSetup: EncoderSetup?
    private var encoderConfig = SettingsEngine.shared.encoderConfig()

    func reapplyEncoderSettings() throws {
        guard let device = input?.device, let rate = encoderSetup?.rate else { return }
        try installEncoder(SettingsEngine.shared.encoderConfig(), device: device, rate: rate)
    }
    private var deviceName: [UInt8] = []
    private var measuredSlices: UInt32 = 0

    var onProgress: (@Sendable (String) -> Void)?
    var onEncoderChanged: (@Sendable (EncoderSetup?, String?) -> Void)?
    // Confined to sessionQueue: the format the last setup was for, and whether it hung.
    private var lastSetupRate: FrameRate?
    private var setupHung = false
    private(set) var captureRate: FrameRate? {
        didSet { rateLock.withLock { lockedFPSValue = captureRate?.fps ?? 0 } }
    }
    private let rateLock = NSLock()
    private var lockedFPSValue = 0.0
    var lockedFPS: Double { rateLock.withLock { lockedFPSValue } }
    private var rateReportPending = false

    private let rebuildLock = NSLock()
    private var rebuildGaps: [Double] = []

    init() {
        ring = cf_ring_create(1024)
        counters = cf_counters_create()
        video = cf_video_create(ring, counters)
        sink = VideoSink(video: video)
        VideoEncoder.onAbandonedReturn = { [weak self] in
            guard let self else { return }
            self.sessionQueue.async { self.recoverAfterHang() }
        }
    }

    /// One automatic retry after a hung setup returns; never a loop.
    private func recoverAfterHang() {
        guard setupHung, encoder == nil, let device = input?.device, let rate = lastSetupRate else { return }
        bootCheckpoint("recover: hung setup returned; retrying the encoder once")
        do {
            try installEncoder(encoderConfig, device: device, rate: rate)
            onEncoderChanged?(encoderSetup, nil)
        } catch {
            bootCheckpoint("recover: retry failed: \(error.localizedDescription)")
            onEncoderChanged?(nil, "ENCODER: \(error.localizedDescription)")
        }
    }

    @discardableResult
    func collectRebuild() -> Double? {
        var oldLast: UInt64 = 0, newFirst: UInt64 = 0
        guard cf_video_take_rebuild(video, &oldLast, &newFirst) else { return nil }
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        let ms = oldLast == 0 ? -1 : Double(newFirst &- oldLast) * Double(tb.numer) / Double(tb.denom) / 1e6
        rebuildLock.withLock { rebuildGaps.append(ms) }
        bootCheckpoint(String(format: "REBUILD gap (old last frame sent -> first new IDR sent) %.1f ms%@", ms, oldLast == 0 ? " (nothing sent before the switch)" : ""))
        return ms
    }

    var rebuildLog: [Double] { rebuildLock.withLock { rebuildGaps } }

    private func confirmAfterStreaming(_ key: String) {
        let encodedBefore = cf_counter_load(counters, CF_C_ENC_FRAMES)
        let errorsBefore = cf_counter_load(counters, CF_C_ENC_ERROR) + cf_counter_load(counters, CF_C_ENC_DROPPED)
        sessionQueue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, let s = self.encoderSetup, FormatHealth.key(s.width, s.height, s.rate.fps) == key else { return }
            let encoded = cf_counter_load(self.counters, CF_C_ENC_FRAMES) - encodedBefore
            let errors = cf_counter_load(self.counters, CF_C_ENC_ERROR) + cf_counter_load(self.counters, CF_C_ENC_DROPPED) - errorsBefore
            FormatHealth.finishAttempt()
            let expected = s.rate.fps * 5
            if errors == 0 && Double(encoded) >= expected * 0.9 {
                FormatHealth.record(key, .ok("streamed 5 s after a manual switch, \(encoded) frames"))
            } else {
                FormatHealth.record(key, .failed("encoded \(encoded) of ~\(Int(expected)) frames in 5 s, \(errors) encoder errors/drops"))
            }
        }
    }

    /// sessionQueue only.
    var currentDevice: AVCaptureDevice? { input?.device }
    var hasEncoder: Bool { encoder != nil }

    var availablePixelFormats: [OSType] { output.availableVideoPixelFormatTypes }

    func apply(_ sel: CaptureSelection) throws -> AppliedState {
        guard let device = AVCaptureDevice(uniqueID: sel.deviceID) else { throw CaptureError.deviceMissing }
        guard sel.formatIndex < device.formats.count else { throw CaptureError.formatMissing }
        var format = device.formats[sel.formatIndex]
        var warnings: [String] = []
        // gated sensor-120: binned 120 fps twin; the encoder still runs at the selected 60
        var capture = sel.frameRate
        if SettingsEngine.shared.bool("exp.sensor120") == true {
            if abs(sel.frameRate.fps - 60) > 0.01 {
                warnings.append("Sensor at 120 needs a 60 fps selection; it does nothing at \(sel.frameRate.label) fps")
                SettingsEngine.shared.record("exp.sensor120", "needs a 60 fps selection")
            } else if let twin = Self.sensor120Twin(device, of: format) {
                format = twin
                capture = FrameRate(value: 1, timescale: 120)
                SettingsEngine.shared.record("exp.sensor120", nil)
                bootCheckpoint("engine.apply: sensor 120: binned 120 fps format, every second frame dropped before the encoder")
            } else {
                warnings.append("Sensor at 120: this camera has no binned 120 fps format at this size; the switch does nothing")
                SettingsEngine.shared.record("exp.sensor120", "no binned 120 fps format at this size on this camera")
            }
        }
        let ranges = format.videoSupportedFrameRateRanges
        guard ranges.contains(where: { $0.minFrameRate - 0.001 <= capture.fps && capture.fps <= $0.maxFrameRate + 0.001 }) else {
            throw CaptureError.rateUnsupported(capture.label)
        }

        let newDims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        // refuse before touching camera or encoder: some formats wedge the encoder and reboot the phone.
        // A risky format the user confirmed is tried; one marked failed stays refused until the user clears the mark.
        let override = SettingsEngine.shared.bool("enc.allowRefusedFormats") == true
        let risk = StreamLimits.risk(width: newDims.width, height: newDims.height, fps: sel.frameRate.fps)
        let failed = StreamLimits.failedMark(width: newDims.width, height: newDims.height, fps: sel.frameRate.fps)
        if let reason = failed ?? risk {
            if (failed == nil && sel.allowRefused) || override {
                bootCheckpoint("engine.apply: attempting risky format (\(override ? "enc.allowRefusedFormats" : "user confirmed")): \(reason)")
            } else {
                bootCheckpoint("engine.apply: refused \(newDims.width)x\(newDims.height)@\(sel.frameRate.label): \(reason)")
                throw CaptureError.unstreamable(reason)
            }
        }
        let old = encoderSetup.map { "\($0.width)x\($0.height)@\($0.rate.label)" } ?? "none"
        bootCheckpoint("engine.apply: switch \(old) -> format #\(sel.formatIndex) \(newDims.width)x\(newDims.height) "
                       + "\(CMFormatDescriptionGetMediaSubType(format.formatDescription).fourCC)@\(sel.frameRate.label), "
                       + "running \(session.isRunning), client \(cf_video_connected(video)), \(encoderCounters())")
        // Untested formats are recorded as "being tried" first, so a crash still marks them failed.
        let healthKey = FormatHealth.key(newDims.width, newDims.height, sel.frameRate.fps)
        let untested: Bool
        if case .ok? = FormatHealth.status(healthKey) { untested = false } else { untested = true }
        if untested { FormatHealth.beginAttempt(healthKey) }

        // retire the old encoder before the format changes (a stale frame hit it once on 720p -> 4K)
        if encoder != nil {
            bootCheckpoint("engine.apply: retiring the old encoder before reconfiguring the camera")
            swapEncoder(nil)
        }
        let tc0 = Date()
        session.beginConfiguration()
        let pixelFormat: OSType
        do {
            pixelFormat = try configure(device: device, format: format, sel: sel, capture: capture, warnings: &warnings)
            bootCheckpoint("engine.apply: commitConfiguration begin")
            session.commitConfiguration()
        } catch {
            session.commitConfiguration()
            if untested { FormatHealth.finishAttempt() }
            if let previous = encoderSetup, let current = input?.device {
                try? installEncoder(encoderConfig, device: current, rate: previous.rate)
            }
            throw error
        }
        bootCheckpoint(String(format: "engine.apply: commitConfiguration done in %.0f ms, %@", Date().timeIntervalSince(tc0) * 1000, encoderCounters()))

        var minFPS = 1 / device.activeVideoMaxFrameDuration.seconds
        var maxFPS = 1 / device.activeVideoMinFrameDuration.seconds
        if device.activeVideoMinFrameDuration != capture.duration
            || device.activeVideoMaxFrameDuration != capture.duration {
            warnings.append(String(format: "Requested %@ fps but device reports %.3f to %.3f; re-applied", capture.label, minFPS, maxFPS))
            try device.lockForConfiguration()
            device.activeVideoMinFrameDuration = capture.duration
            device.activeVideoMaxFrameDuration = capture.duration
            device.unlockForConfiguration()
            minFPS = 1 / device.activeVideoMaxFrameDuration.seconds
            maxFPS = 1 / device.activeVideoMinFrameDuration.seconds
        }
        captureRate = capture
        rateReportPending = true
        observeDurations(device)
        // sensor 120, encoder 60: frames within 15 ms of the last encoded one are dropped
        cf_video_set_min_interval(video, capture.fps > sel.frameRate.fps + 0.01 ? 15_000 : 0)

        let stab = output.connection(with: .video)?.activeVideoStabilizationMode.name ?? "n/a"
        // app.parallelStart: the old encoder is already retired, so there is still only one session
        let starting = DispatchGroup()
        if SettingsEngine.shared.bool("app.parallelStart") == true, wanted, !session.isRunning, !session.inputs.isEmpty {
            bootCheckpoint("engine.apply: starting the camera while the encoder is built (app.parallelStart)")
            cf_counter_add(counters, CF_C_GENERATION, 1)
            startQueue.async(group: starting) { [self] in session.startRunning() }
        }
        bootCheckpoint("engine.apply: capture configured, installing encoder")
        defer {
            if starting.wait(timeout: .now() + 10) == .timedOut { bootCheckpoint("engine.apply: camera start still running after 10 s") }
            sessionQueue.async { [weak self] in self?.registerLiveObjects() }
        }
        do {
            onProgress?(L("camera.loading.preparingEncoder"))
            try installEncoder(encoderConfig, device: device, rate: sel.frameRate)
            if untested { confirmAfterStreaming(healthKey) }
        } catch {
            if untested {
                FormatHealth.finishAttempt()
                FormatHealth.record(healthKey, .failed("encoder setup failed: \(error.localizedDescription)"))
            }
            bootCheckpoint("engine.apply: encoder failed: \(error.localizedDescription)")
            // no silent fallback: without the hardware encoder nothing streams
            swapEncoder(nil)
            encoderSetup = nil
            warnings.append("ENCODER: \(error.localizedDescription)")
        }
        cf_counter_add(counters, CF_C_GENERATION, 1)
        var applied = sel
        applied.pixelFormat = pixelFormat
        return AppliedState(
            selection: applied, achievedMinFPS: minFPS, achievedMaxFPS: maxFPS,
            pixelFormat: pixelFormat, stabilization: stab, warnings: warnings, captureRate: capture
        )
    }

    /// Runs between beginConfiguration and commitConfiguration.
    private func configure(device: AVCaptureDevice, format: AVCaptureDevice.Format, sel: CaptureSelection, capture: FrameRate,
                           warnings: inout [String]) throws -> OSType {
        let settings = SettingsEngine.shared
        let sensorStage = settings.llOn("ll.sensorStage")
        // wide color auto-config stays off, otherwise the session overrides activeColorSpace
        settings.applySession(session)
        if !session.isMultitaskingCameraAccessSupported {
            warnings.append("Multitasking camera access not supported here (needs iOS 18+ and the voip background mode): the camera pauses while you are in another app and resumes when you come back")
        }

        if let input, input.device.uniqueID != device.uniqueID {
            Self.torchOff(input.device)
            session.removeInput(input)
            self.input = nil
        }
        if input == nil {
            let newInput = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(newInput) else { throw CaptureError.cannotAddInput }
            session.addInput(newInput)
            input = newInput
        }
        if session.outputs.isEmpty {
            output.setSampleBufferDelegate(sink, queue: videoQueue)
            guard session.canAddOutput(output) else { throw CaptureError.cannotAddOutput }
            session.addOutput(output)
        }
        settings.applyOutput(output)
        if sensorStage { output.alwaysDiscardsLateVideoFrames = true }

        var pixelFormat = sel.pixelFormat
        if sensorStage {
            pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        } else if let fourCC = settings.string("out.pixelFormat"), fourCC.utf8.count == 4 {
            pixelFormat = fourCC.utf8.reduce(0) { ($0 << 8) | OSType($1) }
        }
        if !output.availableVideoPixelFormatTypes.contains(pixelFormat) {
            warnings.append("\(pixelFormat.fourCC) not offered by the output; using 420v")
            pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat]
        if pixelFormat != CMFormatDescriptionGetMediaSubType(format.formatDescription) {
            warnings.append("Output \(pixelFormat.fourCC) differs from sensor format: AVFoundation converts every frame")
        }

        // Frame durations only stick when set after the input is attached; see the readback below.
        try device.lockForConfiguration()
        device.activeFormat = format
        device.activeVideoMinFrameDuration = capture.duration
        device.activeVideoMaxFrameDuration = capture.duration
        settings.applyDevice(device)
        if sensorStage { Self.applyLowLatencySensor(device, warnings: &warnings) }
        if capture.fps > 60.01 { Self.capExposure(device, to: capture) }
        if device.activeVideoMinFrameDuration != capture.duration || device.activeVideoMaxFrameDuration != capture.duration {
            device.activeVideoMinFrameDuration = capture.duration
            device.activeVideoMaxFrameDuration = capture.duration
        }
        device.unlockForConfiguration()

        if let conn = output.connection(with: .video) {
            settings.applyConnection(conn)
            if sensorStage, conn.isVideoStabilizationSupported, conn.preferredVideoStabilizationMode != .off {
                conn.preferredVideoStabilizationMode = .off
            }
        }
        return pixelFormat
    }

    private func registerLiveObjects() {
        guard let input else { return }
        let settings = SettingsEngine.shared
        if let conn = output.connection(with: .video) { settings.registerObjC(target: "connection", object: conn, perDevice: false) }
        settings.registerObjC(target: "device", object: input.device, perDevice: true)
        settings.registerObjC(target: "session", object: session, perDevice: false)
        settings.registerObjC(target: "output", object: output, perDevice: false)
        settings.registerObjC(target: "input", object: input, perDevice: false)
        settings.registerObjC(target: "format", object: input.device.activeFormat, perDevice: false)
    }

    // MARK: Frame-rate lock

    private var durationObservations: [NSKeyValueObservation] = []
    private var observedDeviceID: String?
    private var lastRelockLog = Date.distantPast

    private func observeDurations(_ device: AVCaptureDevice) {
        guard observedDeviceID != device.uniqueID else { return }
        observedDeviceID = device.uniqueID
        let handler: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.sessionQueue.async { self.enforceRate(reason: "changed while running") }
        }
        durationObservations = [
            device.observe(\.activeVideoMinFrameDuration, options: [.new]) { _, _ in handler() },
            device.observe(\.activeVideoMaxFrameDuration, options: [.new]) { _, _ in handler() },
        ]
    }

    /// Leaves them alone under dev.frameRateOverride. sessionQueue only.
    @discardableResult
    func enforceRate(reason: String) -> Bool {
        guard let rate = captureRate, let device = input?.device,
              SettingsEngine.shared.double("dev.frameRateOverride", device: device.uniqueID) == nil else { return false }
        let minD = device.activeVideoMinFrameDuration, maxD = device.activeVideoMaxFrameDuration
        guard minD != rate.duration || maxD != rate.duration else { return false }
        guard (try? device.lockForConfiguration()) != nil else { return false }
        device.activeVideoMinFrameDuration = rate.duration
        device.activeVideoMaxFrameDuration = rate.duration
        device.unlockForConfiguration()
        cf_counter_add(counters, CF_C_DURATION_RELOCKS, 1)
        // at most once a second, or something fighting the lock floods the log
        if Date().timeIntervalSince(lastRelockLog) > 1 {
            lastRelockLog = Date()
            bootCheckpoint(String(format: "capture: frame durations moved (%@): min %.4f max %.4f s; locked to %@ fps again (%llu so far)",
                                  reason, minD.seconds, maxD.seconds, rate.label, cf_counter_load(counters, CF_C_DURATION_RELOCKS)))
        }
        return true
    }

    func applyEncoderGate() {
        let s = SettingsEngine.shared
        let limit = EncoderGate.limit(setting: s.int("enc.maxInFlight"), lowLatency: s.llOn("ll.encoderBacklog"))
        cf_video_set_max_inflight(video, UInt32(limit))
    }

    static func sensor120Twin(_ device: AVCaptureDevice, of format: AVCaptureDevice.Format) -> AVCaptureDevice.Format? {
        let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let sub = CMFormatDescriptionGetMediaSubType(format.formatDescription)
        return device.formats.first { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return d.width == dims.width && d.height == dims.height && CMFormatDescriptionGetMediaSubType(f.formatDescription) == sub
                && f.isVideoBinned && f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 120.001 && $0.maxFrameRate >= 119.999 }
        }
    }

    static func applyLowLatencySensor(_ device: AVCaptureDevice, warnings: inout [String]) {
        let f = device.activeFormat
        if f.isVideoHDRSupported {
            device.automaticallyAdjustsVideoHDREnabled = false
            device.isVideoHDREnabled = false
        }
        if device.isLowLightBoostSupported { device.automaticallyEnablesLowLightBoostWhenAvailable = false }
        device.setAutoVideoFrameRate(false)
        if f.isCenterStageSupported {
            if AVCaptureDevice.centerStageControlMode == .user { AVCaptureDevice.centerStageControlMode = .cooperative }
            if AVCaptureDevice.isCenterStageEnabled { AVCaptureDevice.isCenterStageEnabled = false }
        }
        if device.isPortraitEffectActive { warnings.append("Portrait effect is on (Control Center); it adds delay") }
        if device.isStudioLightActive { warnings.append("Studio light is on (Control Center); it adds delay") }
        if device.backgroundReplacementOn { warnings.append("Background replacement is on (Control Center); it adds delay") }
    }

    static func capExposure(_ device: AVCaptureDevice, to rate: FrameRate) {
        let f = device.activeFormat
        let cap = min(max(rate.duration.seconds, f.minExposureDuration.seconds), f.maxExposureDuration.seconds)
        if device.exposureMode == .autoExpose || device.exposureMode == .continuousAutoExposure {
            device.activeMaxExposureDuration = CMTime(seconds: cap, preferredTimescale: 1_000_000)
        }
    }

    func reportSessionStart(reason: String) {
        guard rateReportPending, let device = input?.device else { return }
        rateReportPending = false
        // startRunning may reset the durations on some formats; put them back if it did.
        if let rate = captureRate,
           device.activeVideoMinFrameDuration != rate.duration || device.activeVideoMaxFrameDuration != rate.duration {
            bootCheckpoint(String(format: "capture: durations moved after start (min %.4f max %.4f s); re-locking to %@ fps",
                                  device.activeVideoMinFrameDuration.seconds, device.activeVideoMaxFrameDuration.seconds, rate.label))
            if (try? device.lockForConfiguration()) != nil {
                device.activeVideoMinFrameDuration = rate.duration
                device.activeVideoMaxFrameDuration = rate.duration
                device.unlockForConfiguration()
            }
        }
        let f = device.activeFormat
        let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        let ranges = f.videoSupportedFrameRateRanges.map { String(format: "%g-%g", $0.minFrameRate, $0.maxFrameRate) }.joined(separator: ",")
        let autoFR = device.autoVideoFrameRateEnabled.map { "\($0)" } ?? "n/a"
        bootCheckpoint(String(format: "capture: session start (%@): activeVideoMinFrameDuration %lld/%d (%.3f fps) activeVideoMaxFrameDuration %lld/%d (%.3f fps)",
                              reason, device.activeVideoMinFrameDuration.value, device.activeVideoMinFrameDuration.timescale,
                              1 / device.activeVideoMinFrameDuration.seconds, device.activeVideoMaxFrameDuration.value,
                              device.activeVideoMaxFrameDuration.timescale, 1 / device.activeVideoMaxFrameDuration.seconds))
        bootCheckpoint("capture: active format \(dims.width)x\(dims.height) \(CMFormatDescriptionGetMediaSubType(f.formatDescription).fourCC) ranges \(ranges) binned \(f.isVideoBinned) "
                       + "hdr \(f.isVideoHDRSupported ? "\(device.isVideoHDREnabled)" : "n/a") lowLightBoost \(device.isLowLightBoostEnabled) autoFrameRate \(autoFR) "
                       + "stabilization \(output.connection(with: .video)?.activeVideoStabilizationMode.name ?? "n/a") discardLate \(output.alwaysDiscardsLateVideoFrames) "
                       + "multitasking \(session.isMultitaskingCameraAccessEnabled) profile \(SettingsEngine.shared.activeProfileCode)")
        let ids: [Int32] = [CF_C_FRAMES, CF_C_DROP_LATE, CF_C_DROP_OUT_OF_BUFFERS, CF_C_DROP_DISCONTINUITY, CF_C_DROP_OTHER, CF_C_ENC_FRAMES, CF_C_DECIMATED,
                            CF_C_INFLIGHT_SKIP, CF_C_DURATION_RELOCKS]
        let before = ids.map { cf_counter_load(counters, $0) }
        let t0 = DispatchTime.now()
        sessionQueue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            let secs = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e9
            let d = zip(ids, before).map { cf_counter_load(self.counters, $0.0) - $0.1 }
            let delivered = Double(d[0])
            bootCheckpoint(String(format: "capture: first second: %.0f frames delivered in %.3f s (%.2f fps, mean interval %.2f ms), dropped late %llu, out of buffers %llu, discontinuity %llu, other %llu; encoded %llu, decimated %llu, in-flight skips %llu, duration relocks %llu",
                                  delivered, secs, delivered / secs, delivered > 0 ? secs * 1000 / delivered : 0,
                                  d[1], d[2], d[3], d[4], d[5], d[6], d[7], d[8]))
        }
    }

    func reapplyDeviceSettings() {
        guard let device = input?.device else { return }
        do {
            try device.lockForConfiguration()
            SettingsEngine.shared.applyDevice(device)
            if SettingsEngine.shared.llOn("ll.sensorStage") {
                var ignored: [String] = []
                Self.applyLowLatencySensor(device, warnings: &ignored)
            }
            if let rate = captureRate {
                if rate.fps > 60.01 { Self.capExposure(device, to: rate) }
                if SettingsEngine.shared.lowLatency || rate.fps > 60.01
                    || SettingsEngine.shared.double("dev.frameRateOverride", device: device.uniqueID) == nil,
                   device.activeVideoMinFrameDuration != rate.duration || device.activeVideoMaxFrameDuration != rate.duration {
                    device.activeVideoMinFrameDuration = rate.duration
                    device.activeVideoMaxFrameDuration = rate.duration
                }
            }
            device.unlockForConfiguration()
        } catch {
            bootCheckpoint("settings: lockForConfiguration failed: \(error.localizedDescription)")
        }
    }

    func reapplySessionSettings() {
        let settings = SettingsEngine.shared
        session.beginConfiguration()
        settings.applySession(session)
        settings.applyOutput(output)
        let sensorStage = settings.llOn("ll.sensorStage")
        if sensorStage { output.alwaysDiscardsLateVideoFrames = true }
        if let conn = output.connection(with: .video) {
            settings.applyConnection(conn)
            if sensorStage, conn.isVideoStabilizationSupported { conn.preferredVideoStabilizationMode = .off }
        }
        session.commitConfiguration()
        reapplyDeviceSettings()
    }

    func installEncoder(_ config: EncoderConfig, device: AVCaptureDevice, rate: FrameRate) throws {
        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        lastSetupRate = rate
        // no PC reads frames: no encoder; demandStarted builds it from what was asked last
        guard wanted else {
            encoderConfig = config
            bootCheckpoint("installEncoder: no PC is reading; kept for the next start (\(dims.width)x\(dims.height)@\(rate.label))")
            return
        }
        // never two encode sessions at once: reported to kernel-panic iOS 26 (FB23045975)
        if encoder != nil {
            bootCheckpoint("installEncoder: invalidating the old session before creating a new one")
            swapEncoder(nil)
        }
        bootCheckpoint("installEncoder: building \(dims.width)x\(dims.height)@\(rate.label), \(encoderCounters())")
        let made: (VTCompressionSession, EncoderSetup)
        do {
            made = try VideoEncoder.make(
                config, width: dims.width, height: dims.height, rate: rate,
                colorSpace: device.activeColorSpace, video: video
            )
            setupHung = false
        } catch {
            if case EncoderError.setupHung = error { setupHung = true }
            throw error
        }
        let (session, setup) = made
        bootCheckpoint("installEncoder: encoder built, publishing stream info")
        let previous = encoderSetup
        let formatMoved = previous.map {
            $0.width != setup.width || $0.height != setup.height || $0.rate != setup.rate || $0.config.profile != setup.config.profile
                || $0.config.codec != setup.config.codec || $0.config.lowLatency != setup.config.lowLatency
        } ?? false
        publishInfo(setup, announce: formatMoved)
        if formatMoved {
            let deadline = DispatchTime.now() + .milliseconds(100)
            while !cf_transport_announced(video) && DispatchTime.now() < deadline { usleep(500) }
        }
        bootCheckpoint("installEncoder: swapping session on the video queue")
        applyEncoderGate()
        swapEncoder(session, width: setup.width, height: setup.height, codec: setup.config.codec)
        bootCheckpoint("installEncoder: swapped, \(encoderCounters())")
        encoderConfig = config
        encoderSetup = setup
        let settings = SettingsEngine.shared
        settings.registerVT(setup.supportedKeys)
        for (id, err) in setup.settingResults { settings.record(id, err) }
    }

    func reconfigureEncoder(_ config: EncoderConfig) throws -> EncoderSetup? {
        guard let device = input?.device, let rate = encoderSetup?.rate else { return nil }
        try installEncoder(config, device: device, rate: rate)
        cf_counter_add(counters, CF_C_GENERATION, 1)
        return encoderSetup
    }

    private func swapEncoder(_ new: VTCompressionSession?, width: Int32 = 0, height: Int32 = 0, codec: VideoCodec = .h264) {
        let old = encoder
        let video = video
        bootCheckpoint("swap: waiting for the video queue (old \(old != nil), new \(new != nil) \(width)x\(height))")
        videoQueue.sync {
            cf_video_set_session(video, nil, 0, 0)
            if let old {
                bootCheckpoint("swap: CompleteFrames(old) begin")
                let st = VTCompressionSessionCompleteFrames(old, untilPresentationTimeStamp: .invalid)
                bootCheckpoint("swap: CompleteFrames(old) returned \(st)")
            }
            cf_video_set_codec(video, codec.wireCode)
            cf_video_set_session(video, new, UInt32(width), UInt32(height))
            cf_video_request_idr(video)
        }
        if let old {
            bootCheckpoint("swap: Invalidate(old) begin")
            VTCompressionSessionInvalidate(old)
            bootCheckpoint("swap: Invalidate(old) done")
        }
        encoder = new
    }

    static func qosClass(_ name: String?) -> UInt32 {
        switch name {
        case "background": return QOS_CLASS_BACKGROUND.rawValue
        case "utility": return QOS_CLASS_UTILITY.rawValue
        case "userInitiated": return QOS_CLASS_USER_INITIATED.rawValue
        case "userInteractive": return QOS_CLASS_USER_INTERACTIVE.rawValue
        case "default": return QOS_CLASS_DEFAULT.rawValue
        default: return 0  // not set: leave the thread's QoS alone
        }
    }

    func applySocketSettings() {
        var opts = SettingsEngine.shared.sockOpts()
        cf_transport_set_options(video, &opts)
        var results = [Int32](repeating: -1, count: 14)
        cf_transport_option_results(video, &results)
        let ids = ["sock.nodelay", "sock.sndbuf", "sock.rcvbuf", "sock.notsentLowat", "sock.serviceType",
                   "sock.keepalive", "sock.keepidle", "sock.keepintvl", "sock.keepcnt"]
        for (i, id) in ids.enumerated() where results[i] > 0 {
            SettingsEngine.shared.record(id, "setsockopt errno \(results[i]) (\(String(cString: strerror(results[i]))))")
        }
    }

    func applyThreadSettings() {
        let s = SettingsEngine.shared
        cf_video_set_flush(video, s.bool("enc.flushEachFrame") ?? false)
        applyEncoderGate()
        if let (p, c, k, pre) = s.rtPolicy("thr.transportRT") { cf_transport_set_rt_policy(video, p, c, k, pre) }
        if let importance = s.int("thr.transportPrecedence") { cf_transport_set_precedence(video, Int32(clamping: importance)) }
        if let (p, c, k, pre) = s.rtPolicy("thr.captureRT") { cf_video_request_thread_rt(video, 0, p, c, k, pre) }
        if let (p, c, k, pre) = s.rtPolicy("thr.encoderRT") { cf_video_request_thread_rt(video, 1, p, c, k, pre) }
    }

    var threadPolicyResults: String {
        "transport \(cf_transport_policy_result(video)), capture \(cf_video_thread_policy_result(video, 0)), encoder \(cf_video_thread_policy_result(video, 1)) (0 = KERN_SUCCESS, -1 = not applied)"
    }

    private func encoderCounters() -> String {
        var mw: UInt32 = 0, mh: UInt32 = 0, mn: UInt64 = 0
        cf_video_mismatch(video, &mw, &mh, &mn)
        var iw: UInt32 = 0, ih: UInt32 = 0, inn: UInt64 = 0
        cf_video_idle_frames(video, &iw, &ih, &inn)
        let c = { (i: Int32) in cf_counter_load(self.counters, i) }
        return "mismatch \(mn) (last \(mw)x\(mh)), idle \(inn) (last \(iw)x\(ih)), submitErr \(c(CF_C_ENC_SUBMIT_ERR)) encErr \(c(CF_C_ENC_ERROR)) encDrop \(c(CF_C_ENC_DROPPED))"
    }

    func startTransport(deviceName: String) -> Int32 {
        self.deviceName = Array(deviceName.utf8)
        let settings = SettingsEngine.shared
        var opts = settings.sockOpts()
        cf_transport_set_options(video, &opts)
        cf_transport_set_qos(video, Self.qosClass(settings.string("thr.transportQoS")))
        applyThreadSettings()
        return cf_transport_start(video)
    }

    func setMeasuredSlices(_ n: UInt32) {
        guard n != measuredSlices, let setup = encoderSetup else { return }
        measuredSlices = n
        publishInfo(setup, announce: false)
    }

    private func publishInfo(_ setup: EncoderSetup, announce: Bool) {
        var info = cf_stream_info()
        info.codec = setup.config.codec.wireCode
        info.profile = setup.wireProfile
        info.caps = UInt8(CF_CAP_SET_PROFILE) | (VideoEncoder.hardwareHEVC ? UInt8(CF_CAP_HEVC) : 0)
        info.active_profile = setup.config.lowLatency ? (setup.config.codec == .hevc ? 2 : 1) : 0
        info.level = 0  // filled from the live SPS by the transport
        info.width = UInt32(setup.width)
        info.height = UInt32(setup.height)
        info.fps_num = UInt32(setup.rate.timescale)
        info.fps_den = UInt32(setup.rate.value)
        info.slices_per_frame = measuredSlices > 0 ? measuredSlices : UInt32(setup.config.targetSlices)
        cf_transport_set_info(video, &info, deviceName, UInt32(deviceName.count), announce)
    }

    // MARK: Background operation

    func setPreview(_ renderer: PreviewRenderer?) { sink.preview = renderer }

    var multitaskingStatus: String {
        "multitasking camera \(session.isMultitaskingCameraAccessSupported ? (session.isMultitaskingCameraAccessEnabled ? "on" : "supported, off") : "NOT supported")"
    }

    var interruption: String? { stateLock.withLock { interruptionText } }
    private let stateLock = NSLock()
    private var interruptionText: String?
    private var lastInterruptionReason = 0
    private var sessionObservers: [NSObjectProtocol] = []
    private var lastEncoderRecovery = Date.distantPast
    private var encoderRecoveries = 0

    func installSessionObservers() {
        guard sessionObservers.isEmpty else { return }
        let nc = NotificationCenter.default
        sessionObservers.append(nc.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] note in
            let raw = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int ?? -1
            let text: String
            switch AVCaptureSession.InterruptionReason(rawValue: raw) {
            case .videoDeviceNotAvailableInBackground: text = "camera paused: app in background without multitasking camera access"
            case .videoDeviceInUseByAnotherClient: text = "camera taken by another app (Camera, FaceTime…); resumes when it lets go"
            case .videoDeviceNotAvailableWithMultipleForegroundApps: text = "camera paused: multiple foreground apps"
            case .videoDeviceNotAvailableDueToSystemPressure: text = "camera paused: thermal/system pressure"
            case .audioDeviceInUseByAnotherClient: text = "audio device in use by another app"
            default: text = "camera interrupted (reason \(raw))"
            }
            self?.stateLock.withLock {
                self?.interruptionText = text
                self?.lastInterruptionReason = raw
            }
            bootCheckpoint("capture: interrupted, reason \(raw): \(text)")
            if raw == AVCaptureSession.InterruptionReason.videoDeviceNotAvailableInBackground.rawValue, let engine = self {
                engine.sessionQueue.async { engine.pauseForBackground(reason: "capture interrupted in the background") }
            }
        })
        sessionObservers.append(nc.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
            guard let self else { return }
            let reason = self.stateLock.withLock { () -> Int in
                self.interruptionText = nil
                return self.lastInterruptionReason
            }
            bootCheckpoint("capture: interruption ended (was reason \(reason))")
            self.sessionQueue.async {
                // a background pause can invalidate the VideoToolbox session (-12903): check it before frames flow
                if reason == AVCaptureSession.InterruptionReason.videoDeviceNotAvailableInBackground.rawValue {
                    self.resumeAfterBackground(reason: "background interruption ended")
                }
                self.start()
                self.enforceRate(reason: "interruption ended")
            }
        })
        // every start path (parallel start, interruption ended, runtime error) and every stop
        for name in [AVCaptureSession.didStartRunningNotification, AVCaptureSession.didStopRunningNotification] {
            sessionObservers.append(nc.addObserver(forName: name, object: session, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.sessionQueue.async { self.torchFollowSession() }
            })
        }
        sessionObservers.append(nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
            guard let self else { return }
            let err = note.userInfo?[AVCaptureSessionErrorKey] as? AVError
            bootCheckpoint("capture: runtime error \(err.map { "\($0.code.rawValue) \($0.localizedDescription)" } ?? "unknown"); restarting")
            self.stateLock.withLock { self.interruptionText = "capture error \(err?.code.rawValue ?? -1); restarting" }
            // in the background a restart only works with multitasking camera access
            self.sessionQueue.async {
                if err?.code == .mediaServicesWereReset { self.recoverEncoder(reason: "media services were reset") }
                if !self.session.isRunning, !self.session.inputs.isEmpty { self.startRunning(reason: "runtime error") }
                bootCheckpoint("capture: after runtime error, running \(self.session.isRunning)")
            }
        })
    }

    /// At most once every 2 s and 5 times in total, so a persistent failure can't loop.
    /// sessionQueue only.
    func recoverEncoder(reason: String) {
        // no session work in the background: resumeAfterBackground does the one check on return
        if pausedForBackground {
            bootCheckpoint("encoder: recovery (\(reason)) skipped while paused in the background")
            return
        }
        guard Date().timeIntervalSince(lastEncoderRecovery) > 2, encoderRecoveries < 5,
              let device = input?.device, let rate = encoderSetup?.rate ?? lastSetupRate else { return }
        lastEncoderRecovery = Date()
        encoderRecoveries += 1
        bootCheckpoint("encoder: recovering (\(reason)), attempt \(encoderRecoveries)/5")
        do {
            try installEncoder(encoderConfig, device: device, rate: rate)
            onEncoderChanged?(encoderSetup, nil)
        } catch {
            bootCheckpoint("encoder: recovery failed: \(error.localizedDescription)")
            onEncoderChanged?(nil, "ENCODER: \(error.localizedDescription)")
        }
    }

    /// sessionQueue only.
    func resetRecoveryBudget() { encoderRecoveries = 0 }

    // Confined to sessionQueue: the camera stopped in the background and the encoder needs one check.
    private(set) var pausedForBackground = false

    /// sessionQueue only. Tells the computer; nothing is encoded until the app returns.
    func pauseForBackground(reason: String) {
        cf_transport_set_state(video, UInt32(CF_STREAM_STATE_PAUSED), UInt32(CF_PAUSE_REASON_BACKGROUND))
        guard !pausedForBackground else { return }
        pausedForBackground = true
        bootCheckpoint("background: camera paused (\(reason)); the computer was told, no frames are encoded")
    }

    /// sessionQueue only. One check of the live session, at most one rebuild, then a keyframe. Never loops.
    func resumeAfterBackground(reason: String) {
        cf_transport_set_state(video, UInt32(CF_STREAM_STATE_STREAMING), UInt32(CF_PAUSE_REASON_NONE))
        guard pausedForBackground else { return }
        pausedForBackground = false
        // keeps the error watchdog from rebuilding right behind this check
        lastEncoderRecovery = Date()
        guard let session = encoder else {
            bootCheckpoint("background: resumed (\(reason)) with no encoder session; nothing to check")
            return
        }
        let st = VTCompressionSessionPrepareToEncodeFrames(session)
        guard st == kVTInvalidSessionErr else {
            bootCheckpoint("background: resumed (\(reason)), encoder session ok (status \(st)); forcing a keyframe")
            cf_video_request_idr(video)
            return
        }
        guard let device = input?.device, let rate = encoderSetup?.rate ?? lastSetupRate else {
            bootCheckpoint("background: encoder session invalidated (-12903) and no format to rebuild it with")
            onEncoderChanged?(nil, "ENCODER: the session was invalidated in the background")
            return
        }
        bootCheckpoint("background: encoder session invalidated (-12903); rebuilding it once")
        do {
            // installEncoder tears the old session down before it creates the new one, and forces a keyframe
            try installEncoder(encoderConfig, device: device, rate: rate)
            onEncoderChanged?(encoderSetup, nil)
        } catch {
            bootCheckpoint("background: encoder rebuild failed, stopping: \(error.localizedDescription)")
            onEncoderChanged?(nil, "ENCODER: \(error.localizedDescription)")
        }
    }

    // MARK: System-pressure policy (app.pressurePolicy; off by default)

    private var pressureSaved: (rate: FrameRate, config: EncoderConfig)?

    func pressureReduce(_ policy: String) {
        guard pressureSaved == nil, let device = input?.device, let rate = encoderSetup?.rate else { return }
        pressureSaved = (rate, encoderConfig)
        do {
            if policy == "fps", rate.fps > 30.5 {
                let low = FrameRate(value: 1, timescale: 30)
                try device.lockForConfiguration()
                device.activeVideoMinFrameDuration = low.duration
                device.activeVideoMaxFrameDuration = low.duration
                device.unlockForConfiguration()
                cf_video_set_min_interval(video, 0)
                captureRate = low
                try installEncoder(encoderConfig, device: device, rate: low)
                bootCheckpoint("pressure: critical -> 30 fps")
            } else if policy == "bitrate" {
                var c = encoderConfig
                c.bitRate1080p60 /= 2
                try installEncoder(c, device: device, rate: rate)
                bootCheckpoint("pressure: critical -> half bitrate")
            }
        } catch {
            bootCheckpoint("pressure: reduce failed: \(error.localizedDescription)")
        }
    }

    func pressureRestore() {
        guard let saved = pressureSaved, let device = input?.device else { return }
        pressureSaved = nil
        do {
            try device.lockForConfiguration()
            device.activeVideoMinFrameDuration = saved.rate.duration
            device.activeVideoMaxFrameDuration = saved.rate.duration
            device.unlockForConfiguration()
            captureRate = saved.rate
            try installEncoder(saved.config, device: device, rate: saved.rate)
            bootCheckpoint("pressure: restored \(saved.rate.label) fps / \(saved.config.bitRate1080p60 / 1_000_000) Mbps")
        } catch {
            bootCheckpoint("pressure: restore failed: \(error.localizedDescription)")
        }
    }

    func ensureRunning(reason: String) {
        guard !session.inputs.isEmpty, !session.isRunning, !session.isInterrupted else { return }
        bootCheckpoint("capture: not running (\(reason)); starting")
        startRunning(reason: reason)
    }

    func start() {
        guard !session.isRunning, !session.inputs.isEmpty else { return }
        startRunning(reason: "start")
    }

    // MARK: On demand

    /// sessionQueue only. False while no PC reads frames: nothing may start the camera then.
    private(set) var wanted = false

    /// sessionQueue only. A PC opened the camera: the encoder (if it was stopped) is built once,
    /// then capture starts. A failed build is reported, never retried here.
    func demandStarted() {
        wanted = true
        if encoder == nil, let device = input?.device, let rate = lastSetupRate {
            do {
                try installEncoder(encoderConfig, device: device, rate: rate)
                onEncoderChanged?(encoderSetup, nil)
            } catch {
                bootCheckpoint("on demand: encoder build failed, not retrying: \(error.localizedDescription)")
                onEncoderChanged?(nil, "ENCODER: \(error.localizedDescription)")
            }
        }
        if !session.isRunning, !session.inputs.isEmpty { startRunning(reason: "a PC is reading") }
    }

    /// sessionQueue only. The last PC stopped reading: capture stops and the encoder session is
    /// invalidated, so neither the camera nor the encoder runs while nobody watches.
    func demandEnded() {
        wanted = false
        torchFollowSession(running: false)
        if session.isRunning { session.stopRunning() }
        if encoder != nil { swapEncoder(nil) }
        bootCheckpoint("on demand: no PC is reading; camera and encoder stopped")
    }

    /// Every start rechecks the durations and logs the first-second report. sessionQueue only.
    private func startRunning(reason: String) {
        guard wanted else {
            bootCheckpoint("capture: not started (\(reason)); no PC is reading")
            return
        }
        cf_counter_add(counters, CF_C_GENERATION, 1)
        session.startRunning()
        enforceRate(reason: "after start (\(reason))")
        rateReportPending = true
        reportSessionStart(reason: reason)
    }

    func stop() {
        torchFollowSession(running: false)
        if session.isRunning { session.stopRunning() }
    }

    // MARK: Torch

    /// sessionQueue only. The torch is lit only while the session runs and is turned off (and
    /// forgotten) when it stops, so every camera start begins with it off.
    func torchFollowSession(running: Bool? = nil) {
        let isRunning = running ?? session.isRunning
        SettingsEngine.shared.torchSessionRunning = isRunning
        guard let device = input?.device, device.hasTorch else { return }
        // the flashlight always starts off, so a stopped session forgets it
        if !isRunning, let modeD = SettingsEngine.shared.descriptor("dev.torchMode") {
            SettingsEngine.shared.setQuietly(modeD, to: nil, device: device.uniqueID)
        }
        do { try device.lockForConfiguration() } catch { return }
        SettingsEngine.shared.applyTorch(device)
        device.unlockForConfiguration()
    }

    private static func torchOff(_ device: AVCaptureDevice) {
        guard device.hasTorch, device.torchMode != .off, (try? device.lockForConfiguration()) != nil else { return }
        device.torchMode = .off
        device.unlockForConfiguration()
    }
}

/// The frame path. The body is C (cf_video_on_frame) so there's no ARC or exclusivity checking per frame.
final class VideoSink: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let video: OpaquePointer
    private let counters: UnsafeMutablePointer<UInt64>
    nonisolated(unsafe) var preview: PreviewRenderer?

    init(video: OpaquePointer) {
        self.video = video
        counters = cf_video_counters(video)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        cf_video_on_frame(video, sampleBuffer)
        // the display layer never keeps a camera buffer
        preview?.offer(sampleBuffer)
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let reason = CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_DroppedFrameReason, attachmentModeOut: nil)
        let idx: Int32
        if let reason, CFEqual(reason, kCMSampleBufferDroppedFrameReason_FrameWasLate) {
            idx = CF_C_DROP_LATE
        } else if let reason, CFEqual(reason, kCMSampleBufferDroppedFrameReason_OutOfBuffers) {
            idx = CF_C_DROP_OUT_OF_BUFFERS
        } else if let reason, CFEqual(reason, kCMSampleBufferDroppedFrameReason_Discontinuity) {
            idx = CF_C_DROP_DISCONTINUITY
        } else {
            idx = CF_C_DROP_OTHER
        }
        cf_counter_add(counters, idx, 1)
    }
}
