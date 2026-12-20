import AVFoundation
import CameraRuntime
import CameraSettings
import VideoToolbox

enum H264Profile: String, Sendable, CaseIterable {
    case constrainedBaseline = "CBP"
    case constrainedHigh = "CHP"

    var level: CFString {
        switch self {
        case .constrainedBaseline: kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel
        case .constrainedHigh: kVTProfileLevel_H264_ConstrainedHigh_AutoLevel
        }
    }

    var entropy: CFString {
        switch self {
        case .constrainedBaseline: kVTH264EntropyMode_CAVLC
        case .constrainedHigh: kVTH264EntropyMode_CABAC
        }
    }

    var wireCode: UInt16 {
        switch self {
        case .constrainedBaseline: UInt16(CF_PROFILE_CONSTRAINED_BASELINE)
        case .constrainedHigh: UInt16(CF_PROFILE_CONSTRAINED_HIGH)
        }
    }
}

enum VideoCodec: String, Hashable, Sendable {
    case h264, hevc

    var wireCode: UInt16 { self == .hevc ? UInt16(CF_CODEC_HEVC) : UInt16(CF_CODEC_H264) }
}

struct EncoderConfig: Hashable, Sendable {
    var profile: H264Profile
    var codec: VideoCodec = .h264
    var lowLatency = false
    /// Bits per second at 1080p60; scaled by pixel rate for other formats.
    var bitRate1080p60: Int
    var targetSlices: Int
    var prioritizeSpeed: Bool?
    /// RealTime=true paces the encoder: 1080p60 p50 12.3 ms with it, 7.1 ms without.
    var realTime: Bool? = false
    /// No measured effect on encode time; 240 only raised the bitrate.
    var expectedFPS: Double? = nil
    var expectedFPSFromCapture: Bool = false
    var extras = EncoderExtras()

    var label: String {
        let fr = expectedFPSFromCapture ? " efrCap" : expectedFPS.map { " efr\(Int($0))" } ?? ""
        let name = extras.profileName.map { $0.replacingOccurrences(of: "_AutoLevel", with: "") } ?? profile.rawValue
        let codecName = codec == .hevc ? "HEVC " : ""
        return "\(lowLatency ? "LL " : "")\(codecName)\(codec == .hevc ? "Main" : name) \(bitRate1080p60 / 1_000_000)M\(prioritizeSpeed == false ? " quality" : "")\(realTime == true ? " rt1" : "")\(fr)"
    }
}

struct EncoderExtras: Hashable, Sendable {
    var requireHW: Bool? = true
    var enableHW: Bool? = nil
    /// Gated: hung the encoder and rebooted the phone. Only set when the user confirmed it.
    var lowLatencyRC: Bool? = nil
    var encoderID: String? = nil
    var profileName: String? = nil
    var entropy: String? = "CAVLC"
    var dataRateFactor: Double? = 2.0
    var allowFrameReordering: Bool? = false
    var maxKeyFrameInterval: Int? = 0
    var maxKeyFrameIntervalDuration: Double? = 0
    var maximizePowerEfficiency: Bool? = false
    var maxFrameDelayCount: Int? = nil
    var colorTags: Bool = true
    var warmupFrames: Int? = nil
    /// Gated: allow RealTime=true above 60 fps.
    var realTimeInHFR: Bool = false
    var vtOverrides: [String: SettingValue] = [:]
}

struct VTKeyInfo: Sendable, Hashable, Identifiable {
    let key: String
    let type: String        // Boolean / Number / Enumeration / Other / CFType description
    let readWrite: String   // ReadWrite / ReadOnly / WriteOnly / unknown
    let minimum: Double?
    let maximum: Double?
    let values: [String]    // enumeration values (descriptions)
    let liveValue: String   // VTSessionCopyProperty after warm-up, or "status N"
    let isPublic: Bool      // named in the public SDK headers
    var id: String { key }
}

// changing any of these means a new VTCompressionSession
enum EncoderDefaults {
    static let config = EncoderConfig(
        profile: .constrainedBaseline,
        bitRate1080p60: 50_000_000,
        // the phone rejects MaxH264SliceBytes (-12900) and emits 1 slice per frame anyway
        targetSlices: 1,
        prioritizeSpeed: true
    )
    /// Hard ceiling on the per-second data rate, well under USB 2.0's ~320 Mbit/s.
    static let maxBitRate = 200_000_000
}

struct EncoderSetup: Sendable {
    let config: EncoderConfig
    let width: Int32
    let height: Int32
    let rate: FrameRate
    let bitRate: Int
    let sliceBytes: Int
    /// nil when unknown (failed read, nil, wrong type, or below iOS 17.4 a missing encoder list flag).
    let hardware: Bool?
    let hardwareWarning: String?
    /// The live session's kVTCompressionPropertyKey_EncoderID, nil if it could not be read.
    var encoderID: String? = nil
    /// Where `hardware` came from: the 17.4 session readback, or below 17.4 the encoder list.
    var hardwareSource = "session readback"
    let properties: [String]  // "key=value ok" or "key=value REJECTED status"
    let warmupMicros: [Double]
    let diagnostics: [String]
    var supportedKeys: [VTKeyInfo] = []
    var settingResults: [String: String?] = [:]
    var wireProfile: UInt16 = UInt16(CF_PROFILE_CONSTRAINED_BASELINE)

    var failedProperties: [String] { properties.filter { $0.contains(" REJECTED ") } }
}

enum EncoderError: LocalizedError {
    case create(OSStatus, [String]), setupHung(String, Double), noHardware([String]), prepare(OSStatus)

    var errorDescription: String? {
        switch self {
        case .create(let s, let d): "Couldn't start the video encoder.\nVTCompressionSessionCreate \(s). " + d.joined(separator: "; ")
        case .setupHung(let what, let t): String(format: "The video encoder froze. Force quit the app and restart your phone.\nEncoder setup (%@) did not finish within %.0f s. If iOS releases it first, the app retries once.", what, t)
        case .noHardware(let d): "No hardware video encoder is available.\nRefusing to stream with a software encoder. " + d.joined(separator: "; ")
        case .prepare(let s): "Couldn't start the video encoder.\nVTCompressionSessionPrepareToEncodeFrames failed (\(s))"
        }
    }
}

/// Persisted per "WxH@fps" so a test that crashed the app or phone still counts as failed.
enum FormatHealth {
    enum Status: Equatable { case ok(String), failed(String) }

    private static let prefix = "formatHealth."
    private static let inProgressKey = "formatHealth.inProgress"

    private static let seeded: [String: Status] = [
        "1280x720@60": .ok("switch bench"),
        "1920x1080@30": .ok("switch bench"),
        "1920x1080@60": .ok("default; all benches"),
        "3840x2160@30": .ok("switch bench"),
        "1920x1080@240": .failed("the encoder setup froze and the phone needed a restart"),
        "1280x720@240": .failed("the encoder froze on its first frame and the phone needed a restart"),
        "1920x1080@120": .failed("the encoder froze on its first frame and the phone needed a restart"),
        "1280x720@120": .ok("FPS ladder: full frame rate, no drops (rare slow frames)"),
    ]

    static func key(_ width: Int32, _ height: Int32, _ fps: Double) -> String { "\(width)x\(height)@\(Int(fps.rounded()))" }

    static func status(_ key: String) -> Status? {
        if let s = UserDefaults.standard.string(forKey: prefix + key) {
            if s == clearedMark { return nil }
            if s.hasPrefix("ok:") { return .ok(String(s.dropFirst(3))) }
            if s.hasPrefix("failed:") { return .failed(String(s.dropFirst(7))) }
        }
        return seeded[key]
    }

    static func record(_ key: String, _ status: Status) {
        switch status {
        case .ok(let note): UserDefaults.standard.set("ok:" + note, forKey: prefix + key)
        case .failed(let note): UserDefaults.standard.set("failed:" + note, forKey: prefix + key)
        }
        bootCheckpoint("formatHealth \(key) = \(status)")
    }

    /// Marks a format as being tried, before anything that could hang. Cleared by finishAttempt.
    static func beginAttempt(_ key: String) {
        UserDefaults.standard.set(key, forKey: inProgressKey)
        UserDefaults.standard.synchronize()
    }

    static func finishAttempt() { UserDefaults.standard.removeObject(forKey: inProgressKey) }

    static let timingFailurePrefix = "FPS ladder: encoder can't keep up"

    static func isTimingFailure(_ key: String) -> Bool {
        if case .failed(let why)? = status(key) { return why.hasPrefix(timingFailurePrefix) }
        return false
    }

    static func clear(_ key: String) { UserDefaults.standard.removeObject(forKey: prefix + key) }

    private static let clearedMark = "cleared"

    /// The user cleared a failed mark (seeded ones included): untested again, one more attempt allowed.
    static func clearFailure(_ key: String) {
        UserDefaults.standard.set(clearedMark, forKey: prefix + key)
        bootCheckpoint("formatHealth \(key) failed mark cleared by the user")
    }

    /// At launch: an attempt that never finished means the app or the phone died during it.
    static func resolveCrashedAttempt() {
        guard let key = UserDefaults.standard.string(forKey: inProgressKey) else { return }
        finishAttempt()
        record(key, .failed("the app or the phone died while this format was being tried"))
    }
}

/// Formats that can wedge the hardware encoder. Refused for automatic and computer-requested
/// switches; a format the user picks after the warning is attempted once.
enum StreamLimits {
    static let maxMBPerSecond = 2_073_600
    static let maxMBPerFrame = 36_864
    /// Above 60 fps only up to 720p120: heavier high-frame-rate formats hung the encoder's first
    /// frame and the phone needed a restart.
    static let maxFPS = 120.0
    static let maxHighFrameRatePixelsPerSecond = 1280.0 * 720.0 * 120.0

    static func refusal(width: Int32, height: Int32, fps: Double) -> String? {
        risk(width: width, height: height, fps: fps) ?? failedMark(width: width, height: height, fps: fps)
    }

    /// Why the format is risky to stream, or nil. Ignores the failed-on-test mark.
    static func risk(width: Int32, height: Int32, fps: Double) -> String? {
        let lvl = VideoEncoder.h264Level(width: width, height: height, fps: fps)
        let size = "\(width)×\(height) @ \(Int(fps.rounded())) fps"
        if fps > FrameRateLimits.safeFPS + 0.01 {
            return "\(size): above 60 fps. \(RiskFacts.fps120)"
        }
        if fps > maxFPS + 0.01 {
            return "\(size): above \(Int(maxFPS)) fps the hardware encoder freezes on its first frame."
        }
        if fps > 60.01 && Double(width) * Double(height) * fps > maxHighFrameRatePixelsPerSecond + 1 {
            return "\(size): above 60 fps only loads up to 720p120 can stream. Heavier high-frame-rate formats freeze the hardware encoder."
        }
        if lvl.frameMBs > maxMBPerFrame {
            return "\(size): \(lvl.frameMBs.formatted()) macroblocks per frame exceeds H.264 level 5.2 (\(maxMBPerFrame.formatted())); the hardware H.264 encoder can't stream it."
        }
        if lvl.mbps > maxMBPerSecond {
            return "\(size): \(lvl.mbps.formatted()) macroblocks/s exceeds H.264 level 5.2 (\(maxMBPerSecond.formatted()))."
        }
        return nil
    }

    static func failedMark(width: Int32, height: Int32, fps: Double) -> String? {
        if case .failed(let why)? = FormatHealth.status(FormatHealth.key(width, height, fps)) {
            return "\(width)×\(height) @ \(Int(fps.rounded())) fps failed on test: \(why)."
        }
        return nil
    }

    static func warning(width: Int32, height: Int32, fps: Double) -> String? {
        guard refusal(width: width, height: height, fps: fps) == nil else { return nil }
        if case .ok(let note)? = FormatHealth.status(FormatHealth.key(width, height, fps)) {
            return note.contains("rare slow frames")
                ? "Streams, but may stutter: a few frames take much longer to encode."
                : nil
        }
        if fps > 60.01 {
            return "Untested at this frame rate. It may freeze the encoder. Run the FPS ladder to test it."
        }
        return "Untested at this frame rate."
    }
}

/// One VTSessionCopyProperty result, kept raw so a failed read is never mistaken for "false".
struct BoolReadback: Sendable {
    let status: OSStatus
    let type: String  // CF type description and CFGetTypeID, or "nil"
    let value: String  // CFCopyDescription of the value, or "nil"
    let bool: Bool?

    var text: String { "status \(status) type \(type) value \(value)" }
}

enum VideoEncoder {
    /// Builds, configures and warms a session on a watchdog thread. These VideoToolbox calls can
    /// hang and can't be cancelled; a session that arrives after the timeout is invalidated.
    static func make(
        _ config: EncoderConfig, width: Int32, height: Int32, rate: FrameRate,
        colorSpace: AVCaptureColorSpace, video: OpaquePointer
    ) throws -> (VTCompressionSession, EncoderSetup) {
        // a setup still inside VideoToolbox counts as a session: never start a second one
        abandonedLock.lock()
        let stuck = abandonedSetup.map { box in box.lock.withLock { !box.returned } } ?? false
        if !stuck { abandonedSetup = nil }
        abandonedLock.unlock()
        if stuck { throw EncoderError.setupHung("an earlier setup is still stuck inside iOS; not starting another", setupTimeout) }

        let box = SetupBox {
            try makeUnguarded(config, width: width, height: height, rate: rate, colorSpace: colorSpace, video: video)
        }
        let sem = DispatchSemaphore(value: 0)
        let thread = Thread {
            let r = Result { try box.work() }
            box.lock.lock()
            box.returned = true
            let wasAbandoned = box.abandoned
            if wasAbandoned {
                if case .success(let made) = r { VTCompressionSessionInvalidate(made.0) }
                bootCheckpoint("encoder: abandoned setup finally returned (\((try? r.get()) != nil ? "success, invalidated" : "error")); new setups allowed again")
            } else {
                box.result = r
            }
            box.lock.unlock()
            sem.signal()
            if wasAbandoned { onAbandonedReturn?() }
        }
        thread.name = "com.tetherly.dev.camera.encoder-setup"
        thread.qualityOfService = .userInitiated
        thread.start()
        _ = sem.wait(timeout: .now() + setupTimeout)
        box.lock.lock()
        defer { box.lock.unlock() }
        guard let result = box.result else {
            box.abandoned = true
            abandonedLock.withLock { abandonedSetup = box }
            bootCheckpoint("encoder: setup \(config.label) hung > \(setupTimeout) s")
            throw EncoderError.setupHung(config.label, setupTimeout)
        }
        return try result.get()
    }

    static func h264Level(width: Int32, height: Int32, fps: Double) -> (name: String, frameMBs: Int, mbps: Int) {
        let mbs = ((Int(width) + 15) / 16) * ((Int(height) + 15) / 16)
        let rate = Int((Double(mbs) * fps).rounded(.up))
        let levels: [(String, Int, Int)] = [  // name, MaxMBPS, MaxFS
            ("3.1", 108_000, 3_600), ("3.2", 216_000, 5_120), ("4.0", 245_760, 8_192), ("4.1", 245_760, 8_192),
            ("4.2", 522_240, 8_704), ("5.0", 589_824, 22_080), ("5.1", 983_040, 36_864), ("5.2", 2_073_600, 36_864),
            ("6.0", 4_177_920, 139_264), ("6.1", 8_355_840, 139_264), ("6.2", 16_711_680, 139_264),
        ]
        let name = levels.first { rate <= $0.1 && mbs <= $0.2 }?.0 ?? "none"
        return (name, mbs, rate)
    }

    /// About 0.3 s for a healthy setup including warm-up (enc.setupTimeout).
    nonisolated(unsafe) static var setupTimeout = 10.0
    private static let abandonedLock = NSLock()
    nonisolated(unsafe) private static var abandonedSetup: SetupBox?
    /// Called on the setup thread when a late setup returns; a new setup is allowed again.
    nonisolated(unsafe) static var onAbandonedReturn: (@Sendable () -> Void)?

    private final class SetupBox: @unchecked Sendable {
        let lock = NSLock()
        let work: () throws -> (VTCompressionSession, EncoderSetup)
        var result: Result<(VTCompressionSession, EncoderSetup), any Error>?
        var abandoned = false, returned = false

        init(work: @escaping () throws -> (VTCompressionSession, EncoderSetup)) { self.work = work }
    }

    private static func makeUnguarded(
        _ config: EncoderConfig, width: Int32, height: Int32, rate: FrameRate,
        colorSpace: AVCaptureColorSpace, video: OpaquePointer
    ) throws -> (VTCompressionSession, EncoderSetup) {
        let x = config.extras
        var spec: [CFString: Any] = [:]
        var requireHardware = false
        if #available(iOS 17.4, *) {
            if let v = x.requireHW {
                spec[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = v
                requireHardware = v
            }
            if let v = x.enableHW { spec[kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder] = v }
        }
        // never by default: EnableLowLatencyRateControl hung the encoder and rebooted the phone
        if let v = x.lowLatencyRC { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = v }
        if let id = x.encoderID, !id.isEmpty { spec[kVTVideoEncoderSpecification_EncoderID] = id }
        let lvl = h264Level(width: width, height: height, fps: rate.fps)
        bootCheckpoint("encoder: make \(config.label) \(width)x\(height)@\(rate.label), \(lvl.frameMBs) MB/frame \(lvl.mbps) MB/s, needs H.264 level \(lvl.name), thermal \(ProcessInfo.processInfo.thermalState.name)")
        let specText = spec.keys.map { ($0 as String).replacingOccurrences(of: "VideoEncoderSpecification_", with: "") + "=\(spec[$0]!)" }.sorted().joined(separator: ", ")
        var diag = [deviceLine(), "spec: \(specText.isEmpty ? "none" : specText)"]
        let source: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        var created: VTCompressionSession?
        bootCheckpoint("encoder: VTCompressionSessionCreate begin")
        let t0 = Date()
        let st = VTCompressionSessionCreate(
            allocator: nil, width: width, height: height, codecType: config.codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: spec as CFDictionary, imageBufferAttributes: source as CFDictionary,
            compressedDataAllocator: nil, outputCallback: cf_vt_output_callback,
            refcon: UnsafeMutableRawPointer(video), compressionSessionOut: &created
        )
        let seconds = Date().timeIntervalSince(t0)
        diag.append(String(format: "VTCompressionSessionCreate status %d in %.1f ms", st, seconds * 1000))
        bootCheckpoint("encoder: VTCompressionSessionCreate status \(st) in \(Int(seconds * 1000)) ms")
        guard st == noErr, let session = created else { throw EncoderError.create(st, diag) }

        let (idStatus, idValue) = copyPropertyStatus(session, kVTCompressionPropertyKey_EncoderID)
        let encoderID = idValue as? String
        diag.append("session EncoderID: status \(idStatus) value \(encoderID ?? idValue.map(cfDescription) ?? "nil")")
        diag += encoderList(picked: encoderID)
        bootCheckpoint("encoder: encoder list done")
        for d in diag { bootCheckpoint("diag " + d) }

        var readbacks: [(String, BoolReadback)] = []
        var listHardware: Bool?
        if #available(iOS 17.4, *) {
            let atCreate = readHardware(session)
            readbacks.append(("create", atCreate))
            // only a positive false counts; RequireHW already guarantees hardware, so false is a warning
            if atCreate.bool == false && !requireHardware {
                VTCompressionSessionInvalidate(session)
                throw EncoderError.noHardware(diag + ["UsingHW@create: \(atCreate.text)"])
            }
        } else {
            // below 17.4: the encoder list flag for the live session's EncoderID; no extra session
            listHardware = encoderListHardware(encoderID)
            diag.append("UsingHardwareAcceleratedVideoEncoder: not readable (iOS < 17.4); EncoderID \(encoderID ?? "unreadable (status \(idStatus))"), "
                        + "encoder list hardware flag \(listHardware.map { "\($0)" } ?? "missing (unknown)")")
        }

        let pixelRate = Double(width) * Double(height) * rate.fps
        let bitRate = Int(Double(config.bitRate1080p60) * pixelRate / (1920 * 1080 * 60))
        let frameBytes = bitRate / 8 / max(1, Int(rate.fps.rounded()))
        let hevc = config.codec == .hevc
        let sliceBytes = config.targetSlices > 1 && !hevc ? frameBytes / config.targetSlices : 0
        let (primaries, transfer, matrix) = colorTags(colorSpace)
        let profileName = x.profileName ?? (config.profile == .constrainedHigh ? "ConstrainedHigh_AutoLevel" : "ConstrainedBaseline_AutoLevel")

        // RealTime above 60 fps is gated (implicated in the high-frame-rate hangs)
        var realTime = config.realTime
        if realTime == true, rate.fps > 60.01, !x.realTimeInHFR {
            realTime = false
            diag.append("RealTime=true forced false above 60 fps (enable enc.realTimeInHFR to override)")
        }

        var props: [(String, String, CFString, CFTypeRef?)] = [
            ("enc.realTime", "RealTime", kVTCompressionPropertyKey_RealTime, realTime.map { $0 as CFBoolean }),
            ("enc.allowFrameReordering", "AllowFrameReordering", kVTCompressionPropertyKey_AllowFrameReordering, x.allowFrameReordering.map { $0 as CFBoolean }),
            ("enc.maxKeyFrameInterval", "MaxKeyFrameInterval", kVTCompressionPropertyKey_MaxKeyFrameInterval, x.maxKeyFrameInterval.map { $0 as CFNumber }),
            ("enc.maxKeyFrameIntervalDuration", "MaxKeyFrameIntervalDuration", kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, x.maxKeyFrameIntervalDuration.map { $0 as CFNumber }),
            ("enc.profile", "ProfileLevel", kVTCompressionPropertyKey_ProfileLevel,
             hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : profileConstant(profileName)),
            ("enc.entropy", "H264EntropyMode", kVTCompressionPropertyKey_H264EntropyMode,
             hevc ? nil : x.entropy.map { $0 == "CABAC" ? kVTH264EntropyMode_CABAC : kVTH264EntropyMode_CAVLC }),
            ("enc.bitrate1080p60", "AverageBitRate", kVTCompressionPropertyKey_AverageBitRate, bitRate as CFNumber),
            ("enc.dataRateFactor", "DataRateLimits", kVTCompressionPropertyKey_DataRateLimits,
             x.dataRateFactor.map { [min(Int(Double(bitRate) * $0), EncoderDefaults.maxBitRate) / 8, 1] as CFArray }),
            ("enc.prioritizeSpeed", "PrioritizeEncodingSpeedOverQuality", kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, config.prioritizeSpeed.map { $0 as CFBoolean }),
            ("enc.maximizePowerEfficiency", "MaximizePowerEfficiency", kVTCompressionPropertyKey_MaximizePowerEfficiency, x.maximizePowerEfficiency.map { $0 as CFBoolean }),
            ("enc.maxFrameDelayCount", "MaxFrameDelayCount", kVTCompressionPropertyKey_MaxFrameDelayCount, x.maxFrameDelayCount.map { $0 as CFNumber }),
        ]
        if x.colorTags {
            props += [
                ("enc.colorTags", "ColorPrimaries", kVTCompressionPropertyKey_ColorPrimaries, primaries),
                ("enc.colorTags", "TransferFunction", kVTCompressionPropertyKey_TransferFunction, transfer),
                ("enc.colorTags", "YCbCrMatrix", kVTCompressionPropertyKey_YCbCrMatrix, matrix),
            ]
        }
        if let fps = config.expectedFPSFromCapture ? rate.fps : config.expectedFPS {
            props.append(("enc.expectedFrameRate", "ExpectedFrameRate", kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber))
        }
        if sliceBytes > 0 {
            props.append(("enc.targetSlices", "MaxH264SliceBytes", kVTCompressionPropertyKey_MaxH264SliceBytes, sliceBytes as CFNumber))
        }
        var results: [String] = []
        var settingResults: [String: String?] = [:]
        for (id, name, key, value) in props {
            guard let value else { continue }
            bootCheckpoint("encoder: set \(name)")
            let s = VTSessionSetProperty(session, key: key, value: value)
            results.append("\(name)=\(describe(value)) \(s == noErr ? "ok" : "REJECTED \(s)")")
            settingResults[id] = s == noErr ? .some(nil) : .some("OSStatus \(s)")
        }
        for (key, value) in x.vtOverrides.sorted(by: { $0.key < $1.key }) {
            let cf = cfValue(value)
            bootCheckpoint("encoder: set vt.\(key) = \(value)")
            let s = VTSessionSetProperty(session, key: key as CFString, value: cf)
            results.append("vt.\(key)=\(value) \(s == noErr ? "ok" : "REJECTED \(s)")")
            settingResults["vt.\(key)"] = s == noErr ? .some(nil) : .some("OSStatus \(s)")
        }
        let level = copyProperty(session, kVTCompressionPropertyKey_ProfileLevel)
        results.append("readback ProfileLevel=\(level.map(describe) ?? "nil")")

        bootCheckpoint("encoder: properties done, PrepareToEncodeFrames begin")
        let prep = VTCompressionSessionPrepareToEncodeFrames(session)
        guard prep == noErr else {
            VTCompressionSessionInvalidate(session)
            throw EncoderError.prepare(prep)
        }
        bootCheckpoint("encoder: properties set, PrepareToEncodeFrames status \(prep)")
        if #available(iOS 17.4, *) {
            bootCheckpoint("encoder: readback after prepare begin")
            readbacks.append(("prepare", readHardware(session)))
            bootCheckpoint("encoder: readback after prepare done")
        }
        let warm = warmUp(session, width: Int(width), height: Int(height), rate: rate, frames: x.warmupFrames)
        if #available(iOS 17.4, *) { readbacks.append(("warm-up", readHardware(session))) }
        let keys = supportedKeys(session)

        for (stage, r) in readbacks { diag.append("UsingHW@\(stage): \(r.text)") }
        diag.append(warmupHeuristic(warm, width: width, height: height))
        for d in diag.suffix(readbacks.count + 1) { bootCheckpoint("diag " + d) }

        let hardware = readbacks.reversed().compactMap(\.1.bool).first ?? listHardware
        var warning: String?
        if listHardware == false {
            warning = "the encoder list says \(encoderID ?? "the session's encoder") is not hardware accelerated (iOS < 17.4 check); streaming anyway"
        } else if readbacks.contains(where: { $0.1.bool == false }) {
            warning = "hardware readback says false although the session was created with RequireHW; streaming anyway ("
                + readbacks.map { "\($0.0) \($0.1.bool.map { "\($0)" } ?? "unknown")" }.joined(separator: ", ") + ")"
        } else if hardware == nil, let last = readbacks.last {
            warning = "hardware readback unknown (\(last.1.text)); RequireHW was \(requireHardware ? "set" : "not available")"
        }
        var setup = EncoderSetup(
            config: config, width: width, height: height, rate: rate, bitRate: bitRate, sliceBytes: sliceBytes,
            hardware: hardware, hardwareWarning: warning, properties: results, warmupMicros: warm, diagnostics: diag
        )
        setup.supportedKeys = keys
        setup.settingResults = settingResults
        setup.encoderID = encoderID
        if #unavailable(iOS 17.4) {
            setup.hardwareSource = listHardware == nil ? "encoder list has no flag (iOS < 17.4)" : "encoder list (iOS < 17.4)"
        }
        setup.wireProfile = hevc ? UInt16(CF_PROFILE_HEVC_MAIN) : wireProfile(profileName)
        return (session, setup)
    }

    // MARK: Settings helpers

    static func profileConstant(_ name: String) -> CFString? {
        let table: [String: CFString] = [
            "ConstrainedBaseline_AutoLevel": kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel,
            "ConstrainedHigh_AutoLevel": kVTProfileLevel_H264_ConstrainedHigh_AutoLevel,
            "Baseline_AutoLevel": kVTProfileLevel_H264_Baseline_AutoLevel,
            "Main_AutoLevel": kVTProfileLevel_H264_Main_AutoLevel,
            "High_AutoLevel": kVTProfileLevel_H264_High_AutoLevel,
            "Baseline_3_1": kVTProfileLevel_H264_Baseline_3_1, "Baseline_4_0": kVTProfileLevel_H264_Baseline_4_0,
            "Baseline_4_1": kVTProfileLevel_H264_Baseline_4_1, "Baseline_4_2": kVTProfileLevel_H264_Baseline_4_2,
            "Baseline_5_1": kVTProfileLevel_H264_Baseline_5_1, "Baseline_5_2": kVTProfileLevel_H264_Baseline_5_2,
            "Main_4_1": kVTProfileLevel_H264_Main_4_1, "Main_4_2": kVTProfileLevel_H264_Main_4_2,
            "Main_5_1": kVTProfileLevel_H264_Main_5_1, "Main_5_2": kVTProfileLevel_H264_Main_5_2,
            "High_4_1": kVTProfileLevel_H264_High_4_1, "High_4_2": kVTProfileLevel_H264_High_4_2,
            "High_5_1": kVTProfileLevel_H264_High_5_1, "High_5_2": kVTProfileLevel_H264_High_5_2,
        ]
        return table[name]
    }

    static func wireProfile(_ name: String) -> UInt16 {
        if name.hasPrefix("ConstrainedHigh") { return UInt16(CF_PROFILE_CONSTRAINED_HIGH) }
        if name.hasPrefix("Main") { return UInt16(CF_PROFILE_MAIN) }
        if name.hasPrefix("High") { return UInt16(CF_PROFILE_HIGH) }
        return UInt16(CF_PROFILE_CONSTRAINED_BASELINE)
    }

    static func cfValue(_ v: SettingValue) -> CFTypeRef {
        switch v {
        case .bool(let b): return b as CFBoolean
        case .int(let i): return NSNumber(value: i)
        case .double(let d): return NSNumber(value: d)
        case .string(let s): return s as CFString
        case .list(let l): return l.map { cfValue($0) } as CFArray
        case .dict(let d): return Dictionary(uniqueKeysWithValues: d.map { ($0.key, cfValue($0.value)) }) as CFDictionary
        }
    }

    static func supportedKeys(_ session: VTSession) -> [VTKeyInfo] {
        var supported: CFDictionary?
        guard VTSessionCopySupportedPropertyDictionary(session, supportedPropertyDictionaryOut: &supported) == noErr,
              let dict = supported as? [String: Any] else { return [] }
        return dict.keys.sorted().map { key in
            let attrs = dict[key] as? [String: Any] ?? [:]
            let type = (attrs[kVTPropertyTypeKey as String] as? String).map { $0.replacingOccurrences(of: "PropertyType_", with: "") } ?? "?"
            let rw = (attrs[kVTPropertyReadWriteStatusKey as String] as? String).map { $0.replacingOccurrences(of: "PropertyReadWriteStatus_", with: "") } ?? "?"
            let minimum = (attrs[kVTPropertySupportedValueMinimumKey as String] as? NSNumber)?.doubleValue
            let maximum = (attrs[kVTPropertySupportedValueMaximumKey as String] as? NSNumber)?.doubleValue
            let values = (attrs[kVTPropertySupportedValueListKey as String] as? [Any])?.map { "\($0)" } ?? []
            let (status, live) = copyPropertyStatus(session, key as CFString)
            return VTKeyInfo(key: key, type: type, readWrite: rw, minimum: minimum, maximum: maximum, values: values,
                             liveValue: live.map(describe) ?? "status \(status)", isPublic: PublicAPI.vtKeys.contains(key))
        }
    }

    // MARK: Diagnostics (setup time only)

    @available(iOS 17.4, *)
    private static func readHardware(_ session: VTSession) -> BoolReadback {
        let (status, value) = copyPropertyStatus(session, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder)
        guard let value else { return BoolReadback(status: status, type: "nil", value: "nil", bool: nil) }
        let id = CFGetTypeID(value)
        let type = "\(CFCopyTypeIDDescription(id) as String? ?? "?")#\(id)"
        var bool: Bool?
        if id == CFBooleanGetTypeID() {
            bool = CFBooleanGetValue(unsafeDowncast(value, to: CFBoolean.self))
        } else if id == CFNumberGetTypeID() {
            var n: Int64 = -1
            if CFNumberGetValue(unsafeDowncast(value, to: CFNumber.self), .sInt64Type, &n), n == 0 || n == 1 { bool = n == 1 }
        }
        return BoolReadback(status: status, type: type, value: cfDescription(value), bool: status == noErr ? bool : nil)
    }

    private static func deviceLine() -> String {
        var u = utsname()
        uname(&u)
        let machine = withUnsafeBytes(of: &u.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return "device \(machine), \(ProcessInfo.processInfo.operatingSystemVersionString), thermal \(ProcessInfo.processInfo.thermalState.name)"
    }

    // no probe sessions: one never returned and rebooted the phone

    static let hardwareHEVC: Bool = {
        var list: CFArray?
        guard VTCopyVideoEncoderList(nil, &list) == noErr, let entries = list as? [[String: Any]] else { return false }
        return entries.contains {
            ($0[kVTVideoEncoderList_CodecType as String] as? NSNumber)?.uint32Value == kCMVideoCodecType_HEVC
                && ($0[kVTVideoEncoderList_IsHardwareAccelerated as String] as? NSNumber)?.boolValue == true
        }
    }()

    /// The list's hardware flag for one encoder ID; nil when the ID or the flag is missing (read as unknown).
    private static func encoderListHardware(_ id: String?) -> Bool? {
        guard let id else { return nil }
        var list: CFArray?
        guard VTCopyVideoEncoderList(nil, &list) == noErr, let entries = list as? [[String: Any]],
              let entry = entries.first(where: { $0[kVTVideoEncoderList_EncoderID as String] as? String == id }) else { return nil }
        return (entry[kVTVideoEncoderList_IsHardwareAccelerated as String] as? NSNumber)?.boolValue
    }

    private static func encoderList(picked: String?) -> [String] {
        var list: CFArray?
        let st = VTCopyVideoEncoderList(nil, &list)
        guard st == noErr, let entries = list as? [[String: Any]] else { return ["VTCopyVideoEncoderList: status \(st)"] }
        let h264 = entries.filter { ($0[kVTVideoEncoderList_CodecType as String] as? NSNumber)?.uint32Value == kCMVideoCodecType_H264 }
        if h264.isEmpty { return ["VTCopyVideoEncoderList: \(entries.count) encoders, none for avc1"] }
        return h264.map { e in
            let id = e[kVTVideoEncoderList_EncoderID as String] as? String ?? "nil"
            let name = e[kVTVideoEncoderList_EncoderName as String] as? String ?? "nil"
            let hw = (e[kVTVideoEncoderList_IsHardwareAccelerated as String] as? NSNumber).map { "\($0.boolValue)" } ?? "absent"
            return "encoder list avc1: \(id) \"\(name)\" IsHardwareAccelerated \(hw)\(id == picked ? " ← session" : "")"
        }
    }

    private static func warmupHeuristic(_ warm: [Double], width: Int32, height: Int32) -> String {
        guard !warm.isEmpty else { return "warm-up: no frames timed" }
        let steady = warm.count > 10 ? Array(warm.dropFirst(10)) : warm
        let median = steady.sorted()[steady.count / 2]
        let scaled = median * (1920.0 * 1080.0) / (Double(width) * Double(height))
        // no verdict from timing: the hardware encoder took 6.2 ms per noise frame; the readback decides
        return String(format: "warm-up encode median %.0f µs over %d frames (%.0f µs per 1080p-equivalent; noise frames, worst case)",
                      median, steady.count, scaled)
    }

    /// frames: nil = automatic (30 to 240 until stable), 0 = none, N = exactly N.
    private static func warmUp(_ session: VTCompressionSession, width: Int, height: Int, rate: FrameRate, frames: Int? = nil) -> [Double] {
        if frames == 0 {
            bootCheckpoint("encoder: warm-up skipped (enc.warmupFrames = 0)")
            return []
        }
        bootCheckpoint("encoder: warm-up GetPixelBufferPool begin")
        guard let pool = VTCompressionSessionGetPixelBufferPool(session) else {
            bootCheckpoint("encoder: warm-up no pixel buffer pool")
            return []
        }
        bootCheckpoint("encoder: warm-up CVPixelBufferPoolCreatePixelBuffer begin")
        var buffer: CVPixelBuffer?
        let bst = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        bootCheckpoint("encoder: warm-up CVPixelBufferPoolCreatePixelBuffer status \(bst)")
        guard let buffer else { return [] }
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        let usPerTick = Double(tb.numer) / Double(tb.denom) / 1000
        var times: [Double] = []
        // fresh noise so the encoder can't skip; xorshift because ChaCha20 cost 2 to 4 ms a frame
        var seed = UInt64(truncatingIfNeeded: mach_continuous_time()) | 1
        for i in 0..<(frames ?? 240) {
            CVPixelBufferLockBaseAddress(buffer, [])
            for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
                if let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) {
                    seed = fillNoise(base, CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane), seed: seed)
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            if i == 0 { bootCheckpoint("encoder: warm-up first noise fill done") }
            let pts = CMTime(value: Int64(i) * rate.value, timescale: rate.timescale)
            bootCheckpoint("encoder: warm-up \(i) encode")
            let t0 = mach_continuous_time()
            let est = VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: pts, duration: .invalid,
                                                      frameProperties: nil, sourceFrameRefcon: cf_warmup_refcon(), infoFlagsOut: nil)
            let t1 = mach_continuous_time()
            let cst = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            times.append(Double(mach_continuous_time() - t0) * usPerTick)
            bootCheckpoint(String(format: "encoder: warm-up %d EncodeFrame %d (%.0f µs), CompleteFrames %d, total %.0f µs",
                                  i, est, Double(t1 - t0) * usPerTick, cst, times[i]))
            if frames == nil, times.count >= 30 {
                let last = times.suffix(10).sorted()
                if last[9] - last[0] <= 0.25 * last[5] { break }
            }
        }
        return times
    }

    private static func fillNoise(_ base: UnsafeMutableRawPointer, _ count: Int, seed: UInt64) -> UInt64 {
        var x = seed
        let words = count / 8
        let p = base.bindMemory(to: UInt64.self, capacity: words)
        for w in 0..<words {
            x ^= x << 13
            x ^= x >> 7
            x ^= x << 17
            p[w] = x
        }
        for b in (words * 8)..<count {
            x ^= x << 13
            x ^= x >> 7
            x ^= x << 17
            base.storeBytes(of: UInt8(truncatingIfNeeded: x), toByteOffset: b, as: UInt8.self)
        }
        return x
    }

    private static func colorTags(_ space: AVCaptureColorSpace) -> (CFString, CFString, CFString) {
        switch space {
        case .HLG_BT2020:
            (kCVImageBufferColorPrimaries_ITU_R_2020, kCVImageBufferTransferFunction_ITU_R_2100_HLG, kCVImageBufferYCbCrMatrix_ITU_R_2020)
        case .P3_D65:
            (kCVImageBufferColorPrimaries_P3_D65, kCVImageBufferTransferFunction_ITU_R_709_2, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        default:
            (kCVImageBufferColorPrimaries_ITU_R_709_2, kCVImageBufferTransferFunction_ITU_R_709_2, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        }
    }

    /// VTSessionCopyProperty returns a +1 reference through a raw pointer.
    private static func copyProperty(_ session: VTSession, _ key: CFString) -> CFTypeRef? {
        copyPropertyStatus(session, key).1
    }

    /// Same, keeping the status. Any value returned is consumed even when the status is an error.
    private static func copyPropertyStatus(_ session: VTSession, _ key: CFString) -> (OSStatus, CFTypeRef?) {
        let out = UnsafeMutablePointer<Unmanaged<CFTypeRef>?>.allocate(capacity: 1)
        out.initialize(to: nil)
        defer { out.deallocate() }
        let status = VTSessionCopyProperty(session, key: key, allocator: nil, valueOut: out)
        return (status, out.pointee?.takeRetainedValue())
    }

    private static func cfDescription(_ v: CFTypeRef) -> String { CFCopyDescription(v) as String? ?? "?" }

    private static func describe(_ v: CFTypeRef) -> String {
        if let s = v as? String { return s.replacingOccurrences(of: "H264_", with: "") }
        if let a = v as? [Any] { return "[" + a.map { "\($0)" }.joined(separator: ",") + "]" }
        return "\(v)"
    }
}
