import DataLink
import Foundation
import Observation
import TetherlyKit

/// The PC's drive rides the data link's "files" service; the link picks cable, Wi-Fi or
/// Bluetooth. This only counts the drive's open channels for the status line.
@MainActor
@Observable
final class DriveLink {
    static let shared = DriveLink()
    nonisolated static let service = "files"

    private(set) var channels = 0

    var statusText: String {
        guard channels > 0 else { return "Waiting for the PC" }
        switch DataLink.shared.activeTransport {
        case .wired: return "PC connected by cable"
        case .wifi: return "PC connected over Wi-Fi"
        case .bluetooth: return "PC connected over Bluetooth"
        case nil: return "PC connected"
        }
    }

    func update(channels n: Int) {
        channels = n
        KeepAlivePiP.shared.setStatus(statusText)
        // a suspended app (auto-lock) never answers, so the drive dies under Explorer
        ScreenAwake.shared.set("files.drive", n > 0)
    }
}
