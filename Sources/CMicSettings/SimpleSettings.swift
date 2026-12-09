import Foundation

/// Row IDs missing from `values` take their shipped state; no values = the out-of-the-box choice.
public struct SimpleOption: Equatable, Sendable {
    public var title: String
    public var values: [String: SettingState]

    public init(_ title: String, _ values: [String: SettingState] = [:]) {
        self.title = title
        self.values = values
    }

    public var isShipped: Bool { values.isEmpty }
}

/// Exactly one option is the shipped state (host-tested).
public struct SimpleRow: Equatable, Sendable, Identifiable {
    public var key: String
    public var section: String
    public var title: String
    public var ids: [String]
    public var options: [SimpleOption]
    /// Shown as an on/off switch; the options are titled "On" and "Off".
    public var isToggle: Bool

    public var id: String { key }

    public init(_ key: String, section: String, title: String, ids: [String], options: [SimpleOption], isToggle: Bool = false) {
        self.key = key
        self.section = section
        self.title = title
        self.ids = ids
        self.options = options
        self.isToggle = isToggle
    }
}

/// Never names a gated setting (host-tested). Preset-based rows read the preset.
public enum SimpleSettings {
    static func preset(_ id: String) -> Preset? { StaticCatalogue.presets.first { $0.id == id } }

    public static let rows: [SimpleRow] = {
        let voice = preset("voice")?.values ?? [:]
        func onOff(_ id: String, shippedOn: Bool) -> [SimpleOption] {
            shippedOn ? [SimpleOption("On"), SimpleOption("Off", [id: .set(.bool(false))])]
                      : [SimpleOption("Off"), SimpleOption("On", [id: .set(.bool(true))])]
        }
        return [
            SimpleRow("quality", section: "Audio", title: "Quality", ids: ["fmt.sampleFormat", "fmt.channels", "in.polarPattern"], options: [
                SimpleOption("Standard"),
                SimpleOption("Stereo", ["fmt.channels": .set(.int(2)), "in.polarPattern": .set(.string("stereo"))]),
                SimpleOption("Compact", ["fmt.sampleFormat": .set(.string("s16"))]),
            ]),
            SimpleRow("latency", section: "Audio", title: "Latency", ids: ["sess.ioBufferDuration"], options: [
                SimpleOption("Lowest"),
                SimpleOption("Balanced", ["sess.ioBufferDuration": .set(.double(0.005))]),
                SimpleOption("Relaxed", ["sess.ioBufferDuration": .set(.double(0.010))]),
                SimpleOption("Battery saver", ["sess.ioBufferDuration": .set(.double(0.020))]),
            ]),
            SimpleRow("processing", section: "Audio", title: "Processing", ids: voice.keys.sorted(), options: [
                SimpleOption("Off"),
                SimpleOption("Voice", voice),
                SimpleOption("Raw", ["sess.mode": .set(.string("measurement"))]),
            ]),
            SimpleRow("sampleRate", section: "Audio", title: "Sample rate", ids: ["sess.sampleRate"], options: [
                SimpleOption("48 kHz"),
                SimpleOption("44.1 kHz", ["sess.sampleRate": .set(.double(44100))]),
                SimpleOption("24 kHz", ["sess.sampleRate": .set(.double(24000))]),
                SimpleOption("16 kHz", ["sess.sampleRate": .set(.double(16000))]),
            ]),
            SimpleRow("gain", section: "Microphone", title: "Input gain", ids: ["sess.inputGain"], options: [
                SimpleOption("Auto"),
            ]),
            SimpleRow("screenAwake", section: "App", title: "Keep screen awake", ids: ["app.idleTimerDisabled"],
                      options: onOff("app.idleTimerDisabled", shippedOn: true), isToggle: true),
            SimpleRow("background", section: "App", title: "Keep running in the background", ids: ["app.backgroundCapture"],
                      options: onOff("app.backgroundCapture", shippedOn: true), isToggle: true),
            SimpleRow("mixAudio", section: "App", title: "Let other audio keep playing", ids: ["sess.mixWithOthers"],
                      options: onOff("sess.mixWithOthers", shippedOn: true), isToggle: true),
        ]
    }()

    public static var allIDs: Set<String> { Set(rows.flatMap(\.ids)) }

    /// nil when no option matches ("Custom").
    public static func match(_ row: SimpleRow, state: (String) -> SettingState, shipped: (String) -> SettingState) -> Int? {
        row.options.firstIndex { option in
            row.ids.allSatisfy { state($0) == (option.values[$0] ?? shipped($0)) }
        }
    }
}
