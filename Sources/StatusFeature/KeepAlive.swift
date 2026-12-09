import TetherlyKit

/// Facade over the portal's shared keep-alive (`TetherlyKit.KeepAlive`, `.engine`).
@MainActor
final class KeepAlive {
    static let shared = KeepAlive()
    static let owner = "status"

    func start() {
        TetherlyKit.KeepAlive.shared.acquire(Self.owner, .engine)
    }

    func stop() {
        TetherlyKit.KeepAlive.shared.release(Self.owner)
    }
}
