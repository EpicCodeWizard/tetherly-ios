import Common

/// Facade over the portal's shared keep-alive (`Common.KeepAlive`, `.engine`).
@MainActor
final class KeepAlive {
    static let shared = KeepAlive()
    static let owner = "status"

    func start() {
        Common.KeepAlive.shared.acquire(Self.owner, .engine)
    }

    func stop() {
        Common.KeepAlive.shared.release(Self.owner)
    }
}
