import ContactsWire
import XCTest

final class ContactsWireTests: XCTestCase {
    func testFrameRoundTrip() throws {
        var r = ContactsFrameReader()
        let f = ContactsWire.frame(ContactsWire.records, Data("[1]".utf8))
        r.push(f.prefix(4))
        XCTAssertNil(try r.next())
        r.push(f.dropFirst(4))
        let got = try XCTUnwrap(try r.next())
        XCTAssertEqual(got.type, ContactsWire.records)
        XCTAssertEqual(got.payload, Data("[1]".utf8))
        XCTAssertNil(try r.next())
    }

    func testSharedWithThePC() {
        // the same values as contacts_ios::wire on the PC
        XCTAssertEqual(ContactsWire.fnv64(Data()), 0xcbf2_9ce4_8422_2325)
        XCTAssertEqual(ContactsWire.fnv64(Data("a".utf8)), 0xaf63_dc4c_8601_ec8c)
        XCTAssertEqual(ContactsWire.cleanLabel("_$!<Mobile>!$_"), "Mobile")
        XCTAssertEqual(ContactsWire.cleanLabel("Boat"), "Boat")
        XCTAssertEqual(ContactsWire.birthday(year: nil, month: 3, day: 9), "--03-09")
        XCTAssertEqual(ContactsWire.birthday(year: 1990, month: 12, day: 1), "1990-12-01")
        let p = ContactsWire.photoPayload(id: "ab", hash: 1, bytes: Data([9]))
        XCTAssertEqual([UInt8](p), [0, 2, 97, 98, 0, 0, 0, 0, 0, 0, 0, 1, 9])
    }

    func testJournalDeltas() {
        var j = ContactsJournal(epoch: "E")
        XCTAssertFalse(j.canDelta(ContactsToken(epoch: "E", gen: 0), photos: false), "never scanned")
        j.applyFields(["a": 1, "b": 2])
        let t1 = j.token
        XCTAssertTrue(j.canDelta(t1, photos: false))
        XCTAssertFalse(j.applyFields(["a": 1, "b": 2]), "unchanged scan")
        XCTAssertEqual(j.token, t1)
        j.applyFields(["a": 1, "c": 3])
        let d = j.fieldsDelta(since: t1.gen)
        XCTAssertEqual(d.upserts, ["c"])
        XCTAssertEqual(d.deletes, ["b"])
        XCTAssertFalse(j.canDelta(ContactsToken(epoch: "other", gen: t1.gen), photos: false))

        j.applyPhotos(["a": 7])
        let p1 = j.token
        j.applyPhotos([:])
        XCTAssertEqual(j.photosDelta(since: p1.gen).map(\.0), ["a"])
        XCTAssertEqual(j.photosDelta(since: p1.gen).map(\.1), [0], "a removed picture is sent empty")
    }
}
