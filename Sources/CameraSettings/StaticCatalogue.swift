import Foundation

/// Hand-maintained settings. IDs are stable forever: never delete an entry (the schema test enforces it).
public enum StaticCatalogue {
    // Evidence strings, so every gate cites what happened on this phone.
    static let llrcEvidence = "EnableLowLatencyRateControl caused -12912 encoder errors and made this iPhone restart three times."
    static let hfrEvidence = "Very high frame rates have frozen the hardware encoder on its first frame. 120 fps capture and encode made this iPhone kernel panic and restart on 2026-11-10."
    static let rtEvidence = "Real-time Mach policy: a wrong computation value gets the thread demoted or starves other work."
    static let wireEvidence = "Changes the bytes sent to the computer; the receiver expects the standard layout."
    static let privateEvidence = "Private API: undocumented, may change or crash across iOS releases. Set through KVC with an exception barrier."

    static let qosChoices: [ValueKind.Choice] = [
        .init("default", .string("default")), .init("background", .string("background")), .init("utility", .string("utility")),
        .init("userInitiated", .string("userInitiated")), .init("userInteractive", .string("userInteractive")),
    ]

    static func onOff(_ id: String, _ group: String, _ title: String, _ info: String, _ scope: ApplyScope,
                      shipped: Bool? = nil, gate: Gate? = nil, perDevice: Bool = false) -> SettingDescriptor {
        SettingDescriptor(id, group: group, title: title, info: info, kind: .bool, scope: scope,
                          shipped: shipped.map { .set(.bool($0)) } ?? .notSet, gate: gate, perDevice: perDevice)
    }

    public static let all: [SettingDescriptor] = encoder + session + output + connection + device + threads + socket + proto + app + build + privateAPI
        + lowLatency + experimental

    // MARK: Encoder (VideoToolbox; most changes rebuild the single encoder session)

    static let encoder: [SettingDescriptor] = [
        onOff("enc.spec.requireHW", "Encoder", "Require hardware encoder (spec)",
              "kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder at create. Never falls back to a slow software encoder.",
              .encoderRebuild, shipped: true),
        onOff("enc.spec.enableHW", "Encoder", "Enable hardware encoder (spec)",
              "kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder at create.", .encoderRebuild),
        onOff("enc.spec.lowLatencyRC", "Encoder", "Low-latency rate control (spec)",
              "kVTVideoEncoderSpecification_EnableLowLatencyRateControl at create.", .encoderRebuild,
              gate: Gate(.hangsThisDevice, "Can freeze the encoder and may require restarting the phone", evidence: llrcEvidence)),
        SettingDescriptor("enc.spec.encoderID", group: "Encoder", title: "Encoder ID (spec)",
                          info: "kVTVideoEncoderSpecification_EncoderID; the list comes from VTCopyVideoEncoderList.",
                          kind: .string, scope: .encoderRebuild),
        SettingDescriptor("enc.codec", group: "Encoder", title: "Codec",
                          info: "H.264 is the only output path implemented (AVCC scan, SPS/PPS, SEI). HEVC would need a new output path and receiver support.",
                          kind: .choice([.init("H.264", .string("h264")), .init("HEVC (not implemented)", .string("hevc"))]),
                          scope: .encoderRebuild, shipped: .set(.string("h264")),
                          gate: Gate(.receiverMayMisparse, "Receiver may misparse", evidence: wireEvidence)),
        SettingDescriptor("enc.profile", group: "Encoder", title: "Profile / level",
                          info: "kVTCompressionPropertyKey_ProfileLevel. Constrained Baseline is the most compatible; Constrained High compresses better. There is no fixed-level Constrained Baseline constant, so Baseline_x_y are listed instead.",
                          kind: .choice(["ConstrainedBaseline_AutoLevel", "ConstrainedHigh_AutoLevel", "Baseline_AutoLevel", "Main_AutoLevel", "High_AutoLevel",
                                         "Baseline_3_1", "Baseline_4_0", "Baseline_4_1", "Baseline_4_2", "Baseline_5_1", "Baseline_5_2",
                                         "Main_4_1", "Main_4_2", "Main_5_1", "Main_5_2", "High_4_1", "High_4_2", "High_5_1", "High_5_2"].map { .init($0, .string($0)) }),
                          scope: .encoderRebuild, shipped: .set(.string("ConstrainedBaseline_AutoLevel"))),
        SettingDescriptor("enc.entropy", group: "Encoder", title: "Entropy mode",
                          info: "kVTCompressionPropertyKey_H264EntropyMode. CABAC needs Main/High.",
                          kind: .choice([.init("CAVLC", .string("CAVLC")), .init("CABAC", .string("CABAC"))]),
                          scope: .encoderRebuild, shipped: .set(.string("CAVLC"))),
        SettingDescriptor("enc.bitrate1080p60", group: "Encoder", title: "Average bitrate at 1080p60",
                          info: "kVTCompressionPropertyKey_AverageBitRate, scaled by pixel rate for other formats. Higher looks sharper and uses more bandwidth. Above 50 Mbit/s asks first: 150 Mbit/s made this iPhone restart.",
                          kind: .int(min: 1_000_000, max: 240_000_000, unit: "bit/s"), scope: .encoderRebuild, shipped: .set(.int(50_000_000))),
        SettingDescriptor("enc.dataRateFactor", group: "Encoder", title: "DataRateLimits (× average, per second)",
                          info: "kVTCompressionPropertyKey_DataRateLimits = factor × average bytes per 1 s, capped at 200 Mbps. Not set = DataRateLimits is not set at all.",
                          kind: .double(min: 1.0, max: 10.0, unit: "×"), scope: .encoderRebuild, shipped: .set(.double(2.0))),
        onOff("enc.realTime", "Encoder", "RealTime",
              "kVTCompressionPropertyKey_RealTime. On paces the encoder to the frame rate, which adds delay per frame. Above 60 fps it also needs enc.realTimeInHFR.",
              .encoderRebuild, shipped: false),
        onOff("enc.realTimeInHFR", "Encoder", "Allow RealTime=true above 60 fps",
              "Without this, RealTime is forced false in high-frame-rate modes.", .encoderRebuild,
              gate: Gate(.hangsThisDevice, "Linked to encoder freezes in high-frame-rate modes", evidence: hfrEvidence)),
        SettingDescriptor("enc.expectedFrameRate", group: "Encoder", title: "ExpectedFrameRate",
                          info: "kVTCompressionPropertyKey_ExpectedFrameRate. 0 = the capture rate. Above 60 asks first: 120 fps made this iPhone restart.",
                          kind: .double(min: 0, max: FrameRateLimits.maxFPS, unit: "fps"), scope: .encoderRebuild),
        onOff("enc.allowFrameReordering", "Encoder", "AllowFrameReordering",
              "kVTCompressionPropertyKey_AllowFrameReordering (B-frames).", .encoderRebuild, shipped: false),
        SettingDescriptor("enc.maxKeyFrameInterval", group: "Encoder", title: "MaxKeyFrameInterval",
                          info: "Frames between keyframes; 0 = unlimited (IDR only on connect/request).",
                          kind: .int(min: 0, max: 100_000, unit: "frames"), scope: .encoderRebuild, shipped: .set(.int(0))),
        SettingDescriptor("enc.maxKeyFrameIntervalDuration", group: "Encoder", title: "MaxKeyFrameIntervalDuration",
                          info: "Seconds between keyframes; 0 = unlimited.",
                          kind: .double(min: 0, max: 3600, unit: "s"), scope: .encoderRebuild, shipped: .set(.double(0))),
        onOff("enc.prioritizeSpeed", "Encoder", "PrioritizeEncodingSpeedOverQuality",
              "Favors encoding speed over picture quality.", .encoderRebuild, shipped: true),
        onOff("enc.maximizePowerEfficiency", "Encoder", "MaximizePowerEfficiency", "", .encoderRebuild, shipped: false),
        SettingDescriptor("enc.maxFrameDelayCount", group: "Encoder", title: "MaxFrameDelayCount",
                          info: "kVTCompressionPropertyKey_MaxFrameDelayCount. Many hardware encoders reject it.",
                          kind: .int(min: 0, max: 64, unit: "frames"), scope: .encoderRebuild),
        SettingDescriptor("enc.targetSlices", group: "Encoder", title: "Slices per frame (MaxH264SliceBytes)",
                          info: "Sets MaxH264SliceBytes = frame bytes / slices when > 1. Many hardware encoders ignore it and send one slice per frame.",
                          kind: .int(min: 1, max: 32, unit: "slices"), scope: .encoderRebuild, shipped: .set(.int(1))),
        onOff("enc.colorTags", "Encoder", "Color tags from capture color space",
              "Sets ColorPrimaries/TransferFunction/YCbCrMatrix from the device color space.", .encoderRebuild, shipped: true),
        SettingDescriptor("enc.warmupFrames", group: "Encoder", title: "Warm-up frames",
                          info: "Noise frames encoded before the first real frame. Not set = automatic (30 to 240 until stable). 0 = none. Fewer frames make format switches faster.",
                          kind: .int(min: 0, max: 240, unit: "frames"), scope: .encoderRebuild),
        SettingDescriptor("enc.setupTimeout", group: "Encoder", title: "Encoder setup watchdog",
                          info: "Seconds before a hung encoder setup is reported (normal setup ~0.3 s).",
                          kind: .double(min: 1, max: 60, unit: "s"), scope: .live, shipped: .set(.double(10))),
        onOff("enc.flushEachFrame", "Encoder", "CompleteFrames after every submit",
              "Waits for each frame to finish encoding. Blocks the capture thread.", .live),
        onOff("enc.allowRefusedFormats", "Encoder", "Allow formats refused by StreamLimits",
              "Lets the computer and automatic switches use formats that StreamLimits refuses (above 60 fps, beyond level 5.2, or failed on test). Formats you pick yourself only need the warning.",
              .live, gate: Gate(.hangsThisDevice, "Can freeze the encoder and may require restarting the phone", evidence: hfrEvidence)),
        SettingDescriptor("enc.maxInFlight", group: "Encoder", title: "Frames in the encoder at most",
                          info: "A camera frame that arrives while this many are still being encoded is skipped, so a slow encoder never holds camera buffers or queues old frames. Not set = no limit (the low latency profile uses 3).",
                          kind: .int(min: 0, max: 8, unit: "frames"), scope: .live),
    ]

    // MARK: Capture session

    static let session: [SettingDescriptor] = [
        SettingDescriptor("sess.preset", group: "Session", title: "sessionPreset",
                          info: "inputPriority (shipped) lets activeFormat decide.",
                          kind: .choice(["inputPriority", "high", "medium", "low", "photo", "hd1280x720", "hd1920x1080", "hd4K3840x2160", "vga640x480", "cif352x288", "iFrame960x540", "iFrame1280x720"].map { .init($0, .string($0)) }),
                          scope: .sessionReconfigure, shipped: .set(.string("inputPriority"))),
        onOff("sess.autoWideColor", "Session", "automaticallyConfiguresCaptureDeviceForWideColor",
              "Shipped off so activeColorSpace sticks.", .sessionReconfigure, shipped: false),
        onOff("sess.usesApplicationAudioSession", "Session", "usesApplicationAudioSession", "", .sessionReconfigure),
        onOff("sess.autoConfigAppAudioSession", "Session", "automaticallyConfiguresApplicationAudioSession", "", .sessionReconfigure),
        onOff("sess.multitasking", "Session", "isMultitaskingCameraAccessEnabled",
              "Keeps the camera streaming in Picture in Picture (iOS 18+ with the voip background mode). Closing PiP pauses the camera. Below iOS 18 the camera pauses while you are in another app and resumes when you come back.",
              .sessionReconfigure, shipped: true),
    ]

    // MARK: Video data output

    static let output: [SettingDescriptor] = [
        onOff("out.discardLate", "Video output", "alwaysDiscardsLateVideoFrames",
              "Queue depth 1 (TN2445).", .sessionReconfigure, shipped: true),
        SettingDescriptor("out.pixelFormat", group: "Video output", title: "Pixel format override",
                          info: "FourCC from availableVideoPixelFormatTypes. Not set = the format picker's choice (native 420v).",
                          kind: .string, scope: .sessionReconfigure),
        onOff("out.autoBufferDimensions", "Video output", "automaticallyConfiguresOutputBufferDimensions", "", .sessionReconfigure),
        onOff("out.previewSized", "Video output", "deliversPreviewSizedOutputBuffers", "Smaller buffers; the stream would change size.", .sessionReconfigure),
        SettingDescriptor("out.queueQoS", group: "Video output", title: "Delegate queue QoS",
                          info: "com.tetherly.dev.camera.video queue QoS.", kind: .choice(qosChoices), scope: .nextLaunch, shipped: .set(.string("userInteractive"))),
    ]

    // MARK: Connection

    static let connection: [SettingDescriptor] = [
        SettingDescriptor("conn.stabilization", group: "Connection", title: "preferredVideoStabilizationMode",
                          info: "Stabilization buffers frames; shipped off.",
                          kind: .choice(["off", "standard", "cinematic", "cinematicExtended", "cinematicExtendedEnhanced", "previewOptimized", "auto"].map { .init($0, .string($0)) }),
                          scope: .sessionReconfigure, shipped: .set(.string("off"))),
        SettingDescriptor("conn.rotationAngle", group: "Connection", title: "videoRotationAngle",
                          info: "Rotates the delivered buffers (costs a rotation in the ISP). Not set = sensor orientation.",
                          kind: .double(min: 0, max: 270, unit: "°"), scope: .sessionReconfigure),
        onOff("conn.mirrored", "Connection", "isVideoMirrored", "Sets automaticallyAdjustsVideoMirroring = false first.", .sessionReconfigure),
    ]

    // MARK: Camera device (per camera)

    static func dev(_ id: String, _ title: String, _ info: String, _ kind: ValueKind, shipped: SettingState = .notSet) -> SettingDescriptor {
        SettingDescriptor(id, group: "Camera", title: title, info: info, kind: kind, scope: .live, shipped: shipped, perDevice: true)
    }

    static let device: [SettingDescriptor] = [
        dev("dev.colorSpace", "activeColorSpace", "sRGB shipped (avoids P3 processing).",
            .choice(["sRGB", "P3_D65", "HLG_BT2020", "appleLog", "appleLog2"].map { .init($0, .string($0)) }), shipped: .set(.string("sRGB"))),
        dev("dev.faceDrivenAE", "Face-driven auto exposure", "Shipped off (and its automatic adjustment off).", .bool, shipped: .set(.bool(false))),
        dev("dev.faceDrivenAF", "Face-driven auto focus", "", .bool),
        dev("dev.autoVideoFrameRate", "Auto video frame rate (iOS 18)", "Shipped off where supported.", .bool, shipped: .set(.bool(false))),
        dev("dev.lowLightBoostAuto", "automaticallyEnablesLowLightBoostWhenAvailable", "Low-light boost lengthens exposure and lowers fps.", .bool),
        dev("dev.videoHDR", "Video HDR", "Sets automaticallyAdjustsVideoHDREnabled = false, then isVideoHDREnabled.", .bool),
        dev("dev.gdc", "Geometric distortion correction", "isGeometricDistortionCorrectionEnabled.", .bool),
        dev("dev.globalToneMapping", "Global tone mapping", "", .bool),
        dev("dev.subjectAreaMonitoring", "Subject-area change monitoring", "", .bool),
        dev("dev.focusMode", "Focus mode", "", .choice([.init("locked", .int(0)), .init("autoFocus", .int(1)), .init("continuousAutoFocus", .int(2))])),
        dev("dev.focusPOI", "Focus point of interest", "\"x,y\" in 0…1.", .string),
        dev("dev.smoothAutoFocus", "Smooth autofocus", "", .bool),
        dev("dev.afRange", "Autofocus range restriction", "", .choice([.init("none", .int(0)), .init("near", .int(1)), .init("far", .int(2))])),
        dev("dev.lensPosition", "Lens position (locks focus)", "", .double(min: 0, max: 1, unit: nil)),
        dev("dev.exposureMode", "Exposure mode", "", .choice([.init("locked", .int(0)), .init("autoExpose", .int(1)), .init("continuousAutoExposure", .int(2)), .init("custom", .int(3))])),
        dev("dev.exposurePOI", "Exposure point of interest", "\"x,y\" in 0…1.", .string),
        dev("dev.customExposure", "Custom exposure duration", "Seconds; with dev.customISO uses setExposureModeCustom.", .double(min: 0.00001, max: 1, unit: "s")),
        dev("dev.customISO", "Custom ISO", "", .double(min: 1, max: 10000, unit: nil)),
        dev("dev.exposureBias", "Exposure target bias", "EV.", .double(min: -8, max: 8, unit: "EV")),
        dev("dev.maxExposureDuration", "activeMaxExposureDuration", "Caps auto exposure so it never exceeds a frame time (low-light stutter). Seconds.", .double(min: 0.00001, max: 1, unit: "s")),
        dev("dev.wbMode", "White balance mode", "", .choice([.init("locked", .int(0)), .init("autoWhiteBalance", .int(1)), .init("continuousAutoWhiteBalance", .int(2))])),
        dev("dev.wbTemperature", "White balance temperature", "Kelvin; with dev.wbTint locks white balance.", .double(min: 1000, max: 15000, unit: "K")),
        dev("dev.wbTint", "White balance tint", "", .double(min: -150, max: 150, unit: nil)),
        dev("dev.zoom", "videoZoomFactor", "", .double(min: 1, max: 200, unit: "×")),
        dev("dev.zoomRampRate", "Zoom ramp rate", "Ramps to dev.zoom at this rate (powers of 2 per second) instead of jumping.", .double(min: 0.1, max: 64, unit: nil)),
        dev("dev.torchMode", "Torch mode", "", .choice([.init("off", .int(0)), .init("on", .int(1)), .init("auto", .int(2))])),
        dev("dev.torchLevel", "Torch level", "", .double(min: 0.01, max: 1, unit: nil)),
        dev("dev.frameRateOverride", "Frame duration override (min fps)", "Sets activeVideoMaxFrameDuration to 1/fps (allows variable rate down to it). Not set = locked to the selected rate. Above 60 asks first: 120 fps made this iPhone restart.", .double(min: 1, max: FrameRateLimits.maxFPS, unit: "fps")),
        dev("dev.depthFormat", "activeDepthDataFormat", "Index into the active format's supportedDepthDataFormats; -1 = none.", .int(min: -1, max: 64, unit: nil)),
        SettingDescriptor("dev.preferBinned", group: "Camera", title: "Prefer binned formats",
                          info: "When a resolution and rate exist in binned and non-binned variants, pick the binned one. Binned readout is faster (lower delay) and costs a little fine detail.",
                          kind: .bool, scope: .sessionReconfigure, shipped: .set(.bool(true))),
        SettingDescriptor("dev.centerStage", group: "Camera", title: "Center Stage (class)", info: "AVCaptureDevice.isCenterStageEnabled; requires the control mode to allow the app.",
                          kind: .bool, scope: .live),
        SettingDescriptor("dev.centerStageControlMode", group: "Camera", title: "Center Stage control mode (class)", info: "user / app / cooperative.",
                          kind: .choice([.init("user", .int(0)), .init("app", .int(1)), .init("cooperative", .int(2))]), scope: .live),
    ]

    // MARK: Threads and scheduling

    static let threads: [SettingDescriptor] = [
        SettingDescriptor("thr.sessionQueueQoS", group: "Threads", title: "Session queue QoS", info: "com.tetherly.dev.camera.session (configuration, benches).",
                          kind: .choice(qosChoices), scope: .nextLaunch),
        SettingDescriptor("thr.transportQoS", group: "Threads", title: "Transport thread QoS", info: "com.tetherly.dev.camera.transport pthread (accept, sideband, FrameTiming).",
                          kind: .choice(qosChoices), scope: .nextLaunch, shipped: .set(.string("userInteractive"))),
        SettingDescriptor("thr.transportRT", group: "Threads", title: "Transport thread real-time policy",
                          info: "THREAD_TIME_CONSTRAINT_POLICY as {\"period\":µs,\"computation\":µs,\"constraint\":µs,\"preemptible\":0/1}. Suggested 16667/2000/8000/1.",
                          kind: .json, scope: .live, gate: Gate(.realTimePolicy, "Real-time Mach policy", evidence: rtEvidence)),
        SettingDescriptor("thr.transportPrecedence", group: "Threads", title: "Transport thread precedence (importance)",
                          info: "THREAD_PRECEDENCE_POLICY importance.", kind: .int(min: -64, max: 64, unit: nil), scope: .live,
                          gate: Gate(.realTimePolicy, "Mach scheduling policy", evidence: rtEvidence)),
        SettingDescriptor("thr.captureRT", group: "Threads", title: "Capture delegate thread real-time policy",
                          info: "Applied from inside the capture callback to a GCD worker thread the app does not own. Same JSON as thr.transportRT.",
                          kind: .json, scope: .live, gate: Gate(.realTimePolicy, "Real-time policy on a system-owned thread", evidence: rtEvidence)),
        SettingDescriptor("thr.encoderRT", group: "Threads", title: "Encoder callback (send) thread real-time policy",
                          info: "Applied from inside the VideoToolbox output callback (where frames are sent). Same JSON as thr.transportRT.",
                          kind: .json, scope: .live, gate: Gate(.realTimePolicy, "Real-time policy on a VideoToolbox thread", evidence: rtEvidence)),
        SettingDescriptor("thr.sendMode", group: "Threads", title: "Send path",
                          info: "Frames are written from the VideoToolbox output callback (no thread hop). A separate send queue is not implemented in this build.",
                          kind: .choice([.init("callback", .string("callback")), .init("queue (not implemented)", .string("queue"))]),
                          scope: .live, shipped: .set(.string("callback"))),
    ]

    // MARK: Socket (video socket; sideband keeps its shipped options)

    static func sock(_ id: String, _ title: String, _ info: String, _ kind: ValueKind, shipped: SettingState = .notSet, gate: Gate? = nil) -> SettingDescriptor {
        SettingDescriptor(id, group: "Socket", title: title, info: info, kind: kind, scope: .live, shipped: shipped, gate: gate)
    }

    static let socket: [SettingDescriptor] = [
        sock("sock.nodelay", "TCP_NODELAY", "", .bool, shipped: .set(.bool(true))),
        // the 512 KB, 16 KB and VI defaults came from a test build, not a measurement
        sock("sock.sndbuf", "SO_SNDBUF",
             "Default 512 KB (about 80 ms of 1080p60). Larger buffers let stale frames pile up when the computer falls behind; smaller ones block writes sooner unless drop-to-IDR is set.",
             .int(min: 8192, max: 8 << 20, unit: "bytes"), shipped: .set(.int(512 << 10))),
        sock("sock.rcvbuf", "SO_RCVBUF", "", .int(min: 8192, max: 8 << 20, unit: "bytes")),
        sock("sock.notsentLowat", "TCP_NOTSENT_LOWAT", "Default 16 KB: the socket reports writable only when less than this is unsent.",
             .int(min: 1024, max: 8 << 20, unit: "bytes"), shipped: .set(.int(16 << 10))),
        sock("sock.serviceType", "SO_NET_SERVICE_TYPE", "Default VI (interactive video). Marks traffic only; XNU applies no background congestion control on loopback.",
             .choice([.init("BE", .int(0)), .init("BK_SYS", .int(1)), .init("BK", .int(2)), .init("RD", .int(3)), .init("OAM", .int(4)),
                      .init("AV", .int(5)), .init("RV", .int(6)), .init("VI", .int(7)), .init("VO", .int(8)), .init("SIG", .int(9))]),
             shipped: .set(.int(7))),
        sock("sock.keepalive", "SO_KEEPALIVE", "", .bool),
        sock("sock.keepidle", "TCP_KEEPALIVE (idle)", "", .int(min: 1, max: 7200, unit: "s")),
        sock("sock.keepintvl", "TCP_KEEPINTVL", "", .int(min: 1, max: 3600, unit: "s")),
        sock("sock.keepcnt", "TCP_KEEPCNT", "", .int(min: 1, max: 100, unit: nil)),
        sock("sock.writeMode", "Write mode", "One writev per access unit (shipped) or one write per NAL.",
             .choice([.init("writev per AU", .int(0)), .init("write per NAL", .int(1))]), shipped: .set(.int(0))),
        sock("sock.dropToIDRBytes", "Drop-to-next-IDR backlog limit",
             "Skip frames while more than this many bytes are queued in the socket (SO_NWRITE), then resync on an IDR. Not set = queue and block (shipped).",
             .int(min: 16 << 10, max: 8 << 20, unit: "bytes")),
        sock("sock.trafficClass", "SO_TRAFFIC_CLASS", "Not in the public SDK headers; shown for completeness.", .int(min: 0, max: 1000, unit: nil),
             gate: Gate(.privateAPI, "Private socket option", evidence: privateEvidence)),
    ]

    // MARK: Protocol (wire format; receiver must agree)

    static let wireGate = Gate(.receiverMayMisparse, "Receiver may misparse", evidence: wireEvidence)
    static let proto: [SettingDescriptor] = [
        onOff("proto.sei", "Protocol", "frameId SEI", "Turning it off removes the SEI from every AU.", .live, shipped: true, gate: wireGate),
        onOff("proto.aud", "Protocol", "AUD after slices", "Without it the receiver closes an AU only at the next start code (+1 frame latency).", .live, shipped: true, gate: wireGate),
        onOff("proto.frameTiming", "Protocol", "FrameTiming messages", "Sideband per-frame timing.", .live, shipped: true, gate: wireGate),
    ]

    // MARK: App and system

    static let app: [SettingDescriptor] = [
        onOff("app.idleTimerDisabled", "App", "Keep screen awake while streaming", "UIApplication.isIdleTimerDisabled.", .live, shipped: true),
        onOff("app.pipAutoStart", "App", "Start PiP automatically when leaving the app", "canStartPictureInPictureAutomaticallyFromInline.", .live, shipped: true),
        SettingDescriptor("app.previewDivisor", group: "App", title: "Preview/PiP frame-rate divisor",
                          info: "Feed every Nth frame to the preview layer (2 = 30 fps PiP at 60 fps capture). Not set = every frame.",
                          kind: .int(min: 1, max: 8, unit: nil), scope: .live),
        onOff("app.pipHideControls", "App", "Hide PiP playback controls", "AVPictureInPictureController controlsStyle via KVC.", .live,
              gate: Gate(.privateAPI, "Private API", evidence: privateEvidence)),
        SettingDescriptor("app.audioSession", group: "App", title: "Audio session",
                          info: "Default playback / moviePlayback (with mixWithOthers): records nothing, headphones keep their route, other apps' audio keeps playing, and PiP starts automatically when leaving the app. Not set = never touch AVAudioSession; PiP then starts on leaving the app through a temporary playback + mixWithOthers session, released when PiP ends.",
                          kind: .choice([.init("playAndRecord / videoChat", .string("playAndRecord.videoChat")),
                                         .init("playAndRecord / default", .string("playAndRecord.default")),
                                         .init("playback / moviePlayback", .string("playback.moviePlayback")),
                                         .init("ambient", .string("ambient.default"))]),
                          scope: .live, shipped: .set(.string("playback.moviePlayback"))),
        onOff("app.audioMixWithOthers", "App", "Audio option: mixWithOthers",
              "Used with the audio session. Default on: other apps' audio keeps playing.", .live, shipped: true),
        onOff("app.audioDefaultToSpeaker", "App", "Audio option: defaultToSpeaker",
              "Only with playAndRecord. Forces the built-in speaker instead of the receiver/headphones route.", .live),
        onOff("app.audioAllowBluetoothA2DP", "App", "Audio option: allowBluetoothA2DP", "Only with playAndRecord.", .live),
        onOff("app.audioAllowBluetoothHFP", "App", "Audio option: allowBluetooth (HFP)", "Only with playAndRecord; HFP is the low-quality headset profile.", .live),
        SettingDescriptor("app.popOutAudio", group: "App", title: "Pop-out audio session",
                          info: "Audio session taken only while PiP is up when no audio session is set. playback + mixWithOthers records nothing and leaves headphones and music alone; if PiP refuses to start with it, the app falls back to playAndRecord/videoChat.",
                          kind: .choice([.init("playback (mix)", .string("playback")), .init("playAndRecord / videoChat (mix, A2DP)", .string("playAndRecord"))]),
                          scope: .live, shipped: .set(.string("playback"))),
        onOff("app.silentKeepalive", "App", "Silent audio keepalive",
              "Keeps the process alive, not the camera. It starts an audio engine, which activates an audio session (stops other apps' audio unless an audio session with mixWithOthers is set).", .live),
        SettingDescriptor("app.pressurePolicy", group: "App", title: "System-pressure policy",
                          info: "What to do when AVCaptureDevice.systemPressureState rises. warn = HUD only; reduce = lower fps / bitrate at .critical, restored when it drops.",
                          kind: .choice([.init("none", .string("none")), .init("warn", .string("warn")), .init("reduce fps at critical", .string("fps")), .init("reduce bitrate at critical", .string("bitrate"))]),
                          scope: .live, shipped: .set(.string("none"))),
        onOff("app.hudStageTable", "App", "HUD stage table", "", .live, shipped: true),
        onOff("app.previewDirect", "App", "Feed the preview the camera's own frames",
              "Off: the preview and PiP get a scaled copy, so they never hold the camera's buffers (a held buffer can halve the frame rate). On: the old direct feed.", .live),
        onOff("app.parallelStart", "App", "Start the camera while the encoder is prepared",
              "Shortens the time from the switch to the first frame. Off by default: untested on this phone.", .live),
    ]

    // MARK: Build-time (Info.plist) and unavailable (entitlements the app is not signed with)

    static let build: [SettingDescriptor] = [
        onOff("build.gameMode", "Build", "Game Mode keys (GCSupportsGameMode, LSSupportsGameMode, games category)",
              "Info.plist; switch with tools/build-switch.sh game-mode on|off, then rebuild. The settings screen shows what this build has.", .buildTime),
        onOff("build.backgroundModes", "Build", "Background modes voip + audio",
              "Required for background PiP camera. Switch with tools/build-switch.sh background-modes on|off.", .buildTime, shipped: true),
        onOff("build.proMotion", "Build", "CADisableMinimumFrameDurationOnPhone", "Only matters on ProMotion (120 Hz) displays.", .buildTime),
        onOff("build.increasedMemoryLimit", "Build", "com.apple.developer.kernel.increased-memory-limit", "Needs an entitlement Tetherly is not signed with.", .unavailable),
        onOff("build.extendedVirtualAddressing", "Build", "com.apple.developer.kernel.extended-virtual-addressing", "Needs an entitlement Tetherly is not signed with.", .unavailable),
        onOff("build.multitaskingEntitlement", "Build", "com.apple.developer.avfoundation.multitasking-camera-access", "Restricted entitlement; not needed on iOS 18+ (voip background mode instead).", .unavailable),
    ]

    // MARK: Private API (all gated, all off; dynamic entries come from the runtime and PrivateCatalogue.json)

    static let privateAPI: [SettingDescriptor] = [
        SettingDescriptor("priv.custom", group: "Private API", title: "Custom private property",
                          info: "{\"target\":\"device|session|output|connection|encoder\",\"key\":\"name\",\"value\":<json>} applied through KVC (or VTSessionSetProperty) with an exception barrier.",
                          kind: .json, scope: .live, gate: Gate(.privateAPI, "Private API", evidence: privateEvidence)),
    ]

    // MARK: Low latency profile (opt-in; off by default, so the default stream is unchanged)

    static func ll(_ id: String, _ title: String, _ info: String) -> SettingDescriptor {
        SettingDescriptor(id, group: "Low latency profile", title: title, info: info, kind: .bool, scope: .encoderRebuild, shipped: .set(.bool(true)))
    }

    static let hevcEvidence = "HEVC needs a receiver with an HEVC decode path; an older receiver cannot show the stream."

    static let lowLatency: [SettingDescriptor] = [
        SettingDescriptor("ll.enabled", group: "Low latency profile", title: "Low latency profile",
                          info: "1080p60 at a low bitrate, one slice, no frame delay, and a capture path with nothing that holds frames back. Off by default. The switches below take effect only while it is on.",
                          kind: .bool, scope: .sessionReconfigure, shipped: .set(.bool(false))),
        SettingDescriptor("ll.bitrate", group: "Low latency profile", title: "Bitrate",
                          info: "Average bitrate of the low latency H.264 stream. Default 14 Mbps.",
                          kind: .int(min: 4_000_000, max: 40_000_000, unit: "bit/s"), scope: .encoderRebuild, shipped: .set(.int(14_000_000))),
        ll("ll.realTime", "RealTime on", "kVTCompressionPropertyKey_RealTime = true. Off leaves the normal setting."),
        ll("ll.expectedFrameRate", "ExpectedFrameRate 60", "kVTCompressionPropertyKey_ExpectedFrameRate = 60. Off leaves the normal setting."),
        ll("ll.maxFrameDelayCount", "MaxFrameDelayCount 0", "kVTCompressionPropertyKey_MaxFrameDelayCount = 0. Off leaves the normal setting."),
        ll("ll.noFrameReordering", "No frame reordering", "kVTCompressionPropertyKey_AllowFrameReordering = false. Off leaves the normal setting."),
        ll("ll.prioritizeSpeed", "Prioritize speed", "kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality = true. Off leaves the normal setting."),
        ll("ll.oneSlice", "One slice", "One slice per frame (no MaxH264SliceBytes). Off leaves the normal setting."),
        ll("ll.encoderBacklog", "Skip frames while the encoder is behind", "At most 3 frames in the encoder; a frame that arrives while it is behind is skipped instead of queued. Off leaves the normal setting."),
        SettingDescriptor("ll.sensorStage", group: "Low latency profile", title: "Sensor tuning",
                          info: "Stabilization, video HDR, low-light boost, Center Stage and auto frame rate off, frame duration locked, binned 1080p, late frames discarded, encoder-native 420v.",
                          kind: .bool, scope: .sessionReconfigure, shipped: .set(.bool(true))),
        SettingDescriptor("ll.smallSendBuffer", group: "Low latency profile", title: "Two-frame send buffer",
                          info: "SO_SNDBUF sized to about two frames instead of the normal buffer, so a stall never queues stale frames.",
                          kind: .bool, scope: .live, shipped: .set(.bool(true))),
        SettingDescriptor("ll.codec", group: "Low latency profile", title: "Codec",
                          info: "HEVC halves the bytes per frame at equal quality. The computer must have the HEVC decode path.",
                          kind: .choice([.init("H.264", .string("h264")), .init("HEVC", .string("hevc"))]),
                          scope: .sessionReconfigure, shipped: .set(.string("h264")),
                          gate: Gate(.receiverMayMisparse, "Needs a receiver with HEVC", evidence: hevcEvidence)),
        SettingDescriptor("ll.hevcBitrate", group: "Low latency profile", title: "HEVC bitrate",
                          info: "Average bitrate of the low latency HEVC stream. Default 8 Mbps.",
                          kind: .int(min: 2_000_000, max: 30_000_000, unit: "bit/s"), scope: .encoderRebuild, shipped: .set(.int(8_000_000))),
    ]

    // MARK: Experimental (never enabled by a profile or preset)

    static let sensor120Evidence = "The camera runs at 120 fps. 120 fps capture and encode made this iPhone kernel panic and restart on 2026-11-10. Here the encoder still gets 60 fps, but capture at 120 is untested."

    static let experimental: [SettingDescriptor] = [
        SettingDescriptor("exp.sensor120", group: "Experimental", title: "Experimental: sensor at 120, encode at 60",
                          info: "Runs a binned 120 fps format with exposure capped at 8.3 ms and drops every second frame before the encoder, so the stream stays 60 fps. Does nothing if this camera has no binned 120 fps format at the selected size.",
                          kind: .bool, scope: .sessionReconfigure,
                          gate: Gate(.hangsThisDevice, "Experimental", evidence: sensor120Evidence)),
    ]

    // MARK: Presets (non-gated only; shown as a diff first)

    public static let presets: [Preset] = [
        Preset(id: "lowLatency", title: "Low latency",
               info: "Lowest delay: binned sensor readout, no stabilization or HDR, and frames are dropped when the computer falls behind.",
               values: [
                "dev.preferBinned": .set(.bool(true)),
                "conn.stabilization": .set(.string("off")),
                "dev.videoHDR": .set(.bool(false)),
                "dev.gdc": .set(.bool(false)),
                "dev.lowLightBoostAuto": .set(.bool(false)),
                "dev.maxExposureDuration": .set(.double(1.0 / 60.0)),
                "sock.dropToIDRBytes": .set(.int(256 << 10)),
                "sock.serviceType": .set(.int(7)),
               ]),
        Preset(id: "maxQuality", title: "Max quality",
               info: "Higher bitrate and quality settings, with standard stabilization. Adds a little delay.",
               values: [
                "enc.bitrate1080p60": .set(.int(80_000_000)),
                "enc.profile": .set(.string("ConstrainedHigh_AutoLevel")),
                "enc.entropy": .set(.string("CABAC")),
                "conn.stabilization": .set(.string("standard")),
               ]),
    ]
}

/// The schema test fails if any ID from an earlier build (SchemaHistory) is missing.
public enum StaticSchema {
    /// Shipped once, now without effect: kept reserved so the IDs are never reused, but not offered
    /// in any UI. A stored value stays in the settings file (unknown keys are kept) and is ignored.
    /// The ports went when video and sideband moved to data link channels (cf_transport_adopt).
    public static let retired: Set<String> = ["sock.videoPort", "sock.sidebandPort"]

    public static var ids: Set<String> { Set(StaticCatalogue.all.map(\.id)).union(retired) }
}
