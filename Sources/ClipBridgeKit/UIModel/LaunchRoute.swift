import Foundation

public enum LaunchRoute: Sendable, Equatable {
    case start, send, receive, pair, other

    public init(url: URL) {
        guard url.scheme?.lowercased() == "clipbridge" else { self = .other; return }
        switch url.host?.lowercased() {
        case "start": self = .start
        case "send": self = .send
        case "receive": self = .receive
        case "pair": self = .pair
        default: self = .other
        }
    }

    /// True when a shortcut opened the app and the user should swipe back afterwards.
    public var fromShortcut: Bool { self == .start || self == .send || self == .receive }

    public var headline: String {
        switch self {
        case .start: return "Ready"
        case .send: return "Sending"
        case .receive: return "Receiving"
        case .pair: return "Pairing"
        case .other: return ""
        }
    }

    public static let swipeBack = "ClipBridge is running. Swipe back to your shortcut."
}
