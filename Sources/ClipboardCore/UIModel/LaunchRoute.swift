import Foundation
import L10n

public enum LaunchRoute: Sendable, Equatable {
    case send, receive, pair, other

    public init(url: URL) {
        guard url.scheme?.lowercased() == "tetherly" else { self = .other; return }
        switch url.host?.lowercased() {
        case "send": self = .send
        case "receive": self = .receive
        case "pair": self = .pair
        default: self = .other
        }
    }

    /// True when the share extension or the local server opened the app for a transfer, so the user
    /// swipes back afterwards.
    public var showsBanner: Bool { self == .send || self == .receive }

    public var headline: String {
        switch self {
        case .send: return L("clipboard.launch.route.send")
        case .receive: return L("clipboard.launch.route.receive")
        case .pair: return L("clipboard.launch.route.pair")
        case .other: return ""
        }
    }

    public static var swipeBack: String { L("clipboard.launch.swipeBack") }
}
