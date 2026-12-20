import UIKit

/// Opens this app's own Settings page (its permission toggles). Bluetooth pages are never opened
/// from the app: the user opens Settings themselves and starts at its top.
@MainActor
public enum SystemSettings {
    public enum Page: Sendable {
        /// The top of the Settings app.
        case root
    }

    /// The URLs to try for `page`, in order; the app's page is the last resort.
    nonisolated public static func candidates(_ page: Page) -> [String] {
        switch page {
        // iOS 26 sends App-Prefs: to Settings > Apps, a page that confuses more than it helps:
        // the app's own page (its permission toggles) is the only target
        case .root: return []
        }
    }

    public static func open(_ page: Page = .root) {
        let tries = candidates(page).compactMap(URL.init(string:))
        func next(_ i: Int) {
            guard i < tries.count else {
                if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                return
            }
            UIApplication.shared.open(tries[i], options: [:]) { ok in
                if !ok { MainActor.assumeIsolated { next(i + 1) } }
            }
        }
        next(0)
    }
}
