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

/// Every setting is allowed; gated ones ask first.
public enum Risks {
    public static func isRisky(_ d: SettingDescriptor) -> Bool { d.gate != nil }

    /// nil when the choice is safe: not set, the default, or an ungated setting.
    public static func warning(for d: SettingDescriptor, _ state: SettingState) -> RiskWarning? {
        guard let gate = d.gate, state.isSet, state != d.shipped else { return nil }
        return RiskWarning(title: "Use this setting?", message: "\(gate.evidence) The microphone can stop until the app restarts.")
    }
}
