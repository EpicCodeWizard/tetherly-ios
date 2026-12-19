import DataLink
import Foundation
import Observation
import TetherlyKit
import L10n

/// The PC's drive rides the data link's "files" service; the link picks cable, Wi-Fi or
/// Bluetooth. This only counts the drive's open channels for the status line.
@MainActor
@Observable
final class DriveLink {
    static let shared = DriveLink()
    nonisolated static let service = "files"

    private(set) var channels = 0

    var statusText: String {
        guard channels > 0 else { return L("files.status.waitingForPC") }
        switch DataLink.shared.activeTransport {
        case .wired: return L("files.status.connectedCable")
        case .wifi: return L("files.status.connectedWifi")
        case .bluetooth: return L("files.status.connectedBluetooth")
        case nil: return L("files.status.connected")
        }
    }

    func update(channels n: Int) {
        channels = n
        KeepAlivePiP.shared.setInUse(n > 0)
        KeepAlivePiP.shared.setStatus(statusText)
        // a suspended app (auto-lock) never answers, so the drive dies under Explorer
        ScreenAwake.shared.set("files.drive", n > 0)
    }
}
