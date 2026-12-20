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

/// Gated settings appear only as opt-in options that ask first (host-tested). Preset-based rows read the preset.
public enum SimpleSettings {
    static func preset(_ id: String) -> Preset? { StaticCatalogue.presets.first { $0.id == id } }

    static let qualityIDs = ["enc.bitrate1080p60", "enc.profile", "enc.entropy"]
    /// Mbit/s at 1080p60; 50 is the default, above it asks first.
    static let bitrates = [10, 20, 30, 50, 80, 100, 150, 200, 240]

    public static let rows: [SimpleRow] = {
        let maxQuality = preset("maxQuality")?.values ?? [:]
        let lowLatency = preset("lowLatency")?.values ?? [:]
        let sharper = maxQuality.filter { qualityIDs.contains($0.key) }
        let bias = stride(from: -2.0, through: 2.0, by: 0.5).map { v in
            v == 0 ? SimpleOption("0") : SimpleOption(v > 0 ? "+\(trim(v))" : trim(v), ["dev.exposureBias": .set(.double(v))])
        }
        func onOff(_ id: String, shippedOn: Bool) -> [SimpleOption] {
            shippedOn ? [SimpleOption("On"), SimpleOption("Off", [id: .set(.bool(false))])]
                      : [SimpleOption("Off"), SimpleOption("On", [id: .set(.bool(true))])]
        }
        return [
            SimpleRow("quality", section: "Video", title: "Quality", ids: qualityIDs, options: [
                SimpleOption("Standard"),
                SimpleOption("Smoother", ["enc.bitrate1080p60": .set(.int(30_000_000))]),
                SimpleOption("Sharper", sharper),
            ]),
            SimpleRow("latency", section: "Video", title: "Latency", ids: lowLatency.keys.sorted(), options: [
                SimpleOption("Standard"),
                SimpleOption("Lowest", lowLatency),
            ]),
            SimpleRow("bitrate", section: "Video", title: "Bitrate", ids: ["enc.bitrate1080p60"],
                      options: bitrates.map { mbps in
                          mbps == 50 ? SimpleOption("50 Mbit/s") : SimpleOption("\(mbps) Mbit/s", ["enc.bitrate1080p60": .set(.int(Int64(mbps) * 1_000_000))])
                      }),
            SimpleRow("lowLatencyProfile", section: "Video", title: "Low latency profile", ids: ["ll.enabled"],
                      options: onOff("ll.enabled", shippedOn: false), isToggle: true),
            SimpleRow("sensor120", section: "Video", title: "Sensor at 120 fps", ids: ["exp.sensor120"],
                      options: onOff("exp.sensor120", shippedOn: false), isToggle: true),
            SimpleRow("lowLatencyRC", section: "Video", title: "Low-latency rate control", ids: ["enc.spec.lowLatencyRC"],
                      options: onOff("enc.spec.lowLatencyRC", shippedOn: false), isToggle: true),
            SimpleRow("stabilization", section: "Video", title: "Stabilization", ids: ["conn.stabilization"], options: [
                SimpleOption("Off"),
                SimpleOption("Standard", ["conn.stabilization": .set(.string("standard"))]),
                SimpleOption("Cinematic", ["conn.stabilization": .set(.string("cinematic"))]),
                SimpleOption("Cinematic extended", ["conn.stabilization": .set(.string("cinematicExtended"))]),
                SimpleOption("Cinematic extended enhanced", ["conn.stabilization": .set(.string("cinematicExtendedEnhanced"))]),
                SimpleOption("Preview optimized", ["conn.stabilization": .set(.string("previewOptimized"))]),
                SimpleOption("Auto", ["conn.stabilization": .set(.string("auto"))]),
            ]),
            SimpleRow("mirror", section: "Video", title: "Mirror", ids: ["conn.mirrored"],
                      options: onOff("conn.mirrored", shippedOn: false), isToggle: true),
            SimpleRow("focus", section: "Camera", title: "Focus", ids: ["dev.focusMode"], options: [
                SimpleOption("Auto"),
                SimpleOption("Auto once", ["dev.focusMode": .set(.int(1))]),
                SimpleOption("Locked", ["dev.focusMode": .set(.int(0))]),
            ]),
            SimpleRow("exposure", section: "Camera", title: "Exposure", ids: ["dev.exposureMode"], options: [
                SimpleOption("Auto"),
                SimpleOption("Auto once", ["dev.exposureMode": .set(.int(1))]),
                SimpleOption("Locked", ["dev.exposureMode": .set(.int(0))]),
                SimpleOption("Manual", ["dev.exposureMode": .set(.int(3))]),
            ]),
            SimpleRow("brightness", section: "Camera", title: "Brightness", ids: ["dev.exposureBias"], options: bias),
            SimpleRow("whiteBalance", section: "Camera", title: "White balance", ids: ["dev.wbMode"], options: [
                SimpleOption("Auto"),
                SimpleOption("Auto once", ["dev.wbMode": .set(.int(1))]),
                SimpleOption("Locked", ["dev.wbMode": .set(.int(0))]),
            ]),
            SimpleRow("zoom", section: "Camera", title: "Zoom", ids: ["dev.zoom"], options: [
                SimpleOption("1x"),
                SimpleOption("2x", ["dev.zoom": .set(.double(2))]),
            ]),
            SimpleRow("torch", section: "Camera", title: "Flashlight", ids: ["dev.torchMode"], options: [
                SimpleOption("Off"),
                SimpleOption("On", ["dev.torchMode": .set(.int(1))]),
                SimpleOption("Auto", ["dev.torchMode": .set(.int(2))]),
            ]),
            SimpleRow("hdr", section: "Camera", title: "HDR", ids: ["dev.videoHDR"], options: [
                SimpleOption("Auto"),
                SimpleOption("On", ["dev.videoHDR": .set(.bool(true))]),
                SimpleOption("Off", ["dev.videoHDR": .set(.bool(false))]),
            ]),
            SimpleRow("screenAwake", section: "App", title: "Keep screen awake", ids: ["app.idleTimerDisabled"],
                      options: onOff("app.idleTimerDisabled", shippedOn: true), isToggle: true),
            SimpleRow("pip", section: "App", title: "Picture in Picture", ids: ["app.pipAutoStart"],
                      options: onOff("app.pipAutoStart", shippedOn: true), isToggle: true),
            SimpleRow("mixAudio", section: "App", title: "Let other audio keep playing", ids: ["app.audioMixWithOthers"],
                      options: onOff("app.audioMixWithOthers", shippedOn: true), isToggle: true),
        ]
    }()

    public static var allIDs: Set<String> { Set(rows.flatMap(\.ids)) }

    public static func zoomTitle(_ factor: Double) -> String { "\(trim(factor))x" }

    static func trim(_ v: Double) -> String {
        v == v.rounded() ? String(Int(v)) : String(format: "%g", v)
    }

    /// nil when no option matches ("Custom").
    public static func match(_ row: SimpleRow, state: (String) -> SettingState, shipped: (String) -> SettingState) -> Int? {
        row.options.firstIndex { option in
            row.ids.allSatisfy { state($0) == (option.values[$0] ?? shipped($0)) }
        }
    }
}
