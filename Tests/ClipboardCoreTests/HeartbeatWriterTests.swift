import Foundation
import Testing
@testable import ClipboardCore

@Suite(.serialized) struct HeartbeatWriterTests {
    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func read(_ path: String) -> String? {
        FileManager.default.contents(atPath: path).map { String(decoding: $0, as: UTF8.self) }
    }

    @Test func lineFormat() {
        #expect(HeartbeatWriter.line(at: Date(timeIntervalSince1970: 1_766_000_000.9)) == "running 1766000000\n")
        #expect(HeartbeatWriter.line(at: Date(timeIntervalSince1970: 0)) == "running 0\n")
    }

    @Test func cadenceAndStaleWindow() {
        #expect(HeartbeatWriter.interval == .milliseconds(500))
        #expect(HeartbeatWriter.staleAfter == 2)
    }

    @Test func staleDetection() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(HeartbeatWriter.isFresh(modified: now, now: now))
        #expect(HeartbeatWriter.isFresh(modified: now.addingTimeInterval(-1.9), now: now))
        #expect(!HeartbeatWriter.isFresh(modified: now.addingTimeInterval(-2), now: now))
        #expect(!HeartbeatWriter.isFresh(modified: now.addingTimeInterval(-60), now: now))
        #expect(!HeartbeatWriter.isFresh(modified: nil, now: now))
    }

    @Test func missingFileIsNotFresh() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(!HeartbeatWriter.isFresh(path: dir.appendingPathComponent("heartbeat.txt").path))
    }

    @Test func writesAtOnceWithTheCurrentTime() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("heartbeat.txt").path
        let fixed = Date(timeIntervalSince1970: 1_766_000_123)
        let w = HeartbeatWriter(path: path, tempDirectory: dir.path, interval: .seconds(60), now: { fixed })
        w.start()
        w.flush()
        #expect(read(path) == "running 1766000123\n")
        #expect(w.beats == 1)
        #expect(w.isRunning)
        #expect(HeartbeatWriter.isFresh(path: path))
        // the part file never stays behind for the Files app to show
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("heartbeat.txt.part").path))
        w.stop()
        w.flush()
    }

    @Test func beatsEveryHalfSecond() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("heartbeat.txt").path
        let w = HeartbeatWriter(path: path, tempDirectory: dir.path)
        w.start()
        w.start() // idempotent: one timer
        try await Task.sleep(for: .milliseconds(1_300))
        let beats = w.beats
        // one at start, then at 0.5 s and 1.0 s
        #expect(beats >= 3 && beats <= 4, "beats \(beats)")
        let line = try #require(read(path))
        #expect(line.hasPrefix("running ") && line.hasSuffix("\n"))
        let stamp = try #require(Int(line.dropFirst("running ".count).dropLast()))
        #expect(abs(stamp - Int(Date().timeIntervalSince1970)) <= 2)
        w.stop()
        w.flush()
    }

    @Test func stopDeletesTheFileAndEndsTheBeat() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("heartbeat.txt").path
        let w = HeartbeatWriter(path: path, tempDirectory: dir.path, interval: .milliseconds(100))
        w.start()
        w.flush()
        #expect(FileManager.default.fileExists(atPath: path))
        w.stop()
        w.flush()
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(!w.isRunning)
        let after = w.beats
        try await Task.sleep(for: .milliseconds(350))
        #expect(w.beats == after)
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(!HeartbeatWriter.isFresh(path: path))
        w.stop() // idempotent
        w.flush()
    }

    @Test func restartsAfterStop() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("heartbeat.txt").path
        let w = HeartbeatWriter(path: path, tempDirectory: dir.path, interval: .seconds(60))
        w.start(); w.stop(); w.start()
        w.flush()
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(w.isRunning)
        w.stop()
        w.flush()
    }

    @Test func recreatesAFileDeletedInFiles() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("heartbeat.txt").path
        let w = HeartbeatWriter(path: path, tempDirectory: dir.path, interval: .milliseconds(100))
        w.start()
        w.flush()
        try FileManager.default.removeItem(atPath: path)
        try await Task.sleep(for: .milliseconds(300))
        #expect(FileManager.default.fileExists(atPath: path))
        w.stop()
        w.flush()
    }
}
