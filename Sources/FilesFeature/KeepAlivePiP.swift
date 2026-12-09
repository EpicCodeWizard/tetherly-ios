import SwiftUI
import TetherlyKit

/// Facade over the portal's shared keep-alive (`KeepAlive`, `.card`), kept for the Files call sites.
@MainActor
final class KeepAlivePiP {
    static let shared = KeepAlivePiP()
    static let owner = "files"

    func start() {
        KeepAlive.shared.acquire(Self.owner, .card)
        KeepAlive.shared.setStatus(Self.owner, DriveLink.shared.statusText)
    }

    func stop() {
        KeepAlive.shared.release(Self.owner)
    }

    func setStatus(_ text: String) {
        KeepAlive.shared.setStatus(Self.owner, text)
    }
}

/// The portal hosts the PiP source layer, so this is empty.
struct KeepAliveHost: View {
    var body: some View { Color.clear }
}
