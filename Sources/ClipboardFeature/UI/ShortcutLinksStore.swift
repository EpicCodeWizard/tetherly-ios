import Foundation
import ClipboardCore

/// The iCloud links of the two shortcuts: the last good copy at once, then shortcuts.json.
@MainActor
final class ShortcutLinksStore: ObservableObject {
    enum State: Equatable { case loading, ready, failed }

    @Published private(set) var links: ShortcutLinks
    @Published private(set) var state: State

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let cached = defaults.data(forKey: ShortcutLinksConfig.cacheKey).flatMap(ShortcutLinks.decode)
        links = cached ?? ShortcutLinks()
        state = cached == nil ? .loading : .ready
    }

    /// Fetches shortcuts.json. A failure keeps the cached links when there are any.
    func refresh() async {
        if !links.hasAny { state = .loading }
        var request = URLRequest(url: ShortcutLinksConfig.remoteURL, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: ShortcutLinksConfig.timeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              data.count <= 16 * 1024,
              let remote = ShortcutLinks.decode(data) else {
            state = links.hasAny ? .ready : .failed
            return
        }
        defaults.set(remote.encoded(), forKey: ShortcutLinksConfig.cacheKey)
        links = remote
        state = .ready
    }
}
