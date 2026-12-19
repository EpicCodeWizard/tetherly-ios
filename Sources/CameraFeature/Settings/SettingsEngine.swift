import AVFoundation
import CamerafyRT
import CamerafySettings
import UIKit

/// Thread-safe: read from the session queue, the capture queue and the main actor.
final class SettingsEngine: @unchecked Sendable {
    // torch state (stored here: extensions cannot hold stored properties)
    fileprivate var torchRunning = false
    fileprivate var torchError: String?
    static let shared = SettingsEngine()

    let store: SettingsStore
    let staticByID: [String: SettingDescriptor]
    private let lock = NSLock()
    private var dynamic: [String: SettingDescriptor] = [:]
    private var objcProps: [String: ObjCProp] = [:]      // settings id -> runtime property
    /// Camera settings the app applied this run (per device), so "not set" can restore the default.
    private var appliedDevice: [String: Set<String>] = [:]
    private(set) var vtKeys: [VTKeyInfo] = []
    private var readbacks: [String: String] = [:]
    var onChange: (@Sendable (SettingDescriptor) -> Void)?

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = SettingsStore(url: dir.appendingPathComponent("camerafy-settings.json"))
        staticByID = Dictionary(uniqueKeysWithValues: StaticCatalogue.all.map { ($0.id, $0) })
        // the flashlight always starts off, even if the app ended while it was lit
        store.clearEveryDevice("dev.torchMode")
    }

    // MARK: Low latency profile

    private var remote: Int?
    var remoteProfile: Int? {
        get { lock.withLock { remote } }
        set { lock.withLock { remote = newValue } }
    }

    var lowLatency: Bool {
        if let r = remoteProfile { return r == 1 || r == 2 }
        return bool("ll.enabled") ?? false
    }

    var lowLatencyHEVC: Bool {
        guard lowLatency else { return false }
        if let r = remoteProfile { return r == 2 }
        return string("ll.codec") == "hevc"
    }

    func llOn(_ id: String) -> Bool { lowLatency && (bool(id) ?? true) }

    var activeProfileCode: UInt8 { lowLatency ? (lowLatencyHEVC ? 2 : 1) : 0 }

    var lowLatencyBitrate: Int {
        lowLatencyHEVC ? (int("ll.hevcBitrate") ?? 8_000_000) : (int("ll.bitrate") ?? 14_000_000)
    }

    // MARK: Descriptors

    func descriptor(_ id: String) -> SettingDescriptor? {
        staticByID[id] ?? lock.withLock { dynamic[id] }
    }

    var allDescriptors: [SettingDescriptor] {
        let dyn = lock.withLock { Array(dynamic.values) }
        return StaticCatalogue.all + dyn.sorted { $0.id < $1.id }
    }

    /// Everything except private API, which stays behind developer mode.
    var userDescriptors: [SettingDescriptor] { allDescriptors.filter { !Self.isDeveloperOnly($0) } }

    static func isDeveloperOnly(_ d: SettingDescriptor) -> Bool { d.gate?.kind == .privateAPI || d.group == "Private API" }

    var descriptorsByID: [String: SettingDescriptor] {
        var d = staticByID
        lock.withLock { d.merge(dynamic) { a, _ in a } }
        return d
    }

    func registerVT(_ keys: [VTKeyInfo]) {
        guard !keys.isEmpty else { return }
        lock.withLock {
            vtKeys = keys
            for k in keys {
                let id = "vt.\(k.key)"
                let writable = k.readWrite.contains("Write")
                let kind: ValueKind
                switch k.type {
                case "Boolean": kind = .bool
                case "Number": kind = .double(min: k.minimum, max: k.maximum, unit: nil)
                case "Enumeration": kind = k.values.isEmpty ? .string : .choice(k.values.map { .init($0, .string($0)) })
                default: kind = .json
                }
                var info = "VideoToolbox \(k.type), \(k.readWrite). Live: \(k.liveValue)."
                if let mn = k.minimum, let mx = k.maximum { info += " Range \(mn)…\(mx)." }
                if !k.isPublic { info += " Not in the public headers." }
                dynamic[id] = SettingDescriptor(id, group: k.isPublic ? "VideoToolbox (live session)" : "Private API",
                                                title: k.key, info: info, kind: kind,
                                                scope: writable ? .encoderRebuild : .readOnly,
                                                gate: k.isPublic ? nil : Gate(.privateAPI, "Private VideoToolbox key", evidence: StaticCatalogue.privateEvidenceText))
            }
        }
    }

    func registerObjC(target: String, object: AnyObject, perDevice: Bool) {
        let props = ObjCProperties.properties(of: object)
        lock.withLock {
            for p in props {
                let id = "objc.\(target).\(p.name)"
                objcProps[id] = p
                let kind = p.valueKind
                dynamic[id] = SettingDescriptor(id, group: p.isPublic ? "Runtime: \(target)" : "Private API",
                                                title: "\(target).\(p.name)",
                                                info: "Objective-C property on \(p.declaringClass) (\(p.isPublic ? "public" : "not in the public headers"))\(p.writable ? "" : ", read-only"). Set through KVC with an exception barrier.",
                                                kind: kind, scope: p.writable ? (target == "device" ? .live : .sessionReconfigure) : .readOnly,
                                                gate: p.isPublic ? nil : Gate(.privateAPI, "Private Objective-C property", evidence: StaticCatalogue.privateEvidenceText),
                                                perDevice: perDevice)
            }
        }
    }

    func objcProp(_ id: String) -> ObjCProp? { lock.withLock { objcProps[id] } }

    // MARK: Values

    /// The value to apply, or nil for "not set" (or a gated setting that is off / failed here).
    func value(_ id: String, device: String? = nil) -> SettingValue? {
        guard let d = descriptor(id) else { return nil }
        return store.shouldApply(d, device: device)
    }

    func bool(_ id: String, device: String? = nil) -> Bool? { value(id, device: device)?.boolValue }
    func int(_ id: String, device: String? = nil) -> Int? { value(id, device: device)?.intValue.map { Int($0) } }
    func double(_ id: String, device: String? = nil) -> Double? { value(id, device: device)?.doubleValue }
    func string(_ id: String, device: String? = nil) -> String? { value(id, device: device)?.stringValue }

    func setReadback(_ id: String, _ text: String) { lock.withLock { readbacks[id] = text } }
    func readback(_ id: String) -> String? { lock.withLock { readbacks[id] } }

    func record(_ id: String, _ error: String?) {
        if let error {
            store.recordResult(id, .unsupported(error))
            bootCheckpoint("settings: \(id) not applied: \(error)")
        } else {
            store.recordResult(id, .applied)
        }
    }

    // MARK: Changes (from the UI)

    func change(_ d: SettingDescriptor, to state: SettingState, device: String?) {
        let old = store.state(d, device: device)
        store.set(d, state, device: device)
        bootCheckpoint("settings: \(d.id)\(device.map { "@\($0)" } ?? "") \(old) -> \(state) (\(d.scope.label))")
        onChange?(d)
    }

    func clear(_ d: SettingDescriptor, device: String?) {
        let old = store.state(d, device: device)
        store.clear(d, device: device)
        bootCheckpoint("settings: \(d.id) \(old) -> default \(d.shipped)")
        onChange?(d)
    }

    /// Stores without onChange; the caller re-applies once per scope afterwards.
    func setQuietly(_ d: SettingDescriptor, to state: SettingState?, device: String?) {
        let old = store.state(d, device: device)
        if let state { store.set(d, state, device: device) } else { store.clear(d, device: device) }
        bootCheckpoint("settings: \(d.id)\(device.map { "@\($0)" } ?? "") \(old) -> \(state.map { "\($0)" } ?? "default \(d.shipped)") (batch)")
    }

    func resetAll() {
        store.reset()
        bootCheckpoint("settings: reset to defaults (gated settings off)")
    }

    // MARK: Builders

    func encoderConfig() -> EncoderConfig {
        var x = EncoderExtras()
        x.requireHW = bool("enc.spec.requireHW")
        x.enableHW = bool("enc.spec.enableHW")
        x.lowLatencyRC = bool("enc.spec.lowLatencyRC")  // gated: nil unless explicitly confirmed
        x.encoderID = string("enc.spec.encoderID")
        x.profileName = string("enc.profile")
        x.entropy = string("enc.entropy")
        x.dataRateFactor = double("enc.dataRateFactor")
        x.allowFrameReordering = bool("enc.allowFrameReordering")
        x.maxKeyFrameInterval = int("enc.maxKeyFrameInterval")
        x.maxKeyFrameIntervalDuration = double("enc.maxKeyFrameIntervalDuration")
        x.maximizePowerEfficiency = bool("enc.maximizePowerEfficiency")
        x.maxFrameDelayCount = int("enc.maxFrameDelayCount")
        x.colorTags = bool("enc.colorTags") ?? false
        x.warmupFrames = int("enc.warmupFrames")
        x.realTimeInHFR = bool("enc.realTimeInHFR") ?? false
        let byID = descriptorsByID
        for (id, d) in byID where id.hasPrefix("vt.") && d.scope == .encoderRebuild {
            if let v = store.shouldApply(d) { x.vtOverrides[String(id.dropFirst(3))] = v }
        }
        let profileName = x.profileName ?? "ConstrainedBaseline_AutoLevel"
        var c = EncoderConfig(profile: profileName.hasPrefix("ConstrainedHigh") ? .constrainedHigh : .constrainedBaseline,
                              bitRate1080p60: int("enc.bitrate1080p60") ?? EncoderDefaults.config.bitRate1080p60,
                              targetSlices: int("enc.targetSlices") ?? 1,
                              prioritizeSpeed: bool("enc.prioritizeSpeed"))
        c.realTime = bool("enc.realTime")
        if let efr = double("enc.expectedFrameRate") {
            if efr == 0 { c.expectedFPSFromCapture = true } else { c.expectedFPS = efr }
        }
        c.extras = x
        if lowLatency { applyLowLatency(&c) }
        return c
    }

    /// Low latency profile over the normal config, one switch per flag so they can be compared.
    /// Never sets EnableLowLatencyRateControl, and clears it while the profile runs.
    private func applyLowLatency(_ c: inout EncoderConfig) {
        c.extras.lowLatencyRC = nil
        c.bitRate1080p60 = lowLatencyBitrate
        c.codec = lowLatencyHEVC ? .hevc : .h264
        if llOn("ll.realTime") { c.realTime = true }
        if llOn("ll.expectedFrameRate") {
            c.expectedFPS = 60
            c.expectedFPSFromCapture = false
        }
        if llOn("ll.maxFrameDelayCount") { c.extras.maxFrameDelayCount = 0 }
        if llOn("ll.noFrameReordering") { c.extras.allowFrameReordering = false }
        if llOn("ll.prioritizeSpeed") { c.prioritizeSpeed = true }
        if llOn("ll.oneSlice") { c.targetSlices = 1 }
        c.lowLatency = true
    }

    func sockOpts() -> cf_sock_opts {
        func i32(_ id: String) -> Int32 { int(id).map { Int32(clamping: $0) } ?? -1 }
        func b32(_ id: String) -> Int32 { bool(id).map { $0 ? 1 : 0 } ?? -1 }
        var sndbuf = i32("sock.sndbuf")
        var nodelay = b32("sock.nodelay")
        if llOn("ll.smallSendBuffer") {
            // About two average frames at 60 fps; an IDR larger than this just takes a few writes.
            sndbuf = Int32(clamping: min(max(2 * lowLatencyBitrate / 8 / 60, 16 << 10), 512 << 10))
        }
        if lowLatency { nodelay = 1 }
        return cf_sock_opts(
            nodelay: nodelay, sndbuf: sndbuf, rcvbuf: i32("sock.rcvbuf"),
            notsent_lowat: i32("sock.notsentLowat"), service_type: i32("sock.serviceType"),
            keepalive: b32("sock.keepalive"), keepidle: i32("sock.keepidle"), keepintvl: i32("sock.keepintvl"),
            keepcnt: i32("sock.keepcnt"), write_mode: max(0, i32("sock.writeMode")),
            congestion_bytes: max(0, i32("sock.dropToIDRBytes")),
            // gated wire settings ship on: nil means the user left them alone
            sei: bool("proto.sei") == false ? 0 : 1, aud: bool("proto.aud") == false ? 0 : 1,
            frame_timing: bool("proto.frameTiming") == false ? 0 : 1)
    }

    func qos(_ id: String) -> DispatchQoS {
        switch string(id) {
        case "background": return .background
        case "utility": return .utility
        case "userInitiated": return .userInitiated
        case "userInteractive": return .userInteractive
        default: return .default
        }
    }

    /// {"period":µs,"computation":µs,"constraint":µs,"preemptible":0/1}
    func rtPolicy(_ id: String) -> (UInt32, UInt32, UInt32, Int32)? {
        guard case .dict(let d)? = value(id) else { return nil }
        func u(_ k: String) -> UInt32 { UInt32(clamping: d[k]?.intValue ?? 0) }
        return (u("period"), u("computation"), u("constraint"), Int32(d["preemptible"]?.intValue ?? 1))
    }
}

extension StaticCatalogue {
    static var privateEvidenceText: String { "Private API: undocumented, may change or crash across iOS releases. Set through KVC/VTSessionSetProperty with an exception barrier." }
}

// MARK: - Applying capture settings

extension SettingsEngine {
    func applySession(_ session: AVCaptureSession) {
        if let preset = string("sess.preset") {
            if let p = presetValue(preset), session.canSetSessionPreset(p) {
                session.sessionPreset = p
                record("sess.preset", nil)
            } else {
                record("sess.preset", "canSetSessionPreset(\(preset)) is false")
            }
        }
        if let v = bool("sess.autoWideColor") { session.automaticallyConfiguresCaptureDeviceForWideColor = v; record("sess.autoWideColor", nil) }
        if let v = bool("sess.usesApplicationAudioSession") { session.usesApplicationAudioSession = v; record("sess.usesApplicationAudioSession", nil) }
        if let v = bool("sess.autoConfigAppAudioSession") { session.automaticallyConfiguresApplicationAudioSession = v; record("sess.autoConfigAppAudioSession", nil) }
        if let v = bool("sess.multitasking") {
            if session.isMultitaskingCameraAccessSupported {
                if session.isMultitaskingCameraAccessEnabled != v { session.isMultitaskingCameraAccessEnabled = v }
                record("sess.multitasking", nil)
            } else {
                record("sess.multitasking", "needs iOS 18; here the camera pauses while you are in another app and resumes when you come back")
            }
        }
        applyObjC(target: "session", object: session, device: nil)
    }

    private func presetValue(_ name: String) -> AVCaptureSession.Preset? {
        switch name {
        case "inputPriority": return .inputPriority
        case "high": return .high
        case "medium": return .medium
        case "low": return .low
        case "photo": return .photo
        case "hd1280x720": return .hd1280x720
        case "hd1920x1080": return .hd1920x1080
        case "hd4K3840x2160": return .hd4K3840x2160
        case "vga640x480": return .vga640x480
        case "cif352x288": return .cif352x288
        case "iFrame960x540": return .iFrame960x540
        case "iFrame1280x720": return .iFrame1280x720
        default: return nil
        }
    }

    func applyOutput(_ output: AVCaptureVideoDataOutput) {
        if let v = bool("out.discardLate") { output.alwaysDiscardsLateVideoFrames = v; record("out.discardLate", nil) }
        if let v = bool("out.autoBufferDimensions") { output.automaticallyConfiguresOutputBufferDimensions = v; record("out.autoBufferDimensions", nil) }
        if let v = bool("out.previewSized") {
            if output.automaticallyConfiguresOutputBufferDimensions == false {
                output.deliversPreviewSizedOutputBuffers = v
                record("out.previewSized", nil)
            } else {
                record("out.previewSized", "needs automaticallyConfiguresOutputBufferDimensions = false (set out.autoBufferDimensions off)")
            }
        }
        applyObjC(target: "output", object: output, device: nil)
    }

    func applyConnection(_ conn: AVCaptureConnection) {
        if let mode = string("conn.stabilization") {
            let m: AVCaptureVideoStabilizationMode
            switch mode {
            case "standard": m = .standard
            case "cinematic": m = .cinematic
            case "cinematicExtended": m = .cinematicExtended
            case "cinematicExtendedEnhanced":
                // iOS 18.0+; older systems fall back to cinematicExtended
                if #available(iOS 18.0, *) { m = .cinematicExtendedEnhanced } else { m = .cinematicExtended }
            case "previewOptimized": m = .previewOptimized
            case "auto": m = .auto
            default: m = .off
            }
            if conn.isVideoStabilizationSupported || m == .off {
                if conn.isVideoStabilizationSupported { conn.preferredVideoStabilizationMode = m }
                record("conn.stabilization", nil)
                setReadback("conn.stabilization", "active \(conn.activeVideoStabilizationMode.name)")
            } else {
                record("conn.stabilization", "stabilization not supported on this connection/format")
            }
        }
        if let angle = double("conn.rotationAngle") {
            if conn.isVideoRotationAngleSupported(angle) { conn.videoRotationAngle = angle; record("conn.rotationAngle", nil) }
            else { record("conn.rotationAngle", "angle \(angle) not supported") }
        }
        if let v = bool("conn.mirrored") {
            if conn.isVideoMirroringSupported {
                conn.automaticallyAdjustsVideoMirroring = false
                conn.isVideoMirrored = v
                record("conn.mirrored", nil)
            } else { record("conn.mirrored", "mirroring not supported") }
        }
        applyObjC(target: "connection", object: conn, device: nil)
    }

    // MARK: Torch

    /// Whether the capture session runs; the torch is lit only while it does. CaptureEngine sets it.
    var torchSessionRunning: Bool {
        get { lock.withLock { torchRunning } }
        set { lock.withLock { torchRunning = newValue } }
    }

    /// Why the last attempt to light the torch failed (iOS refuses it when the phone is hot), or nil.
    var torchFailure: String? {
        get { lock.withLock { torchError } }
        set { lock.withLock { torchError = newValue } }
    }

    /// dev.torchMode and dev.torchLevel on this device; off whenever the session is not running.
    /// Call with the device locked.
    func applyTorch(_ device: AVCaptureDevice) {
        let dev = device.uniqueID
        let mode = int("dev.torchMode", device: dev).flatMap { AVCaptureDevice.TorchMode(rawValue: $0) }
        guard device.hasTorch else {
            if mode != nil { record("dev.torchMode", "this camera has no flashlight") }
            return
        }
        guard torchSessionRunning else {
            if device.torchMode != .off { device.torchMode = .off }
            return
        }
        // not set is off
        guard let mode else {
            if device.torchMode != .off { device.torchMode = .off }
            torchFailure = nil
            return
        }
        guard device.isTorchModeSupported(mode) else {
            record("dev.torchMode", "not supported by this camera")
            return
        }
        do {
            if mode == .on {
                guard device.isTorchAvailable else {
                    throw TorchRefused("The flashlight is not available right now. The iPhone may be too warm.")
                }
                let level = double("dev.torchLevel", device: dev) ?? 1
                try device.setTorchModeOn(level: Float(min(max(level, 0.01), Double(AVCaptureDevice.maxAvailableTorchLevel))))
            } else {
                device.torchMode = mode
            }
            record("dev.torchMode", nil)
            torchFailure = nil
        } catch {
            // transient (heat), so not marked unsupported: that would hide the row
            let why = (error as? TorchRefused)?.message
                ?? "The iPhone refused the flashlight, most likely because it is warm. Try again once it cools. \(error.localizedDescription)"
            store.recordResult("dev.torchMode", .notApplied)
            torchFailure = why
            bootCheckpoint("settings: torch refused: \(error.localizedDescription)")
        }
    }

    private struct TorchRefused: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    func applyDevice(_ device: AVCaptureDevice) {
        let dev = device.uniqueID
        func set(_ id: String, _ supported: Bool, _ why: String = "not supported by this camera/format", _ body: () -> Void) {
            guard supported else { record(id, why); return }
            body()
            record(id, nil)
        }
        if let name = string("dev.colorSpace", device: dev) {
            let cs: AVCaptureColorSpace? = ["sRGB": .sRGB, "P3_D65": .P3_D65, "HLG_BT2020": .HLG_BT2020, "appleLog": .appleLog][name]
                ?? (name == "appleLog2" ? AVCaptureColorSpace(rawValue: 4) : nil)
            set("dev.colorSpace", cs.map { device.activeFormat.supportedColorSpaces.contains($0) } ?? false) { device.activeColorSpace = cs! }
        }
        if let v = bool("dev.faceDrivenAE", device: dev) {
            device.automaticallyAdjustsFaceDrivenAutoExposureEnabled = false
            device.isFaceDrivenAutoExposureEnabled = v
            record("dev.faceDrivenAE", nil)
        }
        if let v = bool("dev.faceDrivenAF", device: dev) {
            device.automaticallyAdjustsFaceDrivenAutoFocusEnabled = false
            device.isFaceDrivenAutoFocusEnabled = v
            record("dev.faceDrivenAF", nil)
        }
        if let v = bool("dev.autoVideoFrameRate", device: dev) {
            set("dev.autoVideoFrameRate", device.activeFormat.autoVideoFrameRateSupported) { device.setAutoVideoFrameRate(v) }
        }
        if let v = bool("dev.lowLightBoostAuto", device: dev) {
            set("dev.lowLightBoostAuto", device.isLowLightBoostSupported) { device.automaticallyEnablesLowLightBoostWhenAvailable = v }
        }
        if let v = bool("dev.videoHDR", device: dev) {
            set("dev.videoHDR", device.activeFormat.isVideoHDRSupported, "this format has no video HDR") {
                device.automaticallyAdjustsVideoHDREnabled = false
                device.isVideoHDREnabled = v
            }
        }
        if let v = bool("dev.gdc", device: dev) {
            set("dev.gdc", device.isGeometricDistortionCorrectionSupported) { device.isGeometricDistortionCorrectionEnabled = v }
        }
        if let v = bool("dev.globalToneMapping", device: dev) {
            set("dev.globalToneMapping", device.activeFormat.isGlobalToneMappingSupported) { device.isGlobalToneMappingEnabled = v }
        }
        if let v = bool("dev.subjectAreaMonitoring", device: dev) { device.isSubjectAreaChangeMonitoringEnabled = v; record("dev.subjectAreaMonitoring", nil) }
        if let raw = int("dev.focusMode", device: dev), let m = AVCaptureDevice.FocusMode(rawValue: raw) {
            set("dev.focusMode", device.isFocusModeSupported(m)) { device.focusMode = m }
        }
        if let p = point(string("dev.focusPOI", device: dev)) {
            set("dev.focusPOI", device.isFocusPointOfInterestSupported) { device.focusPointOfInterest = p }
        }
        if let v = bool("dev.smoothAutoFocus", device: dev) {
            set("dev.smoothAutoFocus", device.isSmoothAutoFocusSupported) { device.isSmoothAutoFocusEnabled = v }
        }
        if let raw = int("dev.afRange", device: dev), let r = AVCaptureDevice.AutoFocusRangeRestriction(rawValue: raw) {
            set("dev.afRange", device.isAutoFocusRangeRestrictionSupported) { device.autoFocusRangeRestriction = r }
        }
        if let pos = double("dev.lensPosition", device: dev) {
            set("dev.lensPosition", device.isLockingFocusWithCustomLensPositionSupported) { device.setFocusModeLocked(lensPosition: Float(pos)) }
        }
        if let raw = int("dev.exposureMode", device: dev), let m = AVCaptureDevice.ExposureMode(rawValue: raw), m != .custom {
            set("dev.exposureMode", device.isExposureModeSupported(m)) { device.exposureMode = m }
        }
        if let p = point(string("dev.exposurePOI", device: dev)) {
            set("dev.exposurePOI", device.isExposurePointOfInterestSupported) { device.exposurePointOfInterest = p }
        }
        let duration = double("dev.customExposure", device: dev)
        let iso = double("dev.customISO", device: dev)
        if duration != nil || iso != nil || int("dev.exposureMode", device: dev) == 3 {
            let f = device.activeFormat
            let d = duration.map { CMTime(seconds: min(max($0, f.minExposureDuration.seconds), f.maxExposureDuration.seconds), preferredTimescale: 1_000_000) }
                ?? AVCaptureDevice.currentExposureDuration
            let i = iso.map { Float(min(max($0, Double(f.minISO)), Double(f.maxISO))) } ?? AVCaptureDevice.currentISO
            set("dev.customExposure", device.isExposureModeSupported(.custom)) { device.setExposureModeCustom(duration: d, iso: i) }
        }
        if let bias = double("dev.exposureBias", device: dev) {
            device.setExposureTargetBias(Float(min(max(bias, Double(device.minExposureTargetBias)), Double(device.maxExposureTargetBias))))
            record("dev.exposureBias", nil)
        }
        if let maxDur = double("dev.maxExposureDuration", device: dev) {
            let f = device.activeFormat
            let clamped = min(max(maxDur, f.minExposureDuration.seconds), f.maxExposureDuration.seconds)
            set("dev.maxExposureDuration", device.exposureMode == .autoExpose || device.exposureMode == .continuousAutoExposure,
                "needs auto or continuous auto exposure") {
                device.activeMaxExposureDuration = CMTime(seconds: clamped, preferredTimescale: 1_000_000)
            }
            setReadback("dev.maxExposureDuration", String(format: "%.5f s", device.activeMaxExposureDuration.seconds))
        }
        if let raw = int("dev.wbMode", device: dev), let m = AVCaptureDevice.WhiteBalanceMode(rawValue: raw) {
            set("dev.wbMode", device.isWhiteBalanceModeSupported(m)) { device.whiteBalanceMode = m }
        }
        if let temp = double("dev.wbTemperature", device: dev) {
            let tint = double("dev.wbTint", device: dev) ?? 0
            set("dev.wbTemperature", device.isLockingWhiteBalanceWithCustomDeviceGainsSupported) {
                var g = device.deviceWhiteBalanceGains(for: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: Float(temp), tint: Float(tint)))
                let m = device.maxWhiteBalanceGain
                g.redGain = min(max(g.redGain, 1), m); g.greenGain = min(max(g.greenGain, 1), m); g.blueGain = min(max(g.blueGain, 1), m)
                device.setWhiteBalanceModeLocked(with: g)
            }
        }
        if let z = double("dev.zoom", device: dev) {
            let clamped = CGFloat(min(max(z, Double(device.minAvailableVideoZoomFactor)), Double(device.maxAvailableVideoZoomFactor)))
            if let rate = double("dev.zoomRampRate", device: dev) { device.ramp(toVideoZoomFactor: clamped, withRate: Float(rate)) } else { device.videoZoomFactor = clamped }
            record("dev.zoom", nil)
        }
        applyTorch(device)
        if let minFPS = double("dev.frameRateOverride", device: dev) {
            device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, minFPS)))
            record("dev.frameRateOverride", nil)
        }
        if let idx = int("dev.depthFormat", device: dev) {
            let formats = device.activeFormat.supportedDepthDataFormats
            if idx < 0 { device.activeDepthDataFormat = nil; record("dev.depthFormat", nil) }
            else if idx < formats.count { device.activeDepthDataFormat = formats[idx]; record("dev.depthFormat", nil) }
            else { record("dev.depthFormat", "this format has \(formats.count) depth formats") }
        }
        if let raw = int("dev.centerStageControlMode"), let m = AVCaptureDevice.CenterStageControlMode(rawValue: raw) {
            AVCaptureDevice.centerStageControlMode = m
            record("dev.centerStageControlMode", nil)
        }
        if let v = bool("dev.centerStage") {
            if AVCaptureDevice.centerStageControlMode != .user {
                AVCaptureDevice.isCenterStageEnabled = v
                record("dev.centerStage", nil)
            } else { record("dev.centerStage", "control mode is user: change it in Control Center or set the control mode") }
        }
        applyObjC(target: "device", object: device, device: dev)
        applyPrivateCustom(target: "device", object: device)
        restoreUnsetDeviceSettings(device)
    }

    /// A setting the app changed this run that is now not set goes back to the iOS default.
    /// Call with the device locked.
    private func restoreUnsetDeviceSettings(_ device: AVCaptureDevice) {
        let dev = device.uniqueID
        let restore: [String: (AVCaptureDevice) -> Void] = [
            "dev.maxExposureDuration": { $0.activeMaxExposureDuration = .invalid },
            "dev.videoHDR": { if $0.activeFormat.isVideoHDRSupported { $0.automaticallyAdjustsVideoHDREnabled = true } },
            "dev.faceDrivenAE": { $0.automaticallyAdjustsFaceDrivenAutoExposureEnabled = true },
            "dev.faceDrivenAF": { $0.automaticallyAdjustsFaceDrivenAutoFocusEnabled = true },
            "dev.exposureMode": { if $0.isExposureModeSupported(.continuousAutoExposure) { $0.exposureMode = .continuousAutoExposure } },
            "dev.customExposure": { if $0.isExposureModeSupported(.continuousAutoExposure) { $0.exposureMode = .continuousAutoExposure } },
            "dev.customISO": { if $0.isExposureModeSupported(.continuousAutoExposure) { $0.exposureMode = .continuousAutoExposure } },
            "dev.exposureBias": { $0.setExposureTargetBias(0) },
            "dev.exposurePOI": { if $0.isExposurePointOfInterestSupported { $0.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5) } },
            "dev.focusMode": { if $0.isFocusModeSupported(.continuousAutoFocus) { $0.focusMode = .continuousAutoFocus } },
            "dev.lensPosition": { if $0.isFocusModeSupported(.continuousAutoFocus) { $0.focusMode = .continuousAutoFocus } },
            "dev.focusPOI": { if $0.isFocusPointOfInterestSupported { $0.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) } },
            "dev.smoothAutoFocus": { if $0.isSmoothAutoFocusSupported { $0.isSmoothAutoFocusEnabled = false } },
            "dev.afRange": { if $0.isAutoFocusRangeRestrictionSupported { $0.autoFocusRangeRestriction = .none } },
            "dev.wbMode": { if $0.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { $0.whiteBalanceMode = .continuousAutoWhiteBalance } },
            "dev.wbTemperature": { if $0.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { $0.whiteBalanceMode = .continuousAutoWhiteBalance } },
            "dev.zoom": { $0.videoZoomFactor = 1 },
            "dev.torchMode": { if $0.hasTorch { $0.torchMode = .off } },
            "dev.torchLevel": { if $0.hasTorch { $0.torchMode = .off } },
            "dev.frameRateOverride": { $0.activeVideoMaxFrameDuration = $0.activeVideoMinFrameDuration },
            "dev.lowLightBoostAuto": { if $0.isLowLightBoostSupported { $0.automaticallyEnablesLowLightBoostWhenAvailable = false } },
            "dev.gdc": { if $0.isGeometricDistortionCorrectionSupported { $0.isGeometricDistortionCorrectionEnabled = true } },
            "dev.globalToneMapping": { if $0.activeFormat.isGlobalToneMappingSupported { $0.isGlobalToneMappingEnabled = false } },
            "dev.subjectAreaMonitoring": { $0.isSubjectAreaChangeMonitoringEnabled = false },
            "dev.depthFormat": { $0.activeDepthDataFormat = nil },
            "dev.autoVideoFrameRate": { $0.setAutoVideoFrameRate(false) },
        ]
        var applied = lock.withLock { appliedDevice[dev] ?? [] }
        for id in restore.keys.sorted() {
            if value(id, device: dev) != nil {
                applied.insert(id)
            } else if applied.contains(id) {
                restore[id]!(device)
                applied.remove(id)
                store.recordResult(id, .notApplied)
                bootCheckpoint("settings: \(id) back to not set; restored the iOS default")
            }
        }
        lock.withLock { appliedDevice[dev] = applied }
    }

    private func point(_ s: String?) -> CGPoint? {
        guard let parts = s?.split(separator: ",").compactMap({ Double($0.trimmingCharacters(in: .whitespaces)) }), parts.count == 2 else { return nil }
        return CGPoint(x: parts[0], y: parts[1])
    }

    func applyObjC(target: String, object: AnyObject, device: String?) {
        let prefix = "objc.\(target)."
        for (id, d) in descriptorsByID where id.hasPrefix(prefix) {
            guard let v = store.shouldApply(d, device: device), let p = objcProp(id) else { continue }
            let err = ObjCProperties.write(object, p, v)
            record(id, err)
        }
    }

    func applyPrivateCustom(target: String, object: AnyObject) {
        guard case .dict(let d)? = value("priv.custom"), d["target"]?.stringValue == target,
              let key = d["key"]?.stringValue, let v = d["value"] else { return }
        let err = ObjCProperties.writeRaw(object, key: key, value: v)
        record("priv.custom", err)
    }

    func systemStateLines(device: AVCaptureDevice?) -> [String] {
        var lines: [String] = []
        lines.append("Low Power Mode: \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "ON (CPU/GPU throttled)" : "off")")
        lines.append("Thermal state: \(ProcessInfo.processInfo.thermalState.name)")
        if let device {
            lines.append("System pressure: \(device.systemPressureState.level.rawValue) factors \(device.systemPressureState.factors.rawValue)")
            lines.append("Portrait effect active: \(device.isPortraitEffectActive) (change in Control Center)")
            lines.append("Studio light active: \(device.isStudioLightActive) (change in Control Center)")
            lines.append("Reaction effects in progress: \(device.reactionEffectsInProgress.count)")
            lines.append("Background replacement active: \(device.backgroundReplacementOn) (change in Control Center)")
            lines.append("Center Stage: enabled \(AVCaptureDevice.isCenterStageEnabled), control mode \(AVCaptureDevice.centerStageControlMode.rawValue), active \(device.isCenterStageActive)")
            lines.append("Video HDR enabled: \(device.activeFormat.isVideoHDRSupported ? "\(device.isVideoHDREnabled)" : "not supported by format")")
            lines.append("Low-light boost: supported \(device.isLowLightBoostSupported), enabled \(device.isLowLightBoostEnabled)")
            lines.append("Exposure: mode \(device.exposureMode.rawValue), duration \(String(format: "%.5f", device.exposureDuration.seconds)) s, max \(String(format: "%.5f", device.activeMaxExposureDuration.seconds)) s, ISO \(device.iso)")
            lines.append("Binned format: \(device.activeFormat.isVideoBinned)")
        }
        return lines
    }
}
