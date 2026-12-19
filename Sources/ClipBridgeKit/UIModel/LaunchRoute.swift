import Foundation
import L10n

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
        case .start: return L("clipboard.launch.route.start")
        case .send: return L("clipboard.launch.route.send")
        case .receive: return L("clipboard.launch.route.receive")
        case .pair: return L("clipboard.launch.route.pair")
        case .other: return ""
        }
    }

    public static var swipeBack: String { L("clipboard.launch.swipeBack") }
}
