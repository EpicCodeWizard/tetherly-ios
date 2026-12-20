import Foundation

/// Hand-maintained settings. IDs are stable forever: never delete an entry (the schema test enforces it).
public enum StaticCatalogue {
    static let rtEvidence = "Real-time Mach policy: a wrong computation value gets the thread demoted or starves other work."
    static let wireEvidence = "Changes the bytes sent to the computer; the receiver expects the standard layout."

    static let qosChoices: [ValueKind.Choice] = [
        .init("default", .string("default")), .init("background", .string("background")), .init("utility", .string("utility")),
        .init("userInitiated", .string("userInitiated")), .init("userInteractive", .string("userInteractive")),
    ]

    public static let modeChoices: [ValueKind.Choice] = [
        "default", "measurement", "voiceChat", "videoChat", "videoRecording", "gameChat", "spokenAudio", "voicePrompt", "moviePlayback",
    ].map { .init($0, .string($0)) }

    public static let formatChoices: [ValueKind.Choice] = [
        .init("32-bit float", .string("f32")), .init("16-bit", .string("s16")),
        .init("24-bit", .string("s24")), .init("32-bit integer", .string("s32")),
    ]

    public static let polarChoices: [ValueKind.Choice] = [
        .init("Omnidirectional", .string("omnidirectional")), .init("Cardioid", .string("cardioid")),
        .init("Subcardioid", .string("subcardioid")), .init("Stereo", .string("stereo")),
    ]

    static func onOff(_ id: String, _ group: String, _ title: String, _ info: String, _ scope: ApplyScope,
                      shipped: Bool? = nil, gate: Gate? = nil, perDevice: Bool = false) -> SettingDescriptor {
        SettingDescriptor(id, group: group, title: title, info: info, kind: .bool, scope: scope,
                          shipped: shipped.map { .set(.bool($0)) } ?? .notSet, gate: gate, perDevice: perDevice)
    }

    public static let all: [SettingDescriptor] = session + input + format + unit + socket + threads + app + build

    // MARK: Audio session

    static let session: [SettingDescriptor] = [
        SettingDescriptor("sess.category", group: "Session", title: "Category",
                          info: "playAndRecord lets other apps keep playing (with mix with others). record silences them.",
                          kind: .choice([.init("playAndRecord", .string("playAndRecord")), .init("record", .string("record"))]),
                          scope: .sessionReconfigure, shipped: .set(.string("playAndRecord"))),
        SettingDescriptor("sess.mode", group: "Session", title: "Mode",
                          info: "AVAudioSession mode. measurement turns off the built-in mic's own processing. voiceChat and videoChat switch the input to voice processing.",
                          kind: .choice(modeChoices), scope: .sessionReconfigure),
        onOff("sess.mixWithOthers", "Session", "Option: mixWithOthers", "Other apps keep playing audio.", .sessionReconfigure, shipped: true),
        onOff("sess.duckOthers", "Session", "Option: duckOthers", "Other apps play quieter while this one is active.", .sessionReconfigure),
        onOff("sess.interruptSpokenAudioAndMix", "Session", "Option: interruptSpokenAudioAndMixWithOthers", "", .sessionReconfigure),
        onOff("sess.allowBluetoothHFP", "Session", "Option: allow Bluetooth (HFP)",
              "Lets a Bluetooth headset microphone be the input. HFP is the low-quality call profile and adds delay.", .sessionReconfigure),
        onOff("sess.allowBluetoothA2DP", "Session", "Option: allowBluetoothA2DP",
              "Output only; the input stays on the phone. On so Bluetooth headphones keep playing other apps' audio.", .sessionReconfigure, shipped: true),
        onOff("sess.allowAirPlay", "Session", "Option: allowAirPlay", "", .sessionReconfigure),
        onOff("sess.defaultToSpeaker", "Session", "Option: defaultToSpeaker",
              "Only with playAndRecord. Off sends the phone's sound to the earpiece while the microphone runs.", .sessionReconfigure, shipped: true),
        onOff("sess.overrideMutedMicInterruption", "Session", "Option: overrideMutedMicrophoneInterruption", "", .sessionReconfigure),
        SettingDescriptor("sess.sampleRate", group: "Session", title: "Preferred sample rate",
                          info: "setPreferredSampleRate. The hardware may grant another rate; the input browser shows what it granted.",
                          kind: .double(min: 8000, max: 192_000, unit: "Hz"), scope: .sessionReconfigure, shipped: .set(.double(48000))),
        SettingDescriptor("sess.ioBufferDuration", group: "Session", title: "Preferred IO buffer duration",
                          info: "setPreferredIOBufferDuration. Each hardware buffer is sent as one packet. 1 ms asks for the smallest buffer and iOS grants its minimum.",
                          kind: .double(min: 0.0005, max: 0.1, unit: "s"), scope: .sessionReconfigure, shipped: .set(.double(0.001))),
        SettingDescriptor("sess.inputGain", group: "Session", title: "Input gain",
                          info: "setInputGain, only when the input reports isInputGainSettable.",
                          kind: .double(min: 0, max: 1, unit: nil), scope: .live),
        SettingDescriptor("sess.inputOrientation", group: "Session", title: "Input orientation",
                          info: "setPreferredInputOrientation: which way stereo capture faces.",
                          kind: .choice(["portrait", "portraitUpsideDown", "landscapeLeft", "landscapeRight"].map { .init($0, .string($0)) }),
                          scope: .sessionReconfigure),
        onOff("sess.allowHaptics", "Session", "Allow haptics and system sounds while recording", "", .sessionReconfigure),
        onOff("sess.noSystemAlertInterruptions", "Session", "Prefer no interruptions from system alerts", "", .sessionReconfigure),
        onOff("sess.interruptOnRouteDisconnect", "Session", "Prefer interruption on route disconnect", "", .sessionReconfigure),
        onOff("sess.aggregatedIO", "Session", "Aggregated IO preference", "setAggregatedIOPreference(.aggregated).", .sessionReconfigure),
        onOff("sess.echoCancelledInput", "Session", "Prefer echo-cancelled input",
              "setPrefersEchoCancelledInput on iOS 18.2 and later. Older iOS uses the VoiceProcessingIO unit instead (about 10 to 20 ms more delay, tuned for voice).", .sessionReconfigure),
    ]

    // MARK: Input selection

    static let input: [SettingDescriptor] = [
        SettingDescriptor("in.port", group: "Input", title: "Input port",
                          info: "setPreferredInput by port UID. Not set = the input iOS routes to.",
                          kind: .string, scope: .sessionReconfigure),
        SettingDescriptor("in.dataSource", group: "Input", title: "Microphone (data source)",
                          info: "setPreferredDataSource on the input port: bottom, front or back microphone.",
                          kind: .int(min: nil, max: nil, unit: "ID"), scope: .sessionReconfigure),
        SettingDescriptor("in.polarPattern", group: "Input", title: "Polar pattern",
                          info: "setPreferredPolarPattern on the data source.",
                          kind: .choice(polarChoices), scope: .sessionReconfigure),
    ]

    // MARK: Format

    static let format: [SettingDescriptor] = [
        SettingDescriptor("fmt.sampleFormat", group: "Format", title: "Sample format",
                          info: "PCM format of each packet. 32-bit float is the audio unit's native format.",
                          kind: .choice(formatChoices), scope: .unitRebuild, shipped: .set(.string("f32"))),
        SettingDescriptor("fmt.channels", group: "Format", title: "Channels",
                          info: "setPreferredInputNumberOfChannels and the unit's client format.",
                          kind: .int(min: 1, max: 8, unit: "channels"), scope: .sessionReconfigure, shipped: .set(.int(1))),
    ]

    // MARK: Audio unit

    static let unit: [SettingDescriptor] = [
        SettingDescriptor("unit.type", group: "Audio unit", title: "Input unit",
                          info: "RemoteIO is the plain hardware input. VoiceProcessingIO adds echo cancellation, noise suppression and AGC, with more delay.",
                          kind: .choice([.init("RemoteIO", .string("remoteIO")), .init("VoiceProcessingIO", .string("voiceProcessingIO"))]),
                          scope: .unitRebuild, shipped: .set(.string("remoteIO"))),
        onOff("unit.vpBypass", "Audio unit", "Voice processing: bypass", "kAUVoiceIOProperty_BypassVoiceProcessing.", .unitRebuild),
        onOff("unit.vpAGC", "Audio unit", "Voice processing: AGC", "kAUVoiceIOProperty_VoiceProcessingEnableAGC.", .unitRebuild),
        onOff("unit.vpMuteOutput", "Audio unit", "Voice processing: mute output", "kAUVoiceIOProperty_MuteOutput.", .unitRebuild),
        SettingDescriptor("unit.maxFramesPerSlice", group: "Audio unit", title: "Maximum frames per slice",
                          info: "kAudioUnitProperty_MaximumFramesPerSlice. Only a ceiling; the buffer size comes from the IO buffer duration.",
                          kind: .int(min: 64, max: 4096, unit: "frames"), scope: .unitRebuild, shipped: .set(.int(4096))),
    ]

    // MARK: Socket and protocol

    static let socket: [SettingDescriptor] = [
        onOff("sock.nodelay", "Socket", "TCP_NODELAY", "Each packet leaves at once instead of waiting to be coalesced.", .live, shipped: true),
        SettingDescriptor("sock.sndbuf", group: "Socket", title: "SO_SNDBUF",
                          info: "Send buffer. Small keeps a stalled computer from building up delay; packets are dropped whole when it is full. 8 KB is about 30 ms of mono audio (was 128 KB, about half a second).",
                          kind: .int(min: 4096, max: 8 << 20, unit: "bytes"), scope: .live, shipped: .set(.int(8192))),
        SettingDescriptor("sock.notsentLowat", group: "Socket", title: "TCP_NOTSENT_LOWAT",
                          info: "Only changes when poll reports the socket writable. The sender never polls, so this has no effect on the audio path.",
                          kind: .int(min: 1, max: 8 << 20, unit: "bytes"), scope: .live),
        SettingDescriptor("sock.serviceType", group: "Socket", title: "SO_NET_SERVICE_TYPE",
                          info: "Traffic class. VO marks the sockets as interactive voice.", kind: .choice([.init("BE", .int(0)), .init("BK_SYS", .int(1)), .init("BK", .int(2)), .init("RD", .int(3)),
                                                   .init("OAM", .int(4)), .init("AV", .int(5)), .init("RV", .int(6)), .init("VI", .int(7)),
                                                   .init("VO", .int(8)), .init("CTL", .int(9))]),
                          scope: .live, shipped: .set(.int(8))),
        onOff("sock.queueWhenBlocked", "Socket", "Queue packets while the computer is not reading",
              "On keeps up to 512 KB of packets in the app behind a blocked socket and sends them late. Off drops them, so new audio never waits behind old audio.",
              .live, shipped: false),
        SettingDescriptor("sock.sendMode", group: "Socket", title: "Send from",
                          info: "Input callback sends each buffer itself with a non-blocking send. Sender thread hands the buffer to a real-time thread first.",
                          kind: .choice([.init("Input callback", .string("direct")), .init("Sender thread", .string("handoff"))]),
                          scope: .unitRebuild, shipped: .set(.string("direct"))),
        onOff("proto.stats", "Socket", "Stats messages", "A Stats message on the sideband once a second.", .live, shipped: true),
    ]

    // MARK: Threads

    static let threads: [SettingDescriptor] = [
        SettingDescriptor("thr.transportQoS", group: "Threads", title: "Transport thread QoS",
                          info: "Accepts connections and answers clock pings.", kind: .choice(qosChoices), scope: .nextLaunch,
                          shipped: .set(.string("userInteractive"))),
        onOff("thr.senderWorkgroup", "Threads", "Sender thread joins the audio workgroup",
              "With Send from: Sender thread. The thread takes a real-time policy sized to the IO buffer and joins the input unit's workgroup.",
              .unitRebuild, shipped: true),
        SettingDescriptor("thr.senderComputationUs", group: "Threads", title: "Sender thread computation",
                          info: "Real-time computation budget for the sender thread. Not set = a quarter of the IO buffer, at most 500 us.",
                          kind: .int(min: 50, max: 20_000, unit: "us"), scope: .unitRebuild,
                          gate: Gate(.realTimePolicy, "Real-time thread policy", evidence: rtEvidence)),
    ]

    // MARK: App

    static let app: [SettingDescriptor] = [
        onOff("app.idleTimerDisabled", "App", "Keep screen awake", "isIdleTimerDisabled while the app is open.", .live, shipped: true),
        onOff("app.backgroundCapture", "App", "Keep running in the background",
              "Capture continues when you leave the app (UIBackgroundModes audio). Off stops the microphone in the background.",
              .live, shipped: true),
        onOff("app.liveMeter", "App", "Live level meter", "Off stops drawing the meter; capture is unchanged.", .live, shipped: true),
        onOff("app.hudStageTable", "App", "HUD stage table", "", .live, shipped: true),
        onOff("app.restartOnRouteChange", "App", "Restart on route change",
              "Rebuilds the input unit when the audio route changes, so the new microphone's format is picked up.", .live, shipped: true),
        onOff("app.keepUnitWarm", "App", "Keep the input unit ready",
              "When the microphone is switched off or interrupted, the input unit is stopped but kept, so the next start skips building it. Off rebuilds it every time.",
              .live, shipped: true),
    ]

    // MARK: Build-time (Info.plist)

    static let build: [SettingDescriptor] = [
        onOff("build.backgroundModes", "Build", "Background mode audio",
              "Info.plist UIBackgroundModes audio: required to keep capturing in the background.", .buildTime, shipped: true),
    ]

    // MARK: Presets (non-gated only; shown as a diff first)

    public static let presets: [Preset] = [
        Preset(id: "lowLatency", title: "Low latency",
               info: "Smallest hardware buffer, plain input unit, each buffer sent straight from the input callback.",
               values: [
                "sess.ioBufferDuration": .set(.double(0.001)),
                "unit.type": .set(.string("remoteIO")),
                "sock.sendMode": .set(.string("direct")),
                "sock.nodelay": .set(.bool(true)),
               ]),
        Preset(id: "voice", title: "Voice",
               info: "Voice processing with echo cancellation, noise suppression and automatic gain. Adds a little delay.",
               values: [
                "unit.type": .set(.string("voiceProcessingIO")),
                "unit.vpAGC": .set(.bool(true)),
                "sess.mode": .set(.string("voiceChat")),
               ]),
        Preset(id: "studio", title: "Studio",
               info: "Stereo with the phone's own processing turned off.",
               values: [
                "sess.mode": .set(.string("measurement")),
                "fmt.channels": .set(.int(2)),
                "in.polarPattern": .set(.string("stereo")),
                "fmt.sampleFormat": .set(.string("f32")),
               ]),
    ]
}

/// The schema test fails if any ID from an earlier build (SchemaHistory) is missing.
public enum StaticSchema {
    public static var ids: Set<String> { Set(StaticCatalogue.all.map(\.id)) }
}
