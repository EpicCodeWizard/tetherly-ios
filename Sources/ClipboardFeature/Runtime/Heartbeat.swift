import Foundation
import ClipboardCore

/// Documents/heartbeat.txt, which Files shows as On My iPhone > Tetherly > heartbeat.txt. Written while
/// the control server listens on 127.0.0.1:47432, deleted when it stops.
enum Heartbeat {
    static let file: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("heartbeat.txt")
    private static let writer = HeartbeatWriter(path: file.path, tempDirectory: NSTemporaryDirectory())

    /// What the shortcuts check: the file exists and is under 2 s old.
    static func isFresh() -> Bool { HeartbeatWriter.isFresh(path: file.path) }

    /// Starts the beat (writes at once) or stops it and deletes the file. Idempotent, never blocks.
    static func update(running: Bool) {
        if running { writer.start() } else { writer.stop() }
    }
}
