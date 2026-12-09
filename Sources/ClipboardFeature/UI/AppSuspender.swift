import UIKit

/// Sends the app to the Home Screen with the normal close animation. The process keeps running so the
/// loopback server and keep-alive survive for the next shortcut run: there is deliberately no exit.
enum AppSuspender {
    private static let selector = NSSelectorFromString("suspend")

    static var isAvailable: Bool { UIApplication.shared.responds(to: selector) }

    /// Suspends on the main thread. Returns false (and does nothing) when the selector is missing.
    @MainActor @discardableResult
    static func suspend() -> Bool {
        guard isAvailable else { return false }
        UIApplication.shared.perform(selector)
        return true
    }
}
