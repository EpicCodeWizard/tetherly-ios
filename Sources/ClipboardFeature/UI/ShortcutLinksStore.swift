import Foundation
import ClipBridgeKit

@MainActor
final class ShortcutLinksStore: ObservableObject {
    @Published private(set) var links: ShortcutLinks

    private let defaults: UserDefaults
    private var fetched = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        links = ShortcutLinks.resolve(remote: nil, cached: Self.cached(in: defaults),
                                      bundled: ShortcutLinksConfig.bundled)
    }

    /// Fetches the remote links once per app launch. Failures keep the current value.
    func refresh() async {
        guard !fetched, let endpoint = ShortcutLinksConfig.remoteEndpoint else { return }
        fetched = true
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: ShortcutLinksConfig.timeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              data.count <= 16 * 1024,
              let remote = ShortcutLinks.decode(data) else {
            fetched = false
            return
        }
        defaults.set(remote.encoded(), forKey: ShortcutLinksConfig.cacheKey)
        links = ShortcutLinks.resolve(remote: remote, cached: nil, bundled: ShortcutLinksConfig.bundled)
    }

    private static func cached(in defaults: UserDefaults) -> ShortcutLinks? {
        defaults.data(forKey: ShortcutLinksConfig.cacheKey).flatMap(ShortcutLinks.decode)
    }
}
