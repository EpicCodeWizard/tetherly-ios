import Foundation
import Testing
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
@testable import TetherCore

// Golden bytes copied verbatim from tetherfswin/tests/vectors/tetherfs_vectors.json. The Swift
// encoder must produce these exact bytes and the decoder must round-trip them: this is the
// byte-for-byte interop guarantee with the Windows cfapi provider.
private let goldenVectors: [String: String] = [
    "req_enumerate": "544653310100010000000000100000000c0000002f707269766174652f766172",
    "req_stat": "54465331010002000000000014000000100000002f707269766174652f7661722f6c6f67",
    "req_read": "54465331010003000000000018000000080000002f612f622e62696eefcdab896745230100000100",
    "resp_enumerate": "544653310100810000000000bc00000000000000030000000900000070686f746f2e6a70670c0000000040e2010000000000020000000100000004000000030000000600000005000000080000000700000009000000636166c3a92e74787400000000000700000000000000020000000100000004000000030000000600000005000000080000000700000003000000766172030c0000002f707269766174652f76617200000000000000000200000001000000040000000300000006000000050000000800000007000000",
    "resp_stat": "5446533101008200000000003b0000000000000006000000524541444d4504000000002a000000000000000200000001000000040000000300000006000000050000000800000007000000",
    "resp_read": "544653310100830000000000180000000000000010000000000102030405060708090a0b0c0d0e0f",
    "resp_error": "544653310100ff00000000000400000001000000",
    "req_enumerate_tree": "54465331010004000000000005000000010000002f",
    "tree_chunk_root": "54465331010084000000000072000000010000002f0002000000010000006101000000000000000000000000020000000100000004000000030000000600000005000000080000000700000005000000662e747874000000000005000000000000000200000001000000040000000300000006000000050000000800000007000000",
    "tree_chunk_a": "54465331010084000000000045000000020000002f61000100000009000000696e6e65722e62696e000000000003000000000000000200000001000000040000000300000006000000050000000800000007000000",
    "tree_end": "544653310100850000000000050000000000000000",
    "req_device_info": "54465331010005000000000000000000",
    "resp_device_info": "54465331010086000000000022000000000000000a0000006950686f6e652d53696d00000000200000000000000010000000",
    "req_create": "54465331010006000000000007000000020000002f7801",
    "req_write": "54465331010007000000000016000000020000002f7800000000000000000400000041424344",
    "req_truncate": "5446533101000800000000000e000000020000002f780a00000000000000",
    "req_delete": "54465331010009000000000006000000020000002f78",
    "req_rename": "5446533101000a00000000000c000000020000002f78020000002f79",
    "req_setattr": "5446533101000b00000000000f000000020000002f78000000000000000002",
    "resp_write": "5446533101008700000000000c000000000000000400000000000000",
    "req_icon": "5446533101000c00000000001c000000180000002f5465746865722d4c69627261726965732f50686f746f73",
    "resp_icon": "5446533101008800000000000c000000000000001800000000000000",
]

private let deviceInfoVector = TFSDeviceInfo(name: "iPhone-Sim",
                                             totalCapacity: 0x0000_0020_0000_0000,
                                             freeCapacity: 0x0000_0010_0000_0000)

// The children in tree_chunk_root / tree_chunk_a (same deliberate tick values as the other vectors).
private let treeRootEntries: [TFSEntry] = [
    TFSEntry(name: "a", isDir: true, size: 0,
             created: tCreated, modified: tModified, accessed: tAccessed, changed: tChanged),
    TFSEntry(name: "f.txt", isDir: false, size: 5,
             created: tCreated, modified: tModified, accessed: tAccessed, changed: tChanged),
]
private let treeAEntries: [TFSEntry] = [
    TFSEntry(name: "inner.bin", isDir: false, size: 3,
             created: tCreated, modified: tModified, accessed: tAccessed, changed: tChanged),
]

private func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

private func bytes(fromHex s: String) -> [UInt8] {
    var out: [UInt8] = []
    var it = s.startIndex
    while it < s.endIndex {
        let next = s.index(it, offsetBy: 2)
        out.append(UInt8(s[it..<next], radix: 16)!)
        it = next
    }
    return out
}

/// (hi << 32) | lo, matching the deliberate test tick values in the vectors.
private func tick(_ hi: UInt64, _ lo: UInt64) -> UInt64 { (hi << 32) | lo }
private let tCreated = tick(1, 2), tModified = tick(3, 4), tAccessed = tick(5, 6), tChanged = tick(7, 8)

private let vectorEntries: [TFSEntry] = [
    TFSEntry(name: "photo.jpg", isDir: false, isSymlink: false, readOnly: true, hidden: true,
             symlinkTarget: "", size: 123_456,
             created: tCreated, modified: tModified, accessed: tAccessed, changed: tChanged),
    TFSEntry(name: "café.txt", isDir: false, isSymlink: false, readOnly: false, hidden: false,
             symlinkTarget: "", size: 7,
             created: tCreated, modified: tModified, accessed: tAccessed, changed: tChanged),
    TFSEntry(name: "var", isDir: true, isSymlink: true, readOnly: false, hidden: false,
             symlinkTarget: "/private/var", size: 0,
             created: tCreated, modified: tModified, accessed: tAccessed, changed: tChanged),
]

private let readmeEntry = TFSEntry(name: "README", isDir: false, isSymlink: false, readOnly: true,
                                   hidden: false, symlinkTarget: "", size: 42,
                                   created: tCreated, modified: tModified, accessed: tAccessed, changed: tChanged)

@Suite struct TetherFSGoldenTests {
    @Test func encoderMatchesEveryGoldenVector() {
        #expect(hex(TetherFSProtocol.encodeEnumerateRequest(path: "/private/var")) == goldenVectors["req_enumerate"])
        #expect(hex(TetherFSProtocol.encodeStatRequest(path: "/private/var/log")) == goldenVectors["req_stat"])
        #expect(hex(TetherFSProtocol.encodeReadRequest(path: "/a/b.bin", offset: 0x0123456789ABCDEF, length: 0x00010000)) == goldenVectors["req_read"])
        #expect(hex(TetherFSProtocol.encodeEnumerateResponse(status: .ok, entries: vectorEntries)) == goldenVectors["resp_enumerate"])
        #expect(hex(TetherFSProtocol.encodeStatResponse(status: .ok, entry: readmeEntry)) == goldenVectors["resp_stat"])
        #expect(hex(TetherFSProtocol.encodeReadResponse(status: .ok, data: Array(UInt8(0)...UInt8(15)))) == goldenVectors["resp_read"])
        #expect(hex(TetherFSProtocol.encodeErrorResponse(status: .notFound)) == goldenVectors["resp_error"])
        #expect(hex(TetherFSProtocol.encodeEnumerateTreeRequest(rootPath: "/")) == goldenVectors["req_enumerate_tree"])
        #expect(hex(TetherFSProtocol.encodeTreeChunk(dirPath: "/", chunkFlags: 0, entries: treeRootEntries)) == goldenVectors["tree_chunk_root"])
        #expect(hex(TetherFSProtocol.encodeTreeChunk(dirPath: "/a", chunkFlags: 0, entries: treeAEntries)) == goldenVectors["tree_chunk_a"])
        #expect(hex(TetherFSProtocol.encodeTreeEnd(status: .ok, endFlags: 0)) == goldenVectors["tree_end"])
        #expect(hex(TetherFSProtocol.encodeDeviceInfoRequest()) == goldenVectors["req_device_info"])
        #expect(hex(TetherFSProtocol.encodeDeviceInfoResponse(status: .ok, info: deviceInfoVector)) == goldenVectors["resp_device_info"])
        #expect(hex(TetherFSProtocol.encodeCreateRequest(path: "/x", directory: true)) == goldenVectors["req_create"])
        #expect(hex(TetherFSProtocol.encodeWriteRequest(path: "/x", offset: 0, data: Array("ABCD".utf8))) == goldenVectors["req_write"])
        #expect(hex(TetherFSProtocol.encodeTruncateRequest(path: "/x", size: 10)) == goldenVectors["req_truncate"])
        #expect(hex(TetherFSProtocol.encodeDeleteRequest(path: "/x")) == goldenVectors["req_delete"])
        #expect(hex(TetherFSProtocol.encodeRenameRequest(from: "/x", to: "/y")) == goldenVectors["req_rename"])
        #expect(hex(TetherFSProtocol.encodeSetAttrRequest(path: "/x", modified: 0, flags: TFSSetAttrFlags.makeWritable)) == goldenVectors["req_setattr"])
        #expect(hex(TetherFSProtocol.encodeWriteResponse(status: .ok, value: 4)) == goldenVectors["resp_write"])
        #expect(hex(TetherFSProtocol.encodeIconRequest(path: "/Tether-Libraries/Photos")) == goldenVectors["req_icon"])
        #expect(hex(TetherFSProtocol.encodeIconResponse(status: .ok, icon: .photos, png: [])) == goldenVectors["resp_icon"])
    }

    @Test func decoderRoundTripsEveryGoldenVector() {
        for (name, h) in goldenVectors {
            let raw = bytes(fromHex: h)
            let msg = TetherFSProtocol.decodeMessage(raw)
            #expect(msg != nil, "decode \(name)")
            guard let (header, payload) = msg else { continue }
            // Re-encoding the decoded message reproduces the original bytes exactly.
            let reencoded: [UInt8]
            switch header.type {
            case .reqEnumerate:
                reencoded = TetherFSProtocol.encodeEnumerateRequest(path: TetherFSProtocol.decodeEnumerateRequest(payload)!)
            case .reqStat:
                reencoded = TetherFSProtocol.encodeStatRequest(path: TetherFSProtocol.decodeStatRequest(payload)!)
            case .reqRead:
                let r = TetherFSProtocol.decodeReadRequest(payload)!
                reencoded = TetherFSProtocol.encodeReadRequest(path: r.path, offset: r.offset, length: r.length)
            case .respEnumerate:
                let r = TetherFSProtocol.decodeEnumerateResponse(payload)!
                reencoded = TetherFSProtocol.encodeEnumerateResponse(status: r.status, entries: r.entries)
            case .respStat:
                let r = TetherFSProtocol.decodeStatResponse(payload)!
                reencoded = TetherFSProtocol.encodeStatResponse(status: r.status, entry: r.entry)
            case .respRead:
                let r = TetherFSProtocol.decodeReadResponse(payload)!
                reencoded = TetherFSProtocol.encodeReadResponse(status: r.status, data: r.data)
            case .respError:
                reencoded = TetherFSProtocol.encodeErrorResponse(status: TetherFSProtocol.decodeErrorResponse(payload)!)
            case .reqEnumerateTree:
                reencoded = TetherFSProtocol.encodeEnumerateTreeRequest(rootPath: TetherFSProtocol.decodeEnumerateTreeRequest(payload)!)
            case .respTreeChunk:
                let r = TetherFSProtocol.decodeTreeChunk(payload)!
                reencoded = TetherFSProtocol.encodeTreeChunk(dirPath: r.dirPath, chunkFlags: r.chunkFlags, entries: r.entries)
            case .respTreeEnd:
                let r = TetherFSProtocol.decodeTreeEnd(payload)!
                reencoded = TetherFSProtocol.encodeTreeEnd(status: r.status, endFlags: r.endFlags)
            case .reqDeviceInfo:
                reencoded = TetherFSProtocol.encodeDeviceInfoRequest()
            case .respDeviceInfo:
                let r = TetherFSProtocol.decodeDeviceInfoResponse(payload)!
                reencoded = TetherFSProtocol.encodeDeviceInfoResponse(status: r.status, info: r.info)
            case .reqCreate:
                let r = TetherFSProtocol.decodeCreateRequest(payload)!
                reencoded = TetherFSProtocol.encodeCreateRequest(path: r.path, directory: r.directory)
            case .reqWrite:
                let r = TetherFSProtocol.decodeWriteRequest(payload)!
                reencoded = TetherFSProtocol.encodeWriteRequest(path: r.path, offset: r.offset, data: r.data)
            case .reqTruncate:
                let r = TetherFSProtocol.decodeTruncateRequest(payload)!
                reencoded = TetherFSProtocol.encodeTruncateRequest(path: r.path, size: r.size)
            case .reqDelete:
                reencoded = TetherFSProtocol.encodeDeleteRequest(path: TetherFSProtocol.decodeDeleteRequest(payload)!)
            case .reqRename:
                let r = TetherFSProtocol.decodeRenameRequest(payload)!
                reencoded = TetherFSProtocol.encodeRenameRequest(from: r.from, to: r.to)
            case .reqSetAttr:
                let r = TetherFSProtocol.decodeSetAttrRequest(payload)!
                reencoded = TetherFSProtocol.encodeSetAttrRequest(path: r.path, modified: r.modified, flags: r.flags)
            case .respWrite:
                let r = TetherFSProtocol.decodeWriteResponse(payload)!
                reencoded = TetherFSProtocol.encodeWriteResponse(status: r.status, value: r.value)
            case .reqIcon:
                reencoded = TetherFSProtocol.encodeIconRequest(path: TetherFSProtocol.decodeIconRequest(payload)!)
            case .respIcon:
                let r = TetherFSProtocol.decodeIconResponse(payload)!
                reencoded = TetherFSProtocol.encodeIconResponse(status: r.status, icon: r.icon, png: r.png)
            case .reqLinkInfo:
                reencoded = TetherFSProtocol.encodeLinkInfoRequest()
            case .respLinkInfo:
                let r = TetherFSProtocol.decodeLinkInfoResponse(payload)!
                reencoded = TetherFSProtocol.encodeLinkInfoResponse(status: r.status, info: r.info)
            case .reqWatch, .respWatch:
                reencoded = bytes(fromHex: h) // no golden vector; TetherFSWatchTests pins these
            }
            #expect(hex(reencoded) == h, "round trip \(name)")
        }
    }

    @Test func decodedGoldenValuesAreCorrect() {
        #expect(TetherFSProtocol.decodeEnumerateRequest(TetherFSProtocol.decodeMessage(bytes(fromHex: goldenVectors["req_enumerate"]!))!.payload) == "/private/var")
        let read = TetherFSProtocol.decodeReadRequest(TetherFSProtocol.decodeMessage(bytes(fromHex: goldenVectors["req_read"]!))!.payload)!
        #expect(read.path == "/a/b.bin")
        #expect(read.offset == 0x0123456789ABCDEF)
        #expect(read.length == 0x00010000)

        let en = TetherFSProtocol.decodeEnumerateResponse(TetherFSProtocol.decodeMessage(bytes(fromHex: goldenVectors["resp_enumerate"]!))!.payload)!
        #expect(en.status == .ok)
        #expect(en.entries == vectorEntries)
        #expect(en.entries[0].readOnly && en.entries[0].hidden)                 // photo.jpg
        #expect(en.entries[2].isDir && en.entries[2].isSymlink)                 // var -> symlink
        #expect(en.entries[2].symlinkTarget == "/private/var")

        let rd = TetherFSProtocol.decodeReadResponse(TetherFSProtocol.decodeMessage(bytes(fromHex: goldenVectors["resp_read"]!))!.payload)!
        #expect(rd.status == .ok)
        #expect(rd.data == Array(UInt8(0)...UInt8(15)))

        #expect(TetherFSProtocol.decodeErrorResponse(TetherFSProtocol.decodeMessage(bytes(fromHex: goldenVectors["resp_error"]!))!.payload) == .notFound)
    }

    /// Best effort: if the committed vectors file is reachable, confirm the embedded copy still
    /// matches it (guards against drift). Skipped silently when the file isn't on this host.
    @Test func embeddedVectorsMatchTheCommittedFile() {
        let candidates = [
            ProcessInfo.processInfo.environment["TETHERFS_VECTORS"],
            "/mnt/c/Users/<user>/Downloads/tetherfswin/tests/vectors/tetherfs_vectors.json",
        ].compactMap { $0 }
        guard let path = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return }
        for (name, h) in json {
            #expect(goldenVectors[name] == h.lowercased(), "committed vector \(name) differs from embedded copy")
        }
    }
}

@Suite struct TetherFSProtocolTests {
    @Test func headerEncodeAndParse() {
        let msg = TetherFSProtocol.encodeErrorResponse(status: .accessDenied)
        let header = TetherFSProtocol.decodeHeader(msg)
        #expect(header?.type == .respError)
        #expect(header?.payloadLen == 4)
        #expect(Array(msg[0..<4]) == [0x54, 0x46, 0x53, 0x31])
    }

    @Test func rejectsBadMagicVersionAndTruncation() {
        var bad = TetherFSProtocol.encodeEnumerateRequest(path: "/x")
        bad[0] = 0x58                                   // corrupt the magic
        #expect(TetherFSProtocol.decodeHeader(bad) == nil)

        var wrongVersion = TetherFSProtocol.encodeEnumerateRequest(path: "/x")
        wrongVersion[4] = 2                             // version 2
        #expect(TetherFSProtocol.decodeHeader(wrongVersion) == nil)

        let full = TetherFSProtocol.encodeEnumerateRequest(path: "/private/var")
        #expect(TetherFSProtocol.decodeHeader(Array(full.prefix(8))) == nil)          // short header
        #expect(TetherFSProtocol.decodeMessage(Array(full.prefix(full.count - 3))) == nil)  // truncated payload
    }

    @Test func entryAndStringRoundTrip() {
        let entries = [
            TFSEntry(name: "a/weird \u{1F600}.dat", size: 0xDEAD_BEEF_0000),
            TFSEntry(name: "", isDir: true),
            TFSEntry(name: "link", isSymlink: true, symlinkTarget: "/private/var/x"),
        ]
        let msg = TetherFSProtocol.encodeEnumerateResponse(status: .ok, entries: entries)
        let decoded = TetherFSProtocol.decodeEnumerateResponse(TetherFSProtocol.decodeMessage(msg)!.payload)!
        #expect(decoded.entries == entries)
    }

    @Test func nonOkResponsesCarryNoPayloadBody() {
        let en = TetherFSProtocol.decodeEnumerateResponse(TetherFSProtocol.decodeMessage(
            TetherFSProtocol.encodeEnumerateResponse(status: .accessDenied, entries: vectorEntries))!.payload)!
        #expect(en.status == .accessDenied)
        #expect(en.entries.isEmpty)   // count forced to 0 when status is not Ok

        let rd = TetherFSProtocol.decodeReadResponse(TetherFSProtocol.decodeMessage(
            TetherFSProtocol.encodeReadResponse(status: .notFound, data: [1, 2, 3]))!.payload)!
        #expect(rd.status == .notFound)
        #expect(rd.data.isEmpty)
    }
}

@Suite struct TetherFSTimeTests {
    @Test func filetimeTickConversion() {
        // The Unix epoch is 116444736000000000 FILETIME ticks.
        #expect(TFSTime.ticks(unixSeconds: 0, nanoseconds: 0) == 116_444_736_000_000_000)
        #expect(TFSTime.ticks(unixSeconds: 1, nanoseconds: 0) == 116_444_736_010_000_000)
        #expect(TFSTime.ticks(unixSeconds: 0, nanoseconds: 100) == 116_444_736_000_000_001)  // 100 ns == 1 tick
        #expect(TFSTime.ticks(unixSeconds: -(TFSTime.epochDeltaSeconds + 1), nanoseconds: 0) == 0)  // pre-1601 clamps
    }

    @Test func dateRoundTrip() {
        for secs in [0, 1, 1_700_000_000, 2_000_000_000] {
            let ticks = TFSTime.ticks(unixSeconds: Int64(secs), nanoseconds: 0)
            #expect(TFSTime.date(fromTicks: ticks).timeIntervalSince1970 == Double(secs))
            // A Date -> ticks -> Date cycle preserves the instant to well under a millisecond.
            let d = Date(timeIntervalSince1970: Double(secs) + 0.25)
            let back = TFSTime.date(fromTicks: TFSTime.ticks(from: d))
            #expect(abs(back.timeIntervalSince1970 - d.timeIntervalSince1970) < 0.001)
        }
    }
}

// MARK: Server loop

/// A tiny in-test TCP client that speaks the framed protocol against the running server.
private struct TFSTestClient {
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
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)   // 127.0.0.1
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { Glibc_or_Darwin_close(s); return nil }
        fd = s
    }

    func close() { Glibc_or_Darwin_close(fd) }

    func request(_ bytes: [UInt8]) -> (header: TFSHeader, payload: [UInt8])? {
        guard sendAll(bytes) else { return nil }
        return readFrame()
    }

    func writeRequest(_ bytes: [UInt8]) -> Bool { sendAll(bytes) }

    func readFrame() -> (header: TFSHeader, payload: [UInt8])? {
        guard let head = recvN(TetherFSProtocol.headerSize),
              let header = TetherFSProtocol.decodeHeader(head) else { return nil }
        let payload = header.payloadLen > 0 ? recvN(Int(header.payloadLen)) : []
        guard let payload else { return nil }
        return (header, payload)
    }

    private func sendAll(_ bytes: [UInt8]) -> Bool {
        var sent = 0
        while sent < bytes.count {
            let r = bytes.withUnsafeBytes { raw in send(fd, raw.baseAddress!.advanced(by: sent), bytes.count - sent, 0) }
            if r <= 0 { return false }
            sent += r
        }
        return true
    }

    private func recvN(_ n: Int) -> [UInt8]? {
        guard n > 0 else { return [] }
        var buf = [UInt8](repeating: 0, count: n)
        var got = 0
        while got < n {
            let r = buf.withUnsafeMutableBytes { raw in recv(fd, raw.baseAddress!.advanced(by: got), n - got, 0) }
            if r <= 0 { return nil }
            got += r
        }
        return buf
    }
}

private func Glibc_or_Darwin_close(_ fd: Int32) {
    #if canImport(Glibc)
    _ = Glibc.close(fd)
    #elseif canImport(Darwin)
    _ = Darwin.close(fd)
    #endif
}

@Suite struct TetherFSServerTests {
    private func makeTree() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tfs-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? Data(Array(UInt8(0)...UInt8(15))).write(to: root.appendingPathComponent("hello.txt"))
        try? FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try? Data("inner".utf8).write(to: root.appendingPathComponent("sub/inner.txt"))
        return root
    }

    @Test func enumerateStatReadRoundTripOverTheSocket() {
        let root = makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = TetherFSServer(port: 0, backend: TetherFSDiskBackend(base: root.path))
        #expect(server.start())
        defer { server.stop() }

        guard let client = TFSTestClient(port: server.boundPort) else {
            Issue.record("could not connect to the TetherFS server")
            return
        }
        defer { client.close() }

        let en = client.request(TetherFSProtocol.encodeEnumerateRequest(path: "/"))
        #expect(en?.header.type == .respEnumerate)
        let enr = en.flatMap { TetherFSProtocol.decodeEnumerateResponse($0.payload) }
        #expect(enr?.status == .ok)
        #expect(enr?.entries.map(\.name) == ["hello.txt", "sub"])   // disk backend sorts by name
        #expect(enr?.entries.first?.isDir == false)
        #expect(enr?.entries.first?.size == 16)
        #expect(enr?.entries.last?.isDir == true)
        #expect((enr?.entries.first?.modified ?? 0) > TFSTime.ticks(unixSeconds: 1_000_000_000, nanoseconds: 0))

        let st = client.request(TetherFSProtocol.encodeStatRequest(path: "/hello.txt"))
        let str = st.flatMap { TetherFSProtocol.decodeStatResponse($0.payload) }
        #expect(str?.status == .ok)
        #expect(str?.entry.name == "hello.txt")
        #expect(str?.entry.size == 16)
        #expect(str?.entry.isDir == false)

        let miss = client.request(TetherFSProtocol.encodeStatRequest(path: "/nope"))
        #expect(miss.flatMap { TetherFSProtocol.decodeStatResponse($0.payload) }?.status == .notFound)

        let rd = client.request(TetherFSProtocol.encodeReadRequest(path: "/hello.txt", offset: 0, length: 4096))
        let rdr = rd.flatMap { TetherFSProtocol.decodeReadResponse($0.payload) }
        #expect(rdr?.status == .ok)
        #expect(rdr?.data == Array(UInt8(0)...UInt8(15)))

        let range = client.request(TetherFSProtocol.encodeReadRequest(path: "/hello.txt", offset: 6, length: 5))
        let ranger = range.flatMap { TetherFSProtocol.decodeReadResponse($0.payload) }
        #expect(ranger?.status == .ok)
        #expect(ranger?.data == Array(UInt8(6)...UInt8(10)))

        let rmiss = client.request(TetherFSProtocol.encodeReadRequest(path: "/nope", offset: 0, length: 16))
        #expect(rmiss.flatMap { TetherFSProtocol.decodeReadResponse($0.payload) }?.status == .notFound)
    }

    @Test func listenerBindsLoopbackOnly() {
        let root = makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = TetherFSServer(port: 0, backend: TetherFSDiskBackend(base: root.path))
        #expect(server.start())
        defer { server.stop() }
        // Never INADDR_ANY: the writable service must not be reachable over the LAN.
        #expect(server.boundIsLoopback)
    }

    @Test func safeSliceClampsHugeOffsetWithoutTrapping() {
        let data = Array(UInt8(0)...UInt8(9))
        #expect(TFSFileMeta.slice(data, offset: 0, length: 100) == data)
        #expect(TFSFileMeta.slice(data, offset: 3, length: 4) == [3, 4, 5, 6])
        #expect(TFSFileMeta.slice(data, offset: 0x8000_0000_0000_0000, length: 100).isEmpty)  // no Int(UInt64) trap
        #expect(TFSFileMeta.slice(data, offset: .max, length: .max).isEmpty)
    }
}

// MARK: The default-view serving rule (drop phantoms, serve real incl. empty dirs, mark hidden)

@Suite struct TetherFSServedEntryTests {
    private func makeTree() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tfs-served-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? Data("v".utf8).write(to: root.appendingPathComponent("visible.txt"))
        try? Data("s".utf8).write(to: root.appendingPathComponent(".secret"))
        try? FileManager.default.createDirectory(at: root.appendingPathComponent("emptydir"), withIntermediateDirectories: true)
        return root
    }

    @Test func servedEntryRules() {
        let root = makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        func p(_ n: String) -> String { root.appendingPathComponent(n).path }

        // A dotfile is served and marked hidden.
        let secret = TFSFileMeta.servedEntry(realPath: p(".secret"), name: ".secret", appHidden: false)
        #expect(secret?.hidden == true)
        #expect(secret?.isDir == false)

        // A real empty directory is served as a directory, not dropped and not a 0-byte file.
        let empty = TFSFileMeta.servedEntry(realPath: p("emptydir"), name: "emptydir", appHidden: false)
        #expect(empty?.isDir == true)
        #expect(empty?.size == 0)
        #expect(empty?.hidden == false)

        // A normal file is visible (hidden=false); the same file marked app-hidden becomes hidden=true.
        #expect(TFSFileMeta.servedEntry(realPath: p("visible.txt"), name: "visible.txt", appHidden: false)?.hidden == false)
        #expect(TFSFileMeta.servedEntry(realPath: p("visible.txt"), name: "visible.txt", appHidden: true)?.hidden == true)

        // A path that does not exist is dropped (phantom well-known entry).
        #expect(TFSFileMeta.servedEntry(realPath: p("does-not-exist"), name: "does-not-exist", appHidden: false) == nil)
        #expect(TFSFileMeta.entry(realPath: p("does-not-exist"), name: "x") == nil)
    }

    @Test func diskBackendServesRealEntriesOnly() {
        let root = makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let (status, entries) = TetherFSDiskBackend(base: root.path).enumerate("/")
        #expect(status == .ok)
        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) })
        #expect(Set(byName.keys) == [".secret", "emptydir", "visible.txt"])   // no phantom entries
        #expect(byName[".secret"]?.hidden == true)
        #expect(byName["emptydir"]?.isDir == true)
        #expect(byName["visible.txt"]?.hidden == false)
    }
}

// MARK: Virtual roots + router (Tether-Libraries / Tether-Locations)

private final class MockVirtualSource: TetherFSVirtualSource, @unchecked Sendable {
    let rootNodes: [TFSVirtualNode]
    let childMap: [String: [TFSVirtualNode]]
    let leafBytes: [String: [UInt8]]
    init(rootNodes: [TFSVirtualNode], childMap: [String: [TFSVirtualNode]], leafBytes: [String: [UInt8]]) {
        self.rootNodes = rootNodes
        self.childMap = childMap
        self.leafBytes = leafBytes
    }
    func roots() -> [TFSVirtualNode] { rootNodes }
    private let countLock = NSLock()
    private var childCalls = 0
    var childrenCalls: Int { countLock.lock(); defer { countLock.unlock() }; return childCalls }
    func children(of handle: String) -> (TFSStatus, [TFSVirtualNode]) {
        countLock.lock(); childCalls += 1; countLock.unlock()
        return childMap[handle].map { (.ok, $0) } ?? (.notFound, [])
    }
    func readLeaf(_ handle: String, offset: UInt64, length: UInt32) -> (TFSStatus, [UInt8]) {
        guard let b = leafBytes[handle] else { return (.notFound, []) }
        return (.ok, TFSFileMeta.slice(b, offset: offset, length: length))   // safe clamp, matches the app source
    }
}

@Suite struct TetherFSRouterTests {
    private func makeReal() -> (URL, TetherFSDiskBackend) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tfs-router-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? Data(Array(UInt8(0)...UInt8(15))).write(to: root.appendingPathComponent("hello.txt"))
        try? FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        return (root, TetherFSDiskBackend(base: root.path))
    }

    private func makeSource() -> MockVirtualSource {
        let roots = [
            TFSVirtualNode(name: "Tether-Libraries", isDir: true, handle: "lib"),
            TFSVirtualNode(name: "Tether-Locations", isDir: true, handle: "loc"),
        ]
        let child: [String: [TFSVirtualNode]] = [
            "lib": [TFSVirtualNode(name: "Photos", isDir: true, handle: "lib/photos"),
                    TFSVirtualNode(name: "All contacts.vcf", isDir: false, size: 12, handle: "leaf:vcf"),
                    // A leaf whose source would return MORE bytes than its declared size (the vCard
                    // over-read bug); the router must clamp the read to the declared size.
                    TFSVirtualNode(name: "Overshoot.bin", isDir: false, size: 3, handle: "leaf:over")],
            "lib/photos": [TFSVirtualNode(name: "IMG_0001.HEIC", isDir: false, size: 10, handle: "leaf:img")],
            "loc": [],   // no granted locations
        ]
        let leaves: [String: [UInt8]] = [
            "leaf:img": Array(UInt8(0)...UInt8(9)),
            "leaf:vcf": Array("BEGIN:VCARD\n".utf8),
            "leaf:over": Array(UInt8(0)...UInt8(9)),   // 10 bytes, but the node declares size 3
        ]
        return MockVirtualSource(rootNodes: roots, childMap: child, leafBytes: leaves)
    }

    /// Reading a library file must not re-list the folders above it on every request (that made
    /// each read of a photo pay for whole-album PhotoKit listings).
    @Test func repeatedReadsDoNotRelistFolders() {
        let (root, real) = makeReal()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = makeSource()
        let router = TetherFSRouter(real: real, virtual: source)
        #expect(router.enumerate("/Tether-Libraries/Photos").1.map(\.name) == ["IMG_0001.HEIC"])
        let afterListing = source.childrenCalls
        for _ in 0..<50 {
            let (st, bytes) = router.read("/Tether-Libraries/Photos/IMG_0001.HEIC", offset: 2, length: 3)
            #expect(st == .ok)
            #expect(bytes == [2, 3, 4])
        }
        #expect(router.stat("/Tether-Libraries/Photos/IMG_0001.HEIC").1?.size == 10)
        #expect(source.childrenCalls == afterListing)   // all served from resolved paths
        // A path never listed still resolves (walks once, then is cached).
        #expect(router.read("/Tether-Libraries/All contacts.vcf", offset: 0, length: 5).1 == Array("BEGIN".utf8))
        let afterFirst = source.childrenCalls
        _ = router.read("/Tether-Libraries/All contacts.vcf", offset: 0, length: 5)
        #expect(source.childrenCalls == afterFirst)
    }

    @Test func rootListingIncludesBothVirtualFolders() {
        let (root, real) = makeReal()
        defer { try? FileManager.default.removeItem(at: root) }
        let router = TetherFSRouter(real: real, virtual: makeSource())
        let (status, entries) = router.enumerate("/")
        #expect(status == .ok)
        let names = entries.map(\.name)
        #expect(names.contains("hello.txt"))          // real children still served
        #expect(names.contains("sub"))
        #expect(names.contains("Tether-Libraries"))    // virtual roots appended
        #expect(names.contains("Tether-Locations"))
        #expect(entries.first { $0.name == "Tether-Libraries" }?.isDir == true)
    }

    @Test func routesVirtualVsRealPaths() {
        let (root, real) = makeReal()
        defer { try? FileManager.default.removeItem(at: root) }
        let router = TetherFSRouter(real: real, virtual: makeSource())

        // Virtual: Tether-Libraries lists the mock sources.
        let lib = router.enumerate("/Tether-Libraries")
        #expect(lib.0 == .ok)
        #expect(lib.1.map(\.name) == ["Photos", "All contacts.vcf", "Overshoot.bin"])
        #expect(lib.1.first?.isDir == true)
        #expect(router.enumerate("/Tether-Libraries/Photos").1.map(\.name) == ["IMG_0001.HEIC"])

        // Real: a real subdir still routes to the real backend.
        #expect(router.enumerate("/sub").0 == .ok)
        #expect(router.stat("/hello.txt").0 == .ok)
        #expect(router.stat("/hello.txt").1?.size == 16)

        // An empty virtual folder lists nothing but is Ok.
        #expect(router.enumerate("/Tether-Locations").0 == .ok)
        #expect(router.enumerate("/Tether-Locations").1.isEmpty)
    }

    @Test func statAndReadVirtualLeaves() {
        let (root, real) = makeReal()
        defer { try? FileManager.default.removeItem(at: root) }
        let router = TetherFSRouter(real: real, virtual: makeSource())

        #expect(router.stat("/Tether-Libraries/Photos").1?.isDir == true)
        let leaf = router.stat("/Tether-Libraries/Photos/IMG_0001.HEIC")
        #expect(leaf.0 == .ok)
        #expect(leaf.1?.isDir == false)
        #expect(leaf.1?.size == 10)
        #expect(router.stat("/Tether-Libraries/nope").0 == .notFound)

        #expect(router.read("/Tether-Libraries/Photos/IMG_0001.HEIC", offset: 0, length: 100).1 == Array(UInt8(0)...UInt8(9)))
        #expect(router.read("/Tether-Libraries/Photos/IMG_0001.HEIC", offset: 2, length: 3).1 == [2, 3, 4])
        #expect(router.read("/Tether-Libraries/Photos", offset: 0, length: 10).0 == .accessDenied)   // a folder
        #expect(router.read("/Tether-Libraries/Photos/none", offset: 0, length: 10).0 == .notFound)
    }

    @Test func virtualLeafSizeMatchesReadBytes() {
        let (root, real) = makeReal()
        defer { try? FileManager.default.removeItem(at: root) }
        let router = TetherFSRouter(real: real, virtual: makeSource())

        // The invariant cfapi needs: a leaf's reported size equals the total bytes a full read returns,
        // so the cloud placeholder is sized correctly and hydrates (no "metadata corrupt" error).
        for path in ["/Tether-Libraries/All contacts.vcf", "/Tether-Libraries/Photos/IMG_0001.HEIC"] {
            let size = router.stat(path).1?.size
            let full = router.read(path, offset: 0, length: .max).1
            #expect(size == UInt64(full.count), "size == read bytes for \(path)")
            #expect((size ?? 0) > 0, "a leaf with content never reports size 0 for \(path)")
        }
        // A range read within the declared size returns exactly that slice.
        #expect(router.read("/Tether-Libraries/Photos/IMG_0001.HEIC", offset: 3, length: 4).1 == [3, 4, 5, 6])
    }

    @Test func readNeverExceedsDeclaredSize() {
        let (root, real) = makeReal()
        defer { try? FileManager.default.removeItem(at: root) }
        let router = TetherFSRouter(real: real, virtual: makeSource())

        // The source would hand back 10 bytes, but the leaf declared size 3: the router clamps so a
        // full read returns exactly the declared 3 bytes (cfapi rejects an over-read as corrupt).
        #expect(router.stat("/Tether-Libraries/Overshoot.bin").1?.size == 3)
        #expect(router.read("/Tether-Libraries/Overshoot.bin", offset: 0, length: 100).1 == [0, 1, 2])
        #expect(router.read("/Tether-Libraries/Overshoot.bin", offset: 1, length: 100).1 == [1, 2])
        #expect(router.read("/Tether-Libraries/Overshoot.bin", offset: 3, length: 100).1.isEmpty)
    }

    @Test func hugeOffsetOnAVirtualLeafReturnsEmptyWithoutTrapping() {
        let (root, real) = makeReal()
        defer { try? FileManager.default.removeItem(at: root) }
        let router = TetherFSRouter(real: real, virtual: makeSource())
        // A client-controlled offset > Int.max must not crash the readLeaf slice.
        let r = router.read("/Tether-Libraries/All contacts.vcf", offset: 0x8000_0000_0000_0000, length: 100)
        #expect(r.0 == .ok)
        #expect(r.1.isEmpty)
    }

    @Test func treeChunkSizesMatchReads() {
        let (root, real) = makeReal()
        defer { try? FileManager.default.removeItem(at: root) }
        let router = TetherFSRouter(real: real, virtual: makeSource())
        // Drive the TREE path: every leaf the walk emits must read back exactly its declared size (the
        // contacts over-read regression was a tree chunk sizing a leaf that READ then over-returned).
        _ = router.walkTree(root: "/Tether-Libraries") { dir, entries, _ in
            for e in entries where !e.isDir {
                let path = dir == "/" ? "/" + e.name : dir + "/" + e.name
                let read = router.read(path, offset: 0, length: .max).1
                #expect(UInt64(read.count) == e.size, "tree chunk size == read length for \(path)")
            }
            return true
        }
    }
}

// MARK: Device info, stable library filenames, and Tether-Locations symlinks

private struct StubBackend: TetherFSBackend {
    let info: TFSDeviceInfo
    func enumerate(_ path: String) -> (TFSStatus, [TFSEntry]) { (.ok, []) }
    func stat(_ path: String) -> (TFSStatus, TFSEntry?) { (.notFound, nil) }
    func read(_ path: String, offset: UInt64, length: UInt32) -> (TFSStatus, [UInt8]) { (.notFound, []) }
    func deviceInfo() -> TFSDeviceInfo? { info }
}

@Suite struct TetherFSDeviceAndNameTests {
    @Test func deviceInfoRoundTripsOverTheSocket() {
        let server = TetherFSServer(port: 0, backend: StubBackend(info: deviceInfoVector))
        #expect(server.start())
        defer { server.stop() }
        guard let client = TFSTestClient(port: server.boundPort) else {
            Issue.record("could not connect to the TetherFS server")
            return
        }
        defer { client.close() }
        let resp = client.request(TetherFSProtocol.encodeDeviceInfoRequest())
        #expect(resp?.header.type == .respDeviceInfo)
        let d = resp.flatMap { TetherFSProtocol.decodeDeviceInfoResponse($0.payload) }
        #expect(d?.status == .ok)
        #expect(d?.info == deviceInfoVector)
    }

    /// The pairing secret goes out only over the cable; a Wi-Fi connection is refused it but is
    /// otherwise served normally.
    @Test func linkInfoOnlyOverTheCable() {
        let server = TetherFSServer(port: 0, backend: StubBackend(info: deviceInfoVector))
        let info = TFSLinkInfo(flags: TFSLinkInfo.wirelessOn, port: 7201, secret: Array(repeating: 7, count: 32),
                               addresses: ["192.168.1.20", "172.20.10.1"])
        server.linkInfo = { info }
        #expect(server.start())
        #expect(server.startWireless(port: 0) { fd in TFSPlainChannel(fd) }) // stand-in for the encrypted channel
        defer { server.stop() }
        guard let wired = TFSTestClient(port: server.boundPort), let wireless = TFSTestClient(port: server.wirelessPort) else {
            Issue.record("could not connect")
            return
        }
        defer { wired.close(); wireless.close() }
        let a = wired.request(TetherFSProtocol.encodeLinkInfoRequest()).flatMap { TetherFSProtocol.decodeLinkInfoResponse($0.payload) }
        #expect(a?.status == .ok)
        #expect(a?.info == info)
        let b = wireless.request(TetherFSProtocol.encodeLinkInfoRequest()).flatMap { TetherFSProtocol.decodeLinkInfoResponse($0.payload) }
        #expect(b?.status == .accessDenied)
        #expect(b?.info.secret.isEmpty == true)
        let d = wireless.request(TetherFSProtocol.encodeDeviceInfoRequest()).flatMap { TetherFSProtocol.decodeDeviceInfoResponse($0.payload) }
        #expect(d?.info == deviceInfoVector)
    }

    @Test func stableNamesAreOrderIndependentAndCollisionFree() {
        let items = [(id: "A", base: "John Smith"), (id: "B", base: "John Smith"), (id: "C", base: "Jane Doe")]
        let m1 = StableNames.assign(items, ext: "vcf")
        let m2 = StableNames.assign(items.reversed(), ext: "vcf")
        #expect(m1 == m2)                                  // order-independent: same id -> same filename
        #expect(m1["C"] == "Jane Doe.vcf")                 // a unique base keeps the plain name
        #expect(m1["A"] != m1["B"])                        // colliding names get distinct, stable files
        #expect(Set(m1.values).count == 3)                 // all unique
        #expect(m1["A"]?.hasPrefix("John Smith (") == true && m1["A"]?.hasSuffix(").vcf") == true)
    }

    @Test func locationShortcutIsASymlinkLeaf() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tfs-loc-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = "/private/var/mobile/Library/Mobile Documents/com~apple~CloudDocs"
        let roots = [TFSVirtualNode(name: "Tether-Locations", isDir: true, handle: "loc")]
        let child: [String: [TFSVirtualNode]] = [
            "loc": [TFSVirtualNode(name: "com~apple~CloudDocs", isDir: true, isSymlink: true,
                                   symlinkTarget: target, handle: "F:cloud")],
        ]
        let router = TetherFSRouter(real: TetherFSDiskBackend(base: dir.path),
                                    virtual: MockVirtualSource(rootNodes: roots, childMap: child, leafBytes: [:]))
        // Enumerate emits it as a symlink with the real target.
        let e = router.enumerate("/Tether-Locations").1.first
        #expect(e?.isSymlink == true)
        #expect(e?.symlinkTarget == target)
        // The tree walk lists it but does not recurse into it (symlinks are leaves).
        var dirs: [String] = []
        _ = router.walkTree(root: "/Tether-Locations") { d, _, _ in dirs.append(d); return true }
        #expect(dirs == ["/Tether-Locations"])
    }
}

// MARK: Recursive tree walk (ReqEnumerateTree -> RespTreeChunk* -> RespTreeEnd)

@Suite struct TetherFSTreeTests {
    private func makeRealTree() -> URL {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("tfs-tree-\(UUID().uuidString)")
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        try? fm.createDirectory(at: root.appendingPathComponent("a"), withIntermediateDirectories: true)
        try? Data([0, 1, 2]).write(to: root.appendingPathComponent("a/inner.bin"))
        try? Data(Array(UInt8(0)...UInt8(4))).write(to: root.appendingPathComponent("f.txt"))
        try? fm.createSymbolicLink(atPath: root.appendingPathComponent("link").path, withDestinationPath: "a")
        return root
    }

    @Test func walkStreamsParentsBeforeChildrenAndSymlinksAsLeaves() {
        let root = makeRealTree()
        defer { try? FileManager.default.removeItem(at: root) }
        var chunks: [(dir: String, names: [String])] = []
        var link: TFSEntry?
        let complete = TetherFSDiskBackend(base: root.path).walkTree(root: "/") { dir, entries, _ in
            chunks.append((dir, entries.map(\.name)))
            if let l = entries.first(where: { $0.name == "link" }) { link = l }
            return true
        }
        #expect(complete)
        #expect(chunks.map(\.dir) == ["/", "/a"])            // parent streamed before child
        #expect(chunks.first?.names == ["a", "f.txt", "link"])
        #expect(chunks.last?.names == ["inner.bin"])
        #expect(link?.isSymlink == true)                     // symlink emitted as a leaf
        #expect(!chunks.map(\.dir).contains("/link"))        // and never recursed into
    }

    @Test func walkDescendsIntoVirtualSubtree() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tfs-treev-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let roots = [TFSVirtualNode(name: "Tether-Libraries", isDir: true, handle: "lib"),
                     TFSVirtualNode(name: "Tether-Locations", isDir: true, handle: "loc")]
        let child: [String: [TFSVirtualNode]] = [
            "lib": [TFSVirtualNode(name: "Photos", isDir: true, handle: "lp"),
                    TFSVirtualNode(name: "All contacts.vcf", isDir: false, size: 3, handle: "lv")],
            "lp": [TFSVirtualNode(name: "IMG.HEIC", isDir: false, size: 2, handle: "li")],
            "loc": [],
        ]
        let router = TetherFSRouter(real: TetherFSDiskBackend(base: dir.path),
                                    virtual: MockVirtualSource(rootNodes: roots, childMap: child, leafBytes: [:]))
        var dirs: [String] = []
        let complete = router.walkTree(root: "/Tether-Libraries") { d, _, _ in dirs.append(d); return true }
        #expect(complete)
        #expect(dirs == ["/Tether-Libraries", "/Tether-Libraries/Photos"])   // leaves (vcf, IMG) not recursed
    }

    @Test func streamsOverTheSocket() {
        let root = makeRealTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = TetherFSServer(port: 0, backend: TetherFSDiskBackend(base: root.path))
        #expect(server.start())
        defer { server.stop() }
        guard let client = TFSTestClient(port: server.boundPort) else {
            Issue.record("could not connect to the TetherFS server")
            return
        }
        defer { client.close() }

        #expect(client.writeRequest(TetherFSProtocol.encodeEnumerateTreeRequest(rootPath: "/")))
        var dirs: [String] = []
        var end: (status: TFSStatus, endFlags: UInt8)?
        while let frame = client.readFrame() {
            if frame.header.type == .respTreeChunk {
                dirs.append(TetherFSProtocol.decodeTreeChunk(frame.payload)!.dirPath)
            } else if frame.header.type == .respTreeEnd {
                end = TetherFSProtocol.decodeTreeEnd(frame.payload)
                break
            } else {
                Issue.record("unexpected frame type during tree stream")
                break
            }
        }
        #expect(dirs == ["/", "/a"])        // one chunk per directory, parents first
        #expect(end?.status == .ok)
        #expect(end?.endFlags == 0)         // whole small tree streamed, not partial
    }
}

// MARK: Write / edit, the inaccessible-file filter, icons, and iCloud mapping

@Suite struct TetherFSWriteTests {
    private func tempDir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("tfs-w-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    @Test func writeRoundTripOnAWritableBackend() {
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let b = TetherFSDiskBackend(base: root.path)

        #expect(b.create("/note.txt", directory: false) == .ok)
        #expect(b.create("/note.txt", directory: false) != .ok)   // O_EXCL: already exists
        let w = b.write("/note.txt", offset: 0, data: Array("hello world".utf8))
        #expect(w.0 == .ok && w.1 == 11)
        #expect(b.read("/note.txt", offset: 0, length: 100).1 == Array("hello world".utf8))
        #expect(b.write("/note.txt", offset: 6, data: Array("WORLD".utf8)).0 == .ok)   // overwrite at offset
        #expect(b.read("/note.txt", offset: 0, length: 100).1 == Array("hello WORLD".utf8))
        #expect(b.truncate("/note.txt", size: 5) == .ok)
        #expect(b.read("/note.txt", offset: 0, length: 100).1 == Array("hello".utf8))
        #expect(b.rename("/note.txt", to: "/renamed.txt") == .ok)
        #expect(b.stat("/note.txt").0 == .notFound)
        #expect(b.stat("/renamed.txt").1?.size == 5)
        #expect(b.create("/dir", directory: true) == .ok)
        #expect(b.stat("/dir").1?.isDir == true)
        #expect(b.delete("/renamed.txt") == .ok)
        #expect(b.stat("/renamed.txt").0 == .notFound)

        if geteuid() != 0 {   // root bypasses permission bits
            #expect(b.create("/ro.txt", directory: false) == .ok)
            #expect(b.setAttributes("/ro.txt", modified: 0, flags: TFSSetAttrFlags.makeReadOnly) == .ok)
            #expect(b.stat("/ro.txt").1?.readOnly == true)
            #expect(b.setAttributes("/ro.txt", modified: 0, flags: TFSSetAttrFlags.makeWritable) == .ok)
            #expect(b.stat("/ro.txt").1?.readOnly == false)
        }
    }

    @Test func writesRejectedOnAReadOnlyBackend() {
        let b = StubBackend(info: deviceInfoVector)   // uses the default (read-only) write impls
        #expect(b.create("/x", directory: false) == .accessDenied)
        #expect(b.write("/x", offset: 0, data: [1]).0 == .accessDenied)
        #expect(b.truncate("/x", size: 0) == .accessDenied)
        #expect(b.delete("/x") == .accessDenied)
        #expect(b.rename("/x", to: "/y") == .accessDenied)
        #expect(b.setAttributes("/x", modified: 0, flags: 0) == .accessDenied)
    }

    private func emptyVirtual() -> MockVirtualSource {
        MockVirtualSource(rootNodes: [TFSVirtualNode(name: "Tether-Libraries", isDir: true, handle: "lib"),
                                      TFSVirtualNode(name: "Tether-Locations", isDir: true, handle: "loc")],
                          childMap: ["lib": [], "loc": []], leafBytes: [:])
    }

    @Test func routerRejectsVirtualWritesButForwardsRealOnes() {
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let router = TetherFSRouter(real: TetherFSDiskBackend(base: root.path), virtual: emptyVirtual())
        #expect(router.create("/Tether-Libraries/x", directory: false) == .accessDenied)
        #expect(router.write("/Tether-Locations/x", offset: 0, data: [1]).0 == .accessDenied)
        #expect(router.delete("/Tether-Libraries/x") == .accessDenied)
        #expect(router.rename("/real.txt", to: "/Tether-Libraries/x") == .accessDenied)   // destination virtual
        #expect(router.create("/real.txt", directory: false) == .ok)                       // real forwarded
        let w = router.write("/real.txt", offset: 0, data: Array("hi".utf8))
        #expect(w.0 == .ok && w.1 == 2)
    }

    @Test func inaccessibleFilesAreExcludedButUsableAndEmptyDirsKept() {
        if geteuid() == 0 { return }   // root bypasses permission bits
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        func p(_ n: String) -> String { root.appendingPathComponent(n).path }
        try? Data("x".utf8).write(to: root.appendingPathComponent("locked"))
        _ = chmod(p("locked"), 0)            // neither readable nor writable
        try? Data("y".utf8).write(to: root.appendingPathComponent("writeonly"))
        _ = chmod(p("writeonly"), 0o200)     // writable only
        try? FileManager.default.createDirectory(atPath: p("emptydir"), withIntermediateDirectories: true)

        #expect(TFSFileMeta.servedEntry(realPath: p("locked"), name: "locked", appHidden: false) == nil)
        #expect(TFSFileMeta.servedEntry(realPath: p("writeonly"), name: "writeonly", appHidden: false) != nil)
        #expect(TFSFileMeta.servedEntry(realPath: p("emptydir"), name: "emptydir", appHidden: false)?.isDir == true)

        let names = TetherFSDiskBackend(base: root.path).enumerate("/").1.map(\.name)
        #expect(!names.contains("locked"))     // purely inaccessible file dropped
        #expect(names.contains("writeonly"))   // writable kept
        #expect(names.contains("emptydir"))    // empty dir kept
        _ = chmod(p("locked"), 0o600)          // restore so cleanup can remove it
    }

    @Test func diskBackendContainsPathTraversal() {
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let b = TetherFSDiskBackend(base: root.path)
        #expect(b.create("/inside.txt", directory: false) == .ok)
        // "/../.." can't escape base: it resolves within base, so these never touch the real /etc.
        #expect(b.stat("/../../../../etc/passwd").0 == .notFound)
        #expect(b.read("/../../../../etc/passwd", offset: 0, length: 16).0 == .notFound)
        #expect(b.stat("/../inside.txt").1?.size == 0)   // normalizes back to /inside.txt inside base
    }

    @Test func deleteAndRenameSemantics() {
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let b = TetherFSDiskBackend(base: root.path)
        _ = b.create("/d", directory: true)
        _ = b.create("/d/child.txt", directory: false)
        #expect(b.delete("/d") != .ok)            // non-empty dir can't be removed
        #expect(b.delete("/d/child.txt") == .ok)
        #expect(b.delete("/d") == .ok)            // now empty

        _ = b.create("/a.txt", directory: false)
        _ = b.write("/a.txt", offset: 0, data: Array("A".utf8))
        _ = b.create("/b.txt", directory: false)
        _ = b.write("/b.txt", offset: 0, data: Array("B".utf8))
        #expect(b.rename("/a.txt", to: "/b.txt") == .io)          // refuses to overwrite an existing dest
        #expect(b.read("/b.txt", offset: 0, length: 10).1 == Array("B".utf8))   // b.txt untouched
        #expect(b.rename("/a.txt", to: "/c.txt") == .ok)          // move to a free name is fine
        #expect(b.stat("/a.txt").0 == .notFound)
        #expect(b.stat("/c.txt").0 == .ok)
    }

    @Test func iconClassesForRealAndVirtualPaths() {
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let b = TetherFSDiskBackend(base: root.path)
        _ = b.create("/pic.jpg", directory: false)
        _ = b.create("/sub", directory: true)
        #expect(b.icon("/pic.jpg")?.icon == .image)
        #expect(b.icon("/sub")?.icon == .folder)

        let roots = [TFSVirtualNode(name: "Tether-Libraries", isDir: true, icon: .libraries, handle: "lib")]
        let child: [String: [TFSVirtualNode]] = ["lib": [TFSVirtualNode(name: "Photos", isDir: true, icon: .photos, handle: "lp")]]
        let router = TetherFSRouter(real: b, virtual: MockVirtualSource(rootNodes: roots, childMap: child, leafBytes: [:]))
        #expect(router.icon("/Tether-Libraries")?.icon == .libraries)
        #expect(router.icon("/Tether-Libraries/Photos")?.icon == .photos)
        #expect(router.icon("/pic.jpg")?.icon == .image)   // real path forwarded
    }
}

@Suite struct TetherFSCloudTests {
    @Test func cloudItemsMapToEntriesIncludingNotDownloaded() {
        let base = "/private/var/mobile/Library/Mobile Documents/com~apple~CloudDocs"
        let items = [CloudItem(name: "Downloads", isDir: true),
                     CloudItem(name: "Doc.pages", isDir: false, size: 1234, downloaded: false),
                     CloudItem(name: "Numbers", isDir: true, downloaded: true)]
        let es = CloudMap.entries(items, under: base)
        #expect(es.map(\.name) == ["Downloads", "Doc.pages", "Numbers"])
        #expect(es[0].isFolder == true)
        #expect(es[1].isFolder == false && es[1].size == 1234)
        #expect(es[1].note == "iCloud, not downloaded")   // not-yet-downloaded is shown and flagged
        #expect(es[2].note == nil)
        #expect(es[1].filePath == base + "/Doc.pages")      // files read through the real path
    }
}
