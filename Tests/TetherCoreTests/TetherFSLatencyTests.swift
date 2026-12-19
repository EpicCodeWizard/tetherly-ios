import Foundation
import Testing
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
@testable import TetherCore

// The cable fast paths (sendfile or pread into a reused buffer, the write straight from the receive
// buffer, the bench zero path) must put exactly the bytes the reference encoders put on the wire; the
// cheaper helpers must answer exactly as the reference ones do.

private struct LatClient {
    let fd: Int32

    init?(port: UInt16) {
        #if canImport(Glibc)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = SOCK_STREAM
        #endif
        let s = socket(AF_INET, streamType, 0)
        guard s >= 0 else { return nil }
        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard rc == 0 else { _ = close(s); return nil }
        fd = s
    }

    func shut() { _ = close(fd) }

    /// The whole reply frame, header included, as raw bytes.
    func roundTrip(_ bytes: [UInt8]) -> [UInt8]? {
        var sent = 0
        while sent < bytes.count {
            let r = bytes.withUnsafeBytes { send(fd, $0.baseAddress! + sent, bytes.count - sent, 0) }
            if r <= 0 { return nil }
            sent += r
        }
        guard let head = recvN(TetherFSProtocol.headerSize), let h = TetherFSProtocol.decodeHeader(head) else { return nil }
        guard let body = recvN(Int(h.payloadLen)) else { return nil }
        return head + body
    }

    private func recvN(_ n: Int) -> [UInt8]? {
        guard n > 0 else { return [] }
        var buf = [UInt8](repeating: 0, count: n)
        var got = 0
        while got < n {
            let r = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, n - got, 0) }
            if r <= 0 { return nil }
            got += r
        }
        return buf
    }
}

private func tempTree() -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("tfs-lat-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private func pattern(_ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) } }

@Suite(.serialized) struct TetherFSFastPathTests {
    @Test(arguments: [TFSServerTuning.ReadPath.sendfile, .pread])
    func readRepliesAreByteIdentical(_ mode: TFSServerTuning.ReadPath) {
        let root = tempTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let content = pattern(3 * 1024 * 1024 + 777)
        try? Data(content).write(to: root.appendingPathComponent("big.bin"))
        TFSServerTuning.readPath = mode
        defer { TFSServerTuning.readPath = .sendfile }
        let server = TetherFSServer(port: 0, backend: TetherFSDiskBackend(base: root.path))
        #expect(server.start())
        defer { server.stop() }
        guard let c = LatClient(port: server.boundPort) else { Issue.record("no connection"); return }
        defer { c.shut() }
        // whole, a 1 MB range, a piece-sized range, a tail past the end, a read at the end, tiny
        let cases: [(UInt64, UInt32)] = [(0, 8 << 20), (1 << 20, 1 << 20), (12345, 65536), (3 << 20, 4096),
                                         (UInt64(content.count), 100), (5, 1), (0, 64 * 1024 + 1)]
        for (off, len) in cases {
            let start = Int(min(off, UInt64(content.count)))
            let end = min(start + Int(len), content.count)
            let want = TetherFSProtocol.encodeReadResponse(status: .ok, data: Array(content[start..<end]))
            let got = c.roundTrip(TetherFSProtocol.encodeReadRequest(path: "/big.bin", offset: off, length: len))
            #expect(got == want, "offset \(off) length \(len)")
        }
        // A missing file still gets its status from the reference path.
        let miss = c.roundTrip(TetherFSProtocol.encodeReadRequest(path: "/nope", offset: 0, length: 10))
        #expect(miss == TetherFSProtocol.encodeReadResponse(status: .notFound, data: []))
    }

    @Test func benchZeroPathIsByteIdentical() {
        let root = tempTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = TetherFSServer(port: 0, backend: TetherFSDiskBackend(base: root.path))
        #expect(server.start())
        defer { server.stop() }
        guard let c = LatClient(port: server.boundPort) else { Issue.record("no connection"); return }
        defer { c.shut() }
        for len: UInt32 in [0, 1, 2 << 20, 9 << 20] {
            let want = TetherFSProtocol.encodeReadResponse(status: .ok, data: [UInt8](repeating: 0, count: min(Int(len), TFSFileMeta.maxRead)))
            #expect(c.roundTrip(TetherFSProtocol.encodeReadRequest(path: TetherFSServer.benchZeroPath, offset: 0, length: len)) == want)
        }
    }

    @Test func writesFromTheReceiveBufferAnswerAsBefore() {
        let root = tempTree()
        defer { try? FileManager.default.removeItem(at: root) }
        try? Data().write(to: root.appendingPathComponent("w.bin"))
        let server = TetherFSServer(port: 0, backend: TetherFSDiskBackend(base: root.path))
        #expect(server.start())
        defer { server.stop() }
        guard let c = LatClient(port: server.boundPort) else { Issue.record("no connection"); return }
        defer { c.shut() }
        let a = pattern(256 * 1024)
        let b = pattern(1000).reversed().map { $0 }
        #expect(c.roundTrip(TetherFSProtocol.encodeWriteRequest(path: "/w.bin", offset: 0, data: a))
                == TetherFSProtocol.encodeWriteResponse(status: .ok, value: UInt64(a.count)))
        #expect(c.roundTrip(TetherFSProtocol.encodeWriteRequest(path: "/w.bin", offset: 100, data: b))
                == TetherFSProtocol.encodeWriteResponse(status: .ok, value: UInt64(b.count)))
        var expect = a
        expect.replaceSubrange(100..<1100, with: b)
        let on = (try? Data(contentsOf: root.appendingPathComponent("w.bin"))).map { Array($0) }
        #expect(on == expect)
        // The bench sink drops the data and answers the count.
        #expect(c.roundTrip(TetherFSProtocol.encodeWriteRequest(path: TetherFSServer.benchSinkPath, offset: 0, data: a))
                == TetherFSProtocol.encodeWriteResponse(status: .ok, value: UInt64(a.count)))
        // A file that does not exist: the same status the reference path gives.
        let old = TetherFSDiskBackend(base: root.path).write("/missing/x.bin", offset: 0, data: [1, 2, 3])
        #expect(c.roundTrip(TetherFSProtocol.encodeWriteRequest(path: "/missing/x.bin", offset: 0, data: [1, 2, 3]))
                == TetherFSProtocol.encodeWriteResponse(status: old.0, value: old.1))
        // A payload whose data length overruns it: RespError Io, and the connection keeps going.
        var bad = TetherFSProtocol.encodeWriteRequest(path: "/w.bin", offset: 0, data: [1, 2, 3, 4])
        bad[16 + 4 + 6 + 8] = 200   // the u32 data length
        #expect(c.roundTrip(bad) == TetherFSProtocol.encodeErrorResponse(status: .io))
        let short = TetherFSProtocol.frame(.reqWrite, [1, 0])
        #expect(c.roundTrip(short) == TetherFSProtocol.encodeErrorResponse(status: .io))
        #expect(c.roundTrip(TetherFSProtocol.encodeStatRequest(path: "/w.bin")) != nil)
    }

    @Test func stageStatsDrain() {
        let s = TFSStageStats()
        for v in 1...100 { s.add(.list, micros: UInt64(v)) }
        s.add(.write, micros: 7)
        s.addBytes(10)
        let (stages, bytes) = s.drain()
        #expect(bytes == 10)
        let list = stages.first { $0.name == "list" }
        #expect(list?.n == 100)
        #expect(list?.p50 == 51)
        #expect(list?.p99 == 99)
        #expect(list?.max == 100)
        #expect(stages.first { $0.name == "write" }?.p50 == 7)
        #expect(s.drain().stages.isEmpty)
    }
}

@Suite struct TetherFSHelperTests {
    /// The reference standardize, without the fast path.
    private func slowStandardize(_ path: String) -> String {
        var out: [String] = []
        for c in path.split(separator: "/").map(String.init) {
            if c == "." { continue }
            if c == ".." { if !out.isEmpty { out.removeLast() }; continue }
            out.append(c)
        }
        return "/" + out.joined(separator: "/")
    }

    @Test func standardizeMatchesTheOldResult() {
        let inputs = ["", "/", "//", "/a", "/a/", "a", "a/b", "/a//b", "/a/./b", "/a/../b", "/..", "/.", "/.a",
                      "/a/..b", "/a/b..", "/a/...", "/private/var/mobile", "/x/y/z/", "./x", "/caf\u{E9}/\u{1F600}",
                      "/a/.", "/a/..", "/../../etc/passwd", "/a b/c d", "/.hidden/.x"]
        for p in inputs { #expect(PathUtil.standardize(p) == slowStandardize(p), "\(p)") }
        #expect(PathUtil.isStandard("/a/b"))
        #expect(!PathUtil.isStandard("/a/b/"))
    }

    @Test func removeSubtreeKeepsSiblings() {
        var c = AccessCache()
        for p in ["/a", "/a/b", "/a/b/c", "/ab", "/a2/x", "/z"] { c.set(p, AccessRecord(status: .readable)) }
        c.removeSubtree("/a")
        #expect(Set(c.records.keys) == ["/ab", "/a2/x", "/z"])
        c.removeSubtree("/")
        #expect(c.records.isEmpty)
    }

    /// A synthetic tree: folder "/d<i>" has children per the shape; enough folders to compact the queue.
    private final class WideBackend: TetherFSBackend, @unchecked Sendable {
        let fan: Int
        init(fan: Int) { self.fan = fan }
        func enumerate(_ path: String) -> (TFSStatus, [TFSEntry]) {
            let depth = path == "/" ? 0 : path.split(separator: "/").count
            if depth >= 2 { return (.ok, [TFSEntry(name: "f.txt")]) }
            return (.ok, (0..<fan).map { TFSEntry(name: "d\($0)", isDir: true) })
        }
        func stat(_ path: String) -> (TFSStatus, TFSEntry?) { (.notFound, nil) }
        func read(_ path: String, offset: UInt64, length: UInt32) -> (TFSStatus, [UInt8]) { (.notFound, []) }
    }

    @Test func treeWalkIsBreadthFirstPastTheCompaction() {
        let fan = 90   // 1 + 90 + 8100 folders
        var order: [String] = []
        let complete = WideBackend(fan: fan).walkTree(root: "/") { dir, _, _ in order.append(dir); return true }
        #expect(complete)
        var want = ["/"]
        for i in 0..<fan { want.append("/d\(i)") }
        for i in 0..<fan { for j in 0..<fan { want.append("/d\(i)/d\(j)") } }
        #expect(order == want)
    }

    private func same(_ r: (TFSStatus, [UInt8]), _ s: TFSStatus, _ b: [UInt8]) -> Bool { r.0 == s && r.1 == b }

    @Test func growingLeafAnswersARangeOnceItArrives() {
        let leaf = TFSGrowingLeaf(declared: 300_000)
        let data = pattern(300_000)
        let first = data.prefix(100_000)
        Array(first).withUnsafeBytes { leaf.append(bytes: $0) }
        // Already in: no wait.
        #expect(same(leaf.read(offset: 0, length: 4096), .ok, Array(data[0..<4096])))
        // Not yet in: waits for the writer.
        let writer = Thread {
            Thread.sleep(forTimeInterval: 0.05)
            Array(data[100_000...]).withUnsafeBytes { leaf.append(bytes: $0) }
            leaf.finish(ok: true)
        }
        writer.start()
        let r = leaf.read(offset: 200_000, length: 50_000)
        #expect(r.0 == .ok)
        #expect(r.1 == Array(data[200_000..<250_000]))
        #expect(leaf.finalSize() == 300_000)
        // Past the end: empty, like a file.
        #expect(same(leaf.read(offset: 300_000, length: 10), .ok, []))
    }

    @Test func growingLeafSpillsToAFileAndFails() {
        let big = TFSGrowingLeaf(declared: UInt64(TFSGrowingLeaf.memoryLimit) + 1)
        #expect(big.memoryBudget == 0)
        let data = pattern(70_000)
        data.withUnsafeBytes { big.append(bytes: $0) }
        data.withUnsafeBytes { big.append(bytes: $0) }
        big.finish(ok: true)
        #expect(same(big.read(offset: 69_990, length: 20), .ok, Array(data[69_990...]) + Array(data[0..<10])))
        #expect(big.finalSize() == 140_000)

        let broken = TFSGrowingLeaf(declared: 1000)
        pattern(10).withUnsafeBytes { broken.append(bytes: $0) }
        broken.finish(ok: false)
        #expect(same(broken.read(offset: 0, length: 5), .ok, Array(pattern(10)[0..<5])))   // what arrived
        #expect(broken.read(offset: 0, length: 500).0 == .io)
        #expect(broken.finalSize() == nil)
        #expect(broken.isFailed)
    }
}
