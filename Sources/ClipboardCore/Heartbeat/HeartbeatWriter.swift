import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Writes `heartbeat.txt` (`running <unix seconds>\n`) every 0.5 s while the control server listens
/// and deletes it on stop. The Send Clipboard shortcut reads it with Get File (Error If Not Found off)
/// and opens the app first when it is missing or older than 2 s, instead of a URL call that would
/// abort the run.
///
/// Each beat writes a temp file and renames it over the old one, so a reader never sees a partial
/// line. All state is confined to `queue`; the main thread never touches the disk.
public final class HeartbeatWriter: @unchecked Sendable {
    public static let interval: DispatchTimeInterval = .milliseconds(500)
    /// What the shortcuts treat as not running.
    public static let staleAfter: TimeInterval = 2

    public static func line(at date: Date) -> String { "running \(Int(date.timeIntervalSince1970))\n" }

    /// Under 2 s old. A missing file is not fresh.
    public static func isFresh(modified: Date?, now: Date) -> Bool {
        guard let modified else { return false }
        return now.timeIntervalSince(modified) < staleAfter
    }

    public static func isFresh(path: String, now: Date = Date()) -> Bool {
        let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        return isFresh(modified: modified, now: now)
    }

    public let path: String
    private let tempPath: String
    private let interval: DispatchTimeInterval
    private let now: @Sendable () -> Date
    private let queue = DispatchQueue(label: "com.tetherly.dev.clipboard.heartbeat", qos: .utility)
    // confined to `queue`
    private var timer: DispatchSourceTimer?
    private var beatCount = 0

    /// `tempDirectory` must be on the same volume as `path` (the app's tmp folder is), so the rename
    /// is atomic and no part file shows in the Files app.
    public init(path: String, tempDirectory: String, interval: DispatchTimeInterval = HeartbeatWriter.interval,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.path = path
        self.tempPath = (tempDirectory as NSString).appendingPathComponent("heartbeat.txt.part")
        self.interval = interval
        self.now = now
    }

    /// Writes at once, then every interval. Idempotent.
    public func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            beat()
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(50))
            t.setEventHandler { [weak self] in self?.beat() }
            t.resume()
            timer = t
        }
    }

    /// Stops the beat and deletes the file. Idempotent.
    public func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            unlink(tempPath)
            unlink(path)
        }
    }

    /// Waits for every queued start, stop and beat.
    public func flush() { queue.sync {} }

    public var isRunning: Bool { queue.sync { timer != nil } }

    /// Beats written since this writer was made.
    public var beats: Int { queue.sync { beatCount } }

    private func beat() {
        let data = Data(Self.line(at: now()).utf8)
        guard FileManager.default.createFile(atPath: tempPath, contents: data) else { return }
        if rename(tempPath, path) == 0 {
            beatCount += 1
        } else {
            // a temp folder on another volume: write in place rather than not at all
            unlink(tempPath)
            if (try? data.write(to: URL(fileURLWithPath: path), options: .atomic)) != nil { beatCount += 1 }
        }
    }
}
