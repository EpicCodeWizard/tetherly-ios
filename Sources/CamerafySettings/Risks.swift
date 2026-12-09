import Foundation

/// Text for the "Use anyway" popup.
public struct RiskWarning: Equatable, Sendable, Identifiable {
    public var title: String
    public var message: String
    public var id: String { title + message }

    public init(title: String, message: String) {
        self.title = title
        self.message = message
    }
}

/// What happened on this phone. Shown before a risky choice is applied.
public enum RiskFacts {
    public static let fps120 = "120 fps capture and encode made this iPhone kernel panic and restart on 2026-11-10."
    public static let bitrate150 = "A 150 Mbit/s H.264 bitrate at 1080p60 made this iPhone kernel panic and restart on 2026-11-11. The safe default is 50 Mbit/s."
    public static let lowLatencyRC = "EnableLowLatencyRateControl caused -12912 encoder errors and made this iPhone restart three times."
    public static let firstFrameFreeze = "Very high frame rates have frozen the hardware encoder on its first frame."
}

/// Every non-developer choice is allowed; these are the ones that ask first.
public enum Risks {
    public static let safeBitrate: Int64 = 50_000_000

    /// Settings with a value that asks first; the list shows a warning icon next to them.
    public static func isRisky(_ d: SettingDescriptor) -> Bool {
        d.gate != nil || FrameRateLimits.frameRateIDs.contains(d.id) || d.id == "enc.bitrate1080p60"
    }

    public static func frameRate(_ fps: Double) -> RiskWarning? {
        guard fps > FrameRateLimits.safeFPS + 0.01 else { return nil }
        return RiskWarning(title: "Use \(trim(fps)) fps?",
                           message: "\(RiskFacts.fps120) \(RiskFacts.firstFrameFreeze) The video can stop and the phone can restart.")
    }

    public static func bitrate(_ bitsPerSecond: Int64) -> RiskWarning? {
        guard bitsPerSecond > safeBitrate else { return nil }
        return RiskWarning(title: "Use \(bitsPerSecond / 1_000_000) Mbit/s?",
                           message: "\(RiskFacts.bitrate150) A higher bitrate can make the phone restart.")
    }

    /// nil when the choice is safe: not set, the default, or a value with no known risk.
    public static func warning(for d: SettingDescriptor, _ state: SettingState) -> RiskWarning? {
        guard let v = state.value, state != d.shipped else { return nil }
        if FrameRateLimits.frameRateIDs.contains(d.id) { return v.doubleValue.flatMap(frameRate) }
        switch d.id {
        case "enc.bitrate1080p60":
            return v.intValue.flatMap(bitrate)
        case "enc.spec.lowLatencyRC":
            return v.boolValue == true ? RiskWarning(title: "Turn on low-latency rate control?",
                                                     message: "\(RiskFacts.lowLatencyRC) The video can stop and the phone can restart.") : nil
        case "exp.sensor120":
            return v.boolValue == true ? RiskWarning(title: "Run the sensor at 120 fps?",
                                                     message: "The camera runs at 120 fps and the encoder gets 60. \(RiskFacts.fps120) The phone can restart.") : nil
        case "enc.realTimeInHFR", "enc.allowRefusedFormats":
            return v.boolValue == true ? RiskWarning(title: "Use this setting?",
                                                     message: "\(RiskFacts.firstFrameFreeze) \(RiskFacts.fps120) The phone can restart.") : nil
        default:
            guard let gate = d.gate else { return nil }
            return RiskWarning(title: "Use this setting?", message: gate.evidence)
        }
    }

    static func trim(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(format: "%.3g", v) }
}
