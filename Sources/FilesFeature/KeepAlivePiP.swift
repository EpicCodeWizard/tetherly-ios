import SwiftUI
import TetherlyKit

/// Facade over the portal's shared keep-alive (`KeepAlive`, `.card`), kept for the Files call sites.
/// The PiP card is held only while the drive server runs AND a PC has drive channels open, so
/// leaving the app with nobody on the drive shows no PiP. A short linger rides out link moves.
@MainActor
final class KeepAlivePiP {
    static let shared = KeepAlivePiP()
    static let owner = "files"
    /// Channels can drop and reopen when the link switches; don't flap the PiP for that.
    static let linger: Duration = .seconds(10)

    private var serving = false
    private var inUse = false
    private var held = false
    private var lingerTask: Task<Void, Never>?

    /// The drive server started.
    func start() {
        serving = true
        apply()
    }

    /// The drive server stopped.
    func stop() {
        serving = false
        apply()
    }

    /// The PC's drive channels opened (`true`) or all closed.
    func setInUse(_ on: Bool) {
        inUse = on
        apply()
    }

    func setStatus(_ text: String) {
        guard held else { return }
        KeepAlive.shared.setStatus(Self.owner, text)
    }

    private func apply() {
        let want = serving && inUse
        if want {
            lingerTask?.cancel()
            lingerTask = nil
            guard !held else { return }
            held = true
            KeepAlive.shared.acquire(Self.owner, .card)
            KeepAlive.shared.setStatus(Self.owner, DriveLink.shared.statusText)
            return
        }
        guard held else { return }
        if !serving {
            release()
            return
        }
        guard lingerTask == nil else { return }
        lingerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.linger)
            guard let self, !Task.isCancelled else { return }
            self.lingerTask = nil
            if !(self.serving && self.inUse) { self.release() }
        }
    }

    private func release() {
        lingerTask?.cancel()
        lingerTask = nil
        held = false
        KeepAlive.shared.release(Self.owner)
    }
}

/// The portal hosts the PiP source layer, so this is empty.
struct KeepAliveHost: View {
    var body: some View { Color.clear }
}
