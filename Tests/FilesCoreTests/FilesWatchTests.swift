import Foundation
import Testing
@testable import FilesCore

// ReqWatch / RespWatch bytes, the same as tetherly's files-ios src/proto.rs watch_request_and_response.
@Suite struct FilesWatchTests {
    private func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

    @Test func requestBytesMatchTheHost() {
        let b = FilesProtocol.encodeWatchRequest(flags: TFSWatchWire.capPush, waitMs: 1000, paths: ["/a"])
        #expect(hex(b) == "5446533101000e000000000012000000" + "01000000e80300000100000002000000" + "2f61")
        let h = FilesProtocol.decodeHeader(Array(b.prefix(FilesProtocol.headerSize)))
        #expect(h?.type == .reqWatch)
        let r = FilesProtocol.decodeWatchRequest(Array(b.dropFirst(FilesProtocol.headerSize)))
        #expect(r?.flags == 1)
        #expect(r?.waitMs == 1000)
        #expect(r?.paths == ["/a"])
    }

    @Test func responseLayout() {
        let b = FilesProtocol.encodeWatchResponse(status: .ok, caps: TFSWatchWire.capPush, flags: 0,
                                                     changes: [(kind: TFSWatchWire.kindFolder, path: "/d")])
        #expect(hex(b) == "5446533101008a000000000017000000" + "000000000100000000000000010000000002000000" + "2f64")
    }

    @Test func rejectsTooManyPaths() {
        var w: [UInt8] = []
        for v in [UInt32(0), 0, UInt32(TFSWatchWire.maxPaths + 1)] {
            w += [UInt8(v & 0xff), UInt8(v >> 8 & 0xff), UInt8(v >> 16 & 0xff), UInt8(v >> 24)]
        }
        #expect(FilesProtocol.decodeWatchRequest(w) == nil)
    }
}
