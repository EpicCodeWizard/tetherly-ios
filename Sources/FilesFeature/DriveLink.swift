import DataLink
import Foundation
import Observation
import Common

/// The PC's drive rides the data link's "files" service; the link picks cable, Wi-Fi or
/// Bluetooth. This only counts the drive's open channels.
@MainActor
@Observable
final class DriveLink {
    static let shared = DriveLink()
    nonisolated static let service = "files"

    private(set) var channels = 0

    func update(channels n: Int) {
        channels = n
        // a suspended app (auto-lock) never answers, so the drive dies under Explorer
        ScreenAwake.shared.set("files.drive", n > 0)
    }
}
