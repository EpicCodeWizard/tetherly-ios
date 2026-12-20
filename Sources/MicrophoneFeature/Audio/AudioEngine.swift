import AVFoundation
import AudioToolbox
import MicrophoneRuntime
import Common
import os

private let log = Logger(subsystem: "com.tetherly.dev", category: "microphone.audio")

struct GrantRow: Identifiable, Hashable, Sendable {
    let name: String
    let requested: String
    let granted: String
    var id: String { name }
    var differs: Bool { requested != "not set" && requested != granted }
}

struct EngineState: Sendable {
    var running = false
    var unitName = ""
    var sampleRate = 0.0
    var ioBuffer = 0.0
    var ioFrames = 0
    var channels = 0
    var sampleFormat: UInt8 = 0
    var inputLatency = 0.0
    var inputName = ""
    var dataSourceName = ""
    var polarPattern = ""
    var category = ""
    var mode = ""
    var gain: Float = 0
    var gainSettable = false
    var grants: [GrantRow] = []
    var warnings: [String] = []
}

/// Owns the audio session, the input unit and the C capture path. Everything runs on `queue`.
final class AudioEngine: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.tetherly.dev.microphone.audio", qos: .userInitiated)
    let rt: OpaquePointer
    let counters: UnsafeMutablePointer<UInt64>

    var onState: (@Sendable (EngineState, String?) -> Void)?
    var onInterruption: (@Sendable (String?) -> Void)?

    // Confined to `queue`.
    private var unit: AudioUnit?
    private(set) var state = EngineState()
    private(set) var interruption: String?
    private var observers: [NSObjectProtocol] = []
    private var muted = false
    private var wantRunning = false
    private var deviceName = "iPhone"
    /// The input the running unit was built for; output-only route changes don't rebuild.
    private var builtInput = RouteInput()
    private var installed: (format: cm_format, mode: Int32)?
    /// Stopped but kept (app.keepUnitWarm): the next start only re-activates and starts it.
    private var parked = false
    var ioOverride: Double?

    private var settings: SettingsEngine { .shared }

    init() {
        rt = cm_audio_create()
        counters = cm_audio_counters(rt)
    }

    // MARK: Transport

    func startTransport(deviceName: String) -> Int32 {
        self.deviceName = deviceName
        cm_transport_set_qos(rt, settings.qosClass("thr.transportQoS"))
        var opts = settings.sockOpts()
        cm_transport_set_options(rt, &opts)
        publishInfo(announce: false)
        return cm_transport_start(rt)
    }

    func applySocketSettings() {
        var opts = settings.sockOpts()
        cm_transport_set_options(rt, &opts)
        var results = [Int32](repeating: -1, count: 4)
        cm_transport_option_results(rt, &results)
        for (i, id) in ["sock.nodelay", "sock.sndbuf", "sock.notsentLowat", "sock.serviceType"].enumerated() {
            if results[i] > 0 { settings.record(id, String(cString: strerror(results[i]))) } else if results[i] == 0 { settings.record(id, nil) }
        }
    }

    // MARK: Lifecycle

    func installObservers() {
        let nc = NotificationCenter.default
        let s = AVAudioSession.sharedInstance()
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: s, queue: nil) { [weak self] n in
            guard let self else { return }
            let raw = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) ?? 0
            let began = AVAudioSession.InterruptionType(rawValue: raw) == .began
            self.queue.async { self.interrupted(began) }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: s, queue: nil) { [weak self] n in
            guard let self else { return }
            let raw = (n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
            self.queue.async { self.routeChanged(AVAudioSession.RouteChangeReason(rawValue: raw)) }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: s, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                bootCheckpoint("audio: media services were reset; rebuilding")
                self.unit = nil  // the old unit is gone with the server
                self.parked = false
                self.installed = nil
                self.restart(reason: "media services reset")
            }
        })
    }

    func start(reason: String) {
        wantRunning = true
        guard unit == nil else {
            if parked { resume(reason: reason) }
            return
        }
        startNow(reason: reason)
    }

    func stop(reason: String) {
        wantRunning = false
        if let u = unit, settings.bool("app.keepUnitWarm") != false {
            AudioOutputUnitStop(u)
            parked = true
        } else {
            teardown()
        }
        releaseSession()
        bootCheckpoint("audio: stopped (\(reason))")
        state.running = false
        onState?(state, nil)
    }

    func restart(reason: String) {
        teardown()
        guard wantRunning else { return }
        startNow(reason: reason)
    }

    /// Starts the kept unit without rebuilding it (after an interruption or a parked switch-off).
    /// Settings changes always rebuild; a route whose format moved falls back to a rebuild.
    private func resume(reason: String) {
        guard let u = unit, let inst = installed, settings.bool("app.keepUnitWarm") != false else {
            restart(reason: reason)
            return
        }
        bootCheckpoint("audio: resuming the kept unit (\(reason))")
        AudioSessionPolicy.shared.claim("microphone", .exclusive)
        AudioOutputUnitStop(u)
        var warnings: [String] = []
        do {
            try configureSession(&warnings)
        } catch {
            restart(reason: reason)
            return
        }
        guard RouteInput.current() == builtInput else {
            restart(reason: "\(reason); the input format moved")
            return
        }
        // re-installed so the first packet carries FORMAT_CHANGED and telemetry restarts
        cm_audio_install(rt, u, inst.format, inst.mode)
        cm_audio_set_muted(rt, muted)
        guard AudioOutputUnitStart(u) == noErr else {
            restart(reason: reason)
            return
        }
        parked = false
        state.running = true
        state.warnings = warnings
        readBack()
        publishInfo(announce: true)
        onState?(state, nil)
    }

    func dropParkedUnit() {
        guard parked, settings.bool("app.keepUnitWarm") == false else { return }
        teardown()
    }

    func setMuted(_ on: Bool) {
        muted = on
        cm_audio_set_muted(rt, on)
        publishInfo(announce: true)
    }

    private func startNow(reason: String) {
        bootCheckpoint("audio: starting (\(reason))")
        // claim before touching the session so the shared keep-alive stands aside
        AudioSessionPolicy.shared.claim("microphone", .exclusive)
        var warnings: [String] = []
        do {
            try configureSession(&warnings)
            try buildUnit(&warnings)
            state.warnings = warnings
            readBack()
            publishInfo(announce: true)
            onState?(state, nil)
        } catch {
            teardown()
            releaseSession()
            state.running = false
            state.warnings = warnings
            let message = "\(error.localizedDescription)"
            bootCheckpoint("audio: start failed: \(message)")
            onState?(state, message)
        }
    }

    /// Gives the session back so other apps' audio leaves the play-and-record route. Left active
    /// while another holder or the keep-alive still uses it.
    private func releaseSession() {
        let policy = AudioSessionPolicy.shared
        policy.release("microphone")
        if policy.mayDeactivate("microphone") {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func teardown() {
        builtInput = RouteInput()
        parked = false
        installed = nil
        guard let u = unit else { return }
        AudioOutputUnitStop(u)
        cm_audio_install(rt, nil, cm_format(), 0)
        AudioUnitUninitialize(u)
        AudioComponentInstanceDispose(u)
        unit = nil
    }

    private func interrupted(_ began: Bool) {
        cm_counter_add(counters, Int32(CM_C_INTERRUPTIONS), began ? 1 : 0)
        if began {
            interruption = "another app took the microphone or a call started"
            onInterruption?(interruption)
            bootCheckpoint("audio: interruption began")
        } else {
            interruption = nil
            onInterruption?(nil)
            bootCheckpoint("audio: interruption ended; restarting")
            guard wantRunning else { return }
            resume(reason: "interruption ended")
        }
    }

    private func routeChanged(_ reason: AVAudioSession.RouteChangeReason?) {
        cm_counter_add(counters, Int32(CM_C_ROUTE_CHANGES), 1)
        let r = reason.map { "\($0.rawValue)" } ?? "?"
        bootCheckpoint("audio: route change (reason \(r)) input \(AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName ?? "none")")
        // only a new input or input format needs a new unit: rebuilding on output changes moved the
        // route again (the mirror's audio output flipped the phone between earpiece and speaker)
        let now = RouteInput.current()
        let inputChanged = unit == nil || now != builtInput
        guard reason != .categoryChange, inputChanged, wantRunning, settings.bool("app.restartOnRouteChange") != false else {
            readBack()
            onState?(state, nil)
            return
        }
        restart(reason: "route change \(r)")
    }

    // MARK: Session

    private func configureSession(_ warnings: inout [String]) throws {
        let s = AVAudioSession.sharedInstance()
        let category: AVAudioSession.Category = settings.string("sess.category") == "record" ? .record : .playAndRecord
        var options: AVAudioSession.CategoryOptions = []
        func opt(_ id: String, _ o: AVAudioSession.CategoryOptions) { if settings.bool(id) == true { options.insert(o) } }
        opt("sess.mixWithOthers", .mixWithOthers)
        opt("sess.duckOthers", .duckOthers)
        opt("sess.interruptSpokenAudioAndMix", .interruptSpokenAudioAndMixWithOthers)
        // allowBluetooth, renamed allowBluetoothHFP in the iOS 26 SDK
        opt("sess.allowBluetoothHFP", AVAudioSession.CategoryOptions(rawValue: 0x4))
        opt("sess.allowBluetoothA2DP", .allowBluetoothA2DP)
        opt("sess.allowAirPlay", .allowAirPlay)
        opt("sess.defaultToSpeaker", .defaultToSpeaker)
        opt("sess.overrideMutedMicInterruption", .overrideMutedMicrophoneInterruption)
        if category == .record {
            // record accepts none of the mixing / speaker options.
            options.subtract([.mixWithOthers, .duckOthers, .interruptSpokenAudioAndMixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP, .allowAirPlay])
        }
        let mode = Self.mode(settings.string("sess.mode")) ?? .default
        do {
            // each setter is an audio server round trip: skip unchanged values
            if s.category != category || s.mode != mode || s.categoryOptions != options {
                try s.setCategory(category, mode: mode, options: options)
            }
            settings.record("sess.category", nil)
            if settings.string("sess.mode") != nil { settings.record("sess.mode", nil) }
        } catch {
            warnings.append("setCategory(\(category.rawValue), \(mode.rawValue)) failed: \(error.localizedDescription); trying with the speaker and mixing options only")
            settings.record("sess.category", error.localizedDescription)
            // Never fall back to a bare playAndRecord: that routes every sound to the earpiece.
            let minimal: AVAudioSession.CategoryOptions = category == .playAndRecord ? options.intersection([.mixWithOthers, .defaultToSpeaker]) : []
            do { try s.setCategory(category, mode: mode, options: minimal) } catch { try s.setCategory(category, mode: mode, options: []) }
        }
        // a new preferred rate only applies on activation; deactivating otherwise moves other apps' audio
        let wantRate = settings.double("sess.sampleRate")
        if let wantRate, abs(s.sampleRate - wantRate) > 0.5 {
            try? s.setActive(false, options: [])
        }
        attempt("sess.sampleRate", &warnings) {
            if let v = settings.double("sess.sampleRate"), s.preferredSampleRate != v { try s.setPreferredSampleRate(v) }
        }
        attempt("sess.ioBufferDuration", &warnings) {
            if let v = ioOverride ?? settings.double("sess.ioBufferDuration"), s.preferredIOBufferDuration != v {
                try s.setPreferredIOBufferDuration(v)
            }
        }
        attempt("sess.allowHaptics", &warnings) { if let v = settings.bool("sess.allowHaptics") { try s.setAllowHapticsAndSystemSoundsDuringRecording(v) } }
        attempt("sess.noSystemAlertInterruptions", &warnings) { if let v = settings.bool("sess.noSystemAlertInterruptions") { try s.setPrefersNoInterruptionsFromSystemAlerts(v) } }
        attempt("sess.interruptOnRouteDisconnect", &warnings) { if let v = settings.bool("sess.interruptOnRouteDisconnect") { try s.setPrefersInterruptionOnRouteDisconnect(v) } }
        attempt("sess.aggregatedIO", &warnings) { if settings.bool("sess.aggregatedIO") == true { try s.setAggregatedIOPreference(.aggregated) } }
        attempt("sess.echoCancelledInput", &warnings) {
            if let v = settings.bool("sess.echoCancelledInput") {
                if #available(iOS 18.2, *) {
                    guard s.isEchoCancelledInputAvailable else { throw EngineError("echo-cancelled input is not available on this route") }
                    try s.setPrefersEchoCancelledInput(v)
                    if v { log.notice("echo cancellation: setPrefersEchoCancelledInput (iOS 18.2+)") }
                } else if v {
                    // below 18.2 buildUnit picks VoiceProcessingIO instead
                    log.notice("echo cancellation: VoiceProcessingIO unit with minimum ducking (iOS < 18.2)")
                    bootCheckpoint("audio: echo cancellation via VoiceProcessingIO (iOS < 18.2)")
                }
            }
        }
        try s.setActive(true, options: [])

        attempt("in.port", &warnings) {
            if let uid = settings.string("in.port") {
                guard let port = s.availableInputs?.first(where: { $0.uid == uid }) else { throw EngineError("input \(uid) is not available") }
                try s.setPreferredInput(port)
            }
        }
        // availableInputs walks every port through the audio server: only when a source or pattern is set
        var portLooked = false
        var portCache: AVAudioSessionPortDescription?
        var port: AVAudioSessionPortDescription? {
            if !portLooked {
                portLooked = true
                portCache = s.preferredInput ?? s.currentRoute.inputs.first.flatMap { cur in s.availableInputs?.first { $0.uid == cur.uid } }
            }
            return portCache
        }
        attempt("in.dataSource", &warnings) {
            if let id = settings.int("in.dataSource") {
                guard let port, let ds = port.dataSources?.first(where: { $0.dataSourceID.intValue == id }) else {
                    throw EngineError("data source \(id) is not on this input")
                }
                try port.setPreferredDataSource(ds)
            }
        }
        attempt("in.polarPattern", &warnings) {
            if let name = settings.string("in.polarPattern") {
                guard let pattern = InputCatalog.pattern(name), let ds = port?.preferredDataSource ?? port?.selectedDataSource ?? port?.dataSources?.first else {
                    throw EngineError("this input has no data source with polar patterns")
                }
                guard ds.supportedPolarPatterns?.contains(pattern) == true else {
                    throw EngineError("\(ds.dataSourceName) does not support \(name)")
                }
                if port?.selectedDataSource?.dataSourceID != ds.dataSourceID { try port?.setPreferredDataSource(ds) }
                try ds.setPreferredPolarPattern(pattern)
            }
        }
        attempt("sess.inputOrientation", &warnings) {
            if let o = settings.string("sess.inputOrientation") {
                let map: [String: AVAudioSession.StereoOrientation] = ["portrait": .portrait, "portraitUpsideDown": .portraitUpsideDown,
                                                                       "landscapeLeft": .landscapeLeft, "landscapeRight": .landscapeRight]
                try s.setPreferredInputOrientation(map[o] ?? .none)
            }
        }
        attempt("fmt.channels", &warnings) {
            if let ch = settings.int("fmt.channels") {
                guard s.preferredInputNumberOfChannels != ch else { return }
                let maxCh = s.maximumInputNumberOfChannels
                if ch > maxCh { throw EngineError("this input has at most \(maxCh) channel\(maxCh == 1 ? "" : "s")") }
                try s.setPreferredInputNumberOfChannels(ch)
            }
        }
        applyGain(&warnings, readBack: false)
    }

    func applyGain(_ warnings: inout [String], readBack: Bool = true) {
        let s = AVAudioSession.sharedInstance()
        attempt("sess.inputGain", &warnings) {
            if let g = settings.double("sess.inputGain") {
                guard s.isInputGainSettable else { throw EngineError("this input's gain cannot be set") }
                try s.setInputGain(Float(g))
            }
        }
        guard readBack else { return }
        state.gain = s.inputGain
        state.gainSettable = s.isInputGainSettable
    }

    func applyGainLive() {
        var w: [String] = []
        applyGain(&w)
        onState?(state, nil)
    }

    private func attempt(_ id: String, _ warnings: inout [String], _ body: () throws -> Void) {
        do {
            try body()
            if settings.value(id) != nil { settings.record(id, nil) }
        } catch {
            settings.record(id, error.localizedDescription)
            warnings.append("\(id): \(error.localizedDescription)")
        }
    }

    static func mode(_ name: String?) -> AVAudioSession.Mode? {
        switch name {
        case "default": return .default
        case "measurement": return .measurement
        case "voiceChat": return .voiceChat
        case "videoChat": return .videoChat
        case "videoRecording": return .videoRecording
        case "gameChat": return .gameChat
        case "spokenAudio": return .spokenAudio
        case "voicePrompt": return .voicePrompt
        case "moviePlayback": return .moviePlayback
        default: return nil
        }
    }

    // MARK: Audio unit

    /// Below iOS 18.2 the echo-cancelled input setting maps to the VoiceProcessingIO unit.
    private var echoViaVoiceProcessing: Bool {
        guard settings.bool("sess.echoCancelledInput") == true else { return false }
        if #available(iOS 18.2, *) { return false }
        return true
    }

    private func buildUnit(_ warnings: inout [String]) throws {
        let s = AVAudioSession.sharedInstance()
        let echoFallback = echoViaVoiceProcessing
        let vp = settings.string("unit.type") == "voiceProcessingIO" || echoFallback
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                             componentSubType: vp ? kAudioUnitSubType_VoiceProcessingIO : kAudioUnitSubType_RemoteIO,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { throw EngineError("no \(vp ? "VoiceProcessingIO" : "RemoteIO") audio unit") }
        var newUnit: AudioUnit?
        try check(AudioComponentInstanceNew(comp, &newUnit), "AudioComponentInstanceNew")
        guard let u = newUnit else { throw EngineError("AudioComponentInstanceNew returned no unit") }
        var ok = false
        defer { if !ok { AudioComponentInstanceDispose(u) } }

        var one: UInt32 = 1, zero: UInt32 = 0
        try check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, 4), "EnableIO input")
        // RemoteIO output off so nothing reaches the speaker; voice processing keeps it on for the echo
        // canceller's reference (it renders silence)
        if !vp {
            try check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &zero, 4), "EnableIO output")
        } else {
            var silence = AURenderCallbackStruct(inputProc: cm_silence_callback, inputProcRefCon: nil)
            try check(AudioUnitSetProperty(u, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &silence,
                                           UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "output render callback")
            var outFormat = Self.asbd(format: UInt8(CM_FMT_F32), rate: s.sampleRate, channels: 1)
            AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &outFormat,
                                 UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        }

        let fmt = settings.sampleFormat
        let rate = s.sampleRate
        let channels = UInt32(max(1, min(s.inputNumberOfChannels, settings.int("fmt.channels") ?? 1)))
        var asbd = Self.asbd(format: fmt, rate: rate, channels: channels)
        try check(AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &asbd,
                                       UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "client format \(Self.formatName(fmt))")
        var maxFrames = UInt32(settings.int("unit.maxFramesPerSlice") ?? 4096)
        if AudioUnitSetProperty(u, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, 4) != noErr {
            settings.record("unit.maxFramesPerSlice", "rejected by the unit")
        }
        if vp {
            func vpProp(_ id: String, _ prop: AudioUnitPropertyID) {
                guard let v = settings.bool(id) else { return }
                var x: UInt32 = v ? 1 : 0
                let st = AudioUnitSetProperty(u, prop, kAudioUnitScope_Global, 0, &x, 4)
                settings.record(id, st == noErr ? nil : "OSStatus \(st)")
            }
            vpProp("unit.vpBypass", kAUVoiceIOProperty_BypassVoiceProcessing)
            vpProp("unit.vpAGC", kAUVoiceIOProperty_VoiceProcessingEnableAGC)
            vpProp("unit.vpMuteOutput", kAUVoiceIOProperty_MuteOutput)
            if echoFallback {
                // iOS 17 ducking config: other audio stays as loud as voice processing allows
                var ducking = AUVoiceIOOtherAudioDuckingConfiguration(mEnableAdvancedDucking: true, mDuckingLevel: .min)
                let st = AudioUnitSetProperty(u, kAUVoiceIOProperty_OtherAudioDuckingConfiguration, kAudioUnitScope_Global, 0, &ducking,
                                              UInt32(MemoryLayout<AUVoiceIOOtherAudioDuckingConfiguration>.size))
                if st != noErr { warnings.append("voice processing ducking configuration rejected (OSStatus \(st))") }
            }
        } else {
            for id in ["unit.vpBypass", "unit.vpAGC", "unit.vpMuteOutput"] where settings.value(id) != nil {
                settings.record(id, "only with the VoiceProcessingIO unit")
            }
        }
        var cb = AURenderCallbackStruct(inputProc: cm_input_callback, inputProcRefCon: UnsafeMutableRawPointer(rt))
        try check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &cb,
                                       UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "input callback")
        try check(AudioUnitInitialize(u), "AudioUnitInitialize")

        var got = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        if AudioUnitGetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &got, &size) == noErr,
           got.mChannelsPerFrame != channels || abs(got.mSampleRate - rate) > 0.5 {
            warnings.append("the unit took \(got.mChannelsPerFrame) ch at \(got.mSampleRate) Hz instead of \(channels) ch at \(rate) Hz")
        }
        let sendMode = settings.string("sock.sendMode") == "handoff" ? Int32(CM_SEND_HANDOFF) : Int32(CM_SEND_DIRECT)
        if sendMode == Int32(CM_SEND_HANDOFF) {
            let periodUs = UInt32(max(500, s.ioBuffer * 1_000_000))
            let computation = UInt32(settings.int("thr.senderComputationUs") ?? Int(min(500, periodUs / 4)))
            cm_audio_set_sender_policy(rt, periodUs, computation, periodUs, settings.bool("thr.senderWorkgroup") != false)
        }
        let cmf = cm_format(sample_rate: UInt32(rate.rounded()), channels: UInt8(got.mChannelsPerFrame == 0 ? channels : got.mChannelsPerFrame),
                            sample_format: fmt, pad: (0, 0))
        cm_audio_install(rt, u, cmf, sendMode)
        cm_audio_set_muted(rt, muted)
        let st = AudioOutputUnitStart(u)
        if st != noErr {
            cm_audio_install(rt, nil, cm_format(), 0)
            AudioUnitUninitialize(u)
            throw EngineError("AudioOutputUnitStart failed (OSStatus \(st))")
        }
        ok = true
        unit = u
        installed = (cmf, sendMode)
        parked = false
        builtInput = RouteInput.current()
        state.running = true
        state.unitName = vp ? "VoiceProcessingIO" : "RemoteIO"
        if echoFallback { log.notice("audio: VoiceProcessingIO chosen for echo cancellation (iOS < 18.2)") }
        state.sampleFormat = fmt
        state.channels = Int(cmf.channels)
        settings.record("fmt.sampleFormat", nil)
        settings.record("unit.type", nil)
        bootCheckpoint("audio: \(state.unitName) running, \(Self.formatName(fmt)) \(cmf.channels) ch at \(rate) Hz, IO \(s.ioBufferDuration * 1000) ms")
    }

    static func asbd(format: UInt8, rate: Double, channels: UInt32) -> AudioStreamBasicDescription {
        let bytes = UInt32(cm_sample_bytes(format))
        var flags: AudioFormatFlags = kAudioFormatFlagIsPacked
        flags |= format == UInt8(CM_FMT_F32) ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger
        return AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags,
                                           mBytesPerPacket: bytes * channels, mFramesPerPacket: 1, mBytesPerFrame: bytes * channels,
                                           mChannelsPerFrame: channels, mBitsPerChannel: bytes * 8, mReserved: 0)
    }

    static func orientationName(_ o: AVAudioSession.StereoOrientation) -> String {
        switch o {
        case .portrait: return "portrait"
        case .portraitUpsideDown: return "portraitUpsideDown"
        case .landscapeLeft: return "landscapeLeft"
        case .landscapeRight: return "landscapeRight"
        default: return "none"
        }
    }

    static func formatName(_ f: UInt8) -> String {
        switch Int(f) {
        case CM_FMT_S16: return "16-bit"
        case CM_FMT_S24: return "24-bit"
        case CM_FMT_S32: return "32-bit integer"
        case CM_FMT_F32: return "32-bit float"
        default: return "unknown"
        }
    }

    private func check(_ st: OSStatus, _ what: String) throws {
        if st != noErr { throw EngineError("\(what) failed (OSStatus \(st))") }
    }

    // MARK: Read back

    func readBack() {
        let s = AVAudioSession.sharedInstance()
        state.sampleRate = s.sampleRate
        state.ioBuffer = s.ioBufferDuration
        state.ioFrames = Int((s.ioBufferDuration * s.sampleRate).rounded())
        state.inputLatency = s.inputLatency
        state.category = s.category.rawValue
        state.mode = s.mode.rawValue
        state.gain = s.inputGain
        state.gainSettable = s.isInputGainSettable
        let input = s.currentRoute.inputs.first
        state.inputName = input?.portName ?? "none"
        let ds = input?.selectedDataSource ?? s.inputDataSource
        state.dataSourceName = ds?.dataSourceName ?? ""
        state.polarPattern = ds?.selectedPolarPattern.map(InputCatalog.patternName) ?? ""

        func req(_ id: String) -> String { settings.store.state(settings.descriptor(id)!).description }
        var rows: [GrantRow] = []
        rows.append(GrantRow(name: "Sample rate", requested: settings.double("sess.sampleRate").map { "\(Int($0)) Hz" } ?? "not set",
                             granted: "\(Int(s.sampleRate)) Hz"))
        rows.append(GrantRow(name: "IO buffer", requested: settings.double("sess.ioBufferDuration").map { String(format: "%.2f ms", $0 * 1000) } ?? "not set",
                             granted: String(format: "%.2f ms (%d frames)", s.ioBufferDuration * 1000, state.ioFrames)))
        rows.append(GrantRow(name: "Channels", requested: settings.int("fmt.channels").map { "\($0)" } ?? "not set",
                             granted: "\(state.channels) of \(s.maximumInputNumberOfChannels) max"))
        rows.append(GrantRow(name: "Format", requested: AudioEngine.formatName(settings.sampleFormat), granted: AudioEngine.formatName(state.sampleFormat)))
        rows.append(GrantRow(name: "Category", requested: req("sess.category"), granted: s.category.rawValue))
        rows.append(GrantRow(name: "Mode", requested: req("sess.mode"), granted: s.mode.rawValue))
        rows.append(GrantRow(name: "Input", requested: settings.string("in.port").map { uid in s.availableInputs?.first { $0.uid == uid }?.portName ?? uid } ?? "not set",
                             granted: state.inputName))
        rows.append(GrantRow(name: "Microphone", requested: settings.int("in.dataSource").map { id in
                                 s.preferredInput?.dataSources?.first { $0.dataSourceID.intValue == id }?.dataSourceName ?? "\(id)" } ?? "not set",
                             granted: state.dataSourceName.isEmpty ? "none" : state.dataSourceName))
        rows.append(GrantRow(name: "Polar pattern", requested: settings.string("in.polarPattern") ?? "not set",
                             granted: state.polarPattern.isEmpty ? "none" : state.polarPattern))
        rows.append(GrantRow(name: "Input gain", requested: settings.double("sess.inputGain").map { String(format: "%.2f", $0) } ?? "not set",
                             granted: String(format: "%.2f%@", s.inputGain, s.isInputGainSettable ? "" : " (fixed)")))
        rows.append(GrantRow(name: "Orientation", requested: settings.string("sess.inputOrientation") ?? "not set",
                             granted: Self.orientationName(s.inputOrientation)))
        rows.append(GrantRow(name: "Unit", requested: req("unit.type"), granted: state.unitName))
        state.grants = rows

        settings.setReadback("sess.sampleRate", "granted \(Int(s.sampleRate)) Hz")
        settings.setReadback("sess.ioBufferDuration", String(format: "granted %.2f ms", s.ioBufferDuration * 1000))
        settings.setReadback("fmt.channels", "granted \(state.channels)")
        settings.setReadback("sess.mode", "now \(s.mode.rawValue)")
        settings.setReadback("sess.category", "now \(s.category.rawValue)")
        settings.setReadback("sess.inputGain", String(format: "now %.2f%@", s.inputGain, s.isInputGainSettable ? "" : ", fixed"))
        settings.setReadback("in.port", "now \(state.inputName)")
        settings.setReadback("in.dataSource", "now \(state.dataSourceName.isEmpty ? "none" : state.dataSourceName)")
        settings.setReadback("in.polarPattern", "now \(state.polarPattern.isEmpty ? "none" : state.polarPattern)")
        settings.setReadback("sess.inputOrientation", "now \(Self.orientationName(s.inputOrientation))")
    }

    func publishInfo(announce: Bool) {
        var info = cm_stream_info()
        info.sample_format = UInt16(state.sampleFormat)
        info.sample_rate = UInt32(state.sampleRate.rounded())
        info.channels = UInt16(state.channels)
        info.flags = (state.unitName == "VoiceProcessingIO" ? UInt16(CM_INFO_VOICE_PROCESSING) : 0) | (muted ? UInt16(CM_INFO_MUTED) : 0)
        info.io_buffer_frames = UInt32(state.ioFrames)
        info.input_latency_us = UInt32(max(0, state.inputLatency * 1_000_000))
        let device = Array(deviceName.utf8)
        let input = Array((state.dataSourceName.isEmpty ? state.inputName : "\(state.inputName) (\(state.dataSourceName))").utf8)
        cm_transport_set_info(rt, &info, device, UInt32(device.count), input, UInt32(input.count), announce)
    }
}

struct RouteInput: Equatable {
    var uid = ""
    var dataSource: Int?
    var sampleRate = 0.0
    var channels = 0

    static func current() -> RouteInput {
        let s = AVAudioSession.sharedInstance()
        let input = s.currentRoute.inputs.first
        return RouteInput(uid: input?.uid ?? "", dataSource: input?.selectedDataSource?.dataSourceID.intValue,
                          sampleRate: s.sampleRate, channels: s.inputNumberOfChannels)
    }
}

struct EngineError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

extension AVAudioSession {
    var ioBuffer: Double { ioBufferDuration }
}
