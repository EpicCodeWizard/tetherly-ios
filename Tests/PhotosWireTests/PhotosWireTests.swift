import Foundation
import XCTest
@testable import PhotosWire

final class PhotosWireTests: XCTestCase {
    func testFramesSplitAnywhere() throws {
        var all = PhotosWire.jsonFrame(["t": "thumb", "rid": 7])
        all.append(PhotosWire.frame(PhotosWire.data, Data([1, 2, 3])))
        var r = PhotosFrameReader()
        var got: [PhotosFrame] = []
        for b in all {
            r.push(Data([b]))
            while let f = try r.next() { got.append(f) }
        }
        XCTAssertEqual(got.count, 2)
        guard case .message(let m) = got[0], case .bytes(let d) = got[1] else { return XCTFail("order") }
        XCTAssertEqual(m["rid"] as? Int, 7)
        XCTAssertEqual(d, Data([1, 2, 3]))
    }

    func testOversizedFrameIsRefused() {
        var r = PhotosFrameReader()
        r.push(Data([PhotosWire.data, 0x7f, 0, 0, 0]))
        XCTAssertThrowsError(try r.next())
    }

    func testThumbSizesSnapAndCapOnBluetooth() {
        XCTAssertEqual(ThumbSize.snap(200, low: false), 256)
        XCTAssertEqual(ThumbSize.snap(4000, low: false), 1024)
        XCTAssertEqual(ThumbSize.snap(1024, low: true), 256)
    }

    func testQueueVisibleFirstNewestFirst() {
        var q = ThumbQueue<String>()
        q.push(1, "a", tier: .prefetch)
        q.push(2, "b", tier: .visible)
        q.push(3, "c", tier: .visible)
        XCTAssertEqual(q.cancel(2), "b")
        q.push(4, "d", tier: .visible)
        XCTAssertEqual(q.pop()?.item, "d")
        XCTAssertEqual(q.pop()?.item, "c")
        XCTAssertEqual(q.pop()?.item, "a")
        XCTAssertNil(q.pop())
    }
}
