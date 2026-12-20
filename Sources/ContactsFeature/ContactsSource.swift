import Contacts
import ContactsWire
import Foundation
import UIKit

enum ContactsError: Error {
    case denied
}

/// Reads the Contacts store and keeps the journal. List work runs on `listQueue` and thumbnail
/// work on `photoQueue`, so a slow thumbnail stream over Bluetooth never holds up a list change.
/// Both block their own queue (Contacts is synchronous) and wait for the channel's back pressure.
final class ContactsSource: @unchecked Sendable {
    static let shared = ContactsSource()

    let listQueue = DispatchQueue(label: "com.tetherly.dev.contacts.list", qos: .utility)
    let photoQueue = DispatchQueue(label: "com.tetherly.dev.contacts.photos", qos: .utility)
    private let store = CNContactStore()
    private let lock = NSLock()
    private var journal: ContactsJournal
    /// Notes need an entitlement free teams do not get; the first refused fetch turns them off.
    private var notesAllowed = true

    /// Records per `records` frame.
    private static let batch = 100
    /// The first frame of a full list: small, so the PC shows names at once.
    private static let firstBatch = 10
    /// Thumbnails above this are scaled down before sending (Bluetooth).
    private static let maxThumb = 16 * 1024

    private static var journalURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Contacts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("journal.json")
    }

    private init() {
        journal = (try? Data(contentsOf: Self.journalURL)).flatMap { try? JSONDecoder().decode(ContactsJournal.self, from: $0) }
            ?? ContactsJournal()
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return journal.fields.count
    }

    static var authorized: Bool {
        let s = CNContactStore.authorizationStatus(for: .contacts)
        if s == .authorized { return true }
        if #available(iOS 18.0, *), s == .limited { return true }
        return false
    }

    private func withJournal<T>(_ f: (inout ContactsJournal) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return f(&journal)
    }

    private func save() {
        let data = withJournal { try? JSONEncoder().encode($0) }
        try? data?.write(to: Self.journalURL, options: .atomic)
    }

    // MARK: sync, called on the kind's queue

    /// One list sync from `token`; returns the PC's token afterwards. `initial`: the PC just said
    /// hello, so begin and synced go out even when nothing changed.
    func syncList(from token: ContactsToken, initial: Bool, send: (Data) throws -> Void) throws -> ContactsToken {
        guard Self.authorized else { throw ContactsError.denied }
        let history = store.currentHistoryToken
        if withJournal({ $0.canDelta(token, photos: false) }) {
            if history == nil || history != withJournal({ $0.fieldsHistory }) {
                var digests: [String: UInt64] = [:]
                try scanFields { id, _, digest in digests[id] = digest }
                withJournal { j in
                    j.applyFields(digests)
                    j.fieldsHistory = history
                }
                save()
            }
            let (now, delta) = withJournal { ($0.token, $0.fieldsDelta(since: token.gen)) }
            if !initial && delta.upserts.isEmpty && delta.deletes.isEmpty { return now }
            try send(ContactsWire.json(ContactsWire.begin, ["e": now.epoch ?? "", "g": now.gen, "full": false, "n": delta.upserts.count]))
            for ids in chunks(delta.upserts, Self.batch) {
                var rows: [Data] = []
                try fetch(ids: ids, keys: listKeys()) { c in rows.append(record(c)) }
                if !rows.isEmpty { try send(packed(ContactsWire.records, array(rows))) }
            }
            for ids in chunks(delta.deletes, 1000) {
                try send(packed(ContactsWire.deleted, (try? JSONSerialization.data(withJSONObject: ids)) ?? Data("[]".utf8)))
            }
            try send(ContactsWire.json(ContactsWire.synced, now.json))
            return now
        }
        // everything, streamed while it is read
        let before = withJournal { $0.token }
        try send(ContactsWire.json(ContactsWire.begin, ["e": before.epoch ?? "", "g": before.gen, "full": true, "n": withJournal { $0.fields.count }]))
        var digests: [String: UInt64] = [:]
        var rows: [Data] = []
        var sent = false
        try scanFields { id, row, digest in
            digests[id] = digest
            rows.append(row)
            if rows.count >= (sent ? Self.batch : Self.firstBatch) {
                try send(packed(ContactsWire.records, array(rows)))
                rows.removeAll(keepingCapacity: true)
                sent = true
            }
        }
        if !rows.isEmpty { try send(packed(ContactsWire.records, array(rows))) }
        let now: ContactsToken = withJournal { j in
            j.applyFields(digests)
            j.fieldsHistory = history
            return j.token
        }
        save()
        try send(ContactsWire.json(ContactsWire.synced, now.json))
        return now
    }

    func syncPhotos(from token: ContactsToken, initial: Bool, send: (Data) throws -> Void) throws -> ContactsToken {
        guard Self.authorized else { throw ContactsError.denied }
        let history = store.currentHistoryToken
        if withJournal({ $0.canDelta(token, photos: true) }) {
            if history == nil || history != withJournal({ $0.photosHistory }) {
                var hashes: [String: UInt64] = [:]
                try scanPhotos { id, bytes in hashes[id] = ContactsWire.fnv64(bytes) }
                withJournal { j in
                    j.applyPhotos(hashes)
                    j.photosHistory = history
                }
                save()
            }
            let (now, delta) = withJournal { ($0.token, $0.photosDelta(since: token.gen)) }
            if !initial && delta.isEmpty { return now }
            try send(ContactsWire.json(ContactsWire.begin, ["e": now.epoch ?? "", "g": now.gen, "full": false, "n": delta.count]))
            let removed = delta.filter { $0.1 == 0 }.map(\.0)
            for id in removed { try send(photoFrame(id, 0, Data())) }
            let present = delta.filter { $0.1 != 0 }.map(\.0)
            for ids in chunks(present, 50) {
                try fetch(ids: ids, keys: photoKeys) { c in
                    if let d = c.thumbnailImageData {
                        try send(photoFrame(c.identifier, ContactsWire.fnv64(d), d))
                    }
                }
            }
            try send(ContactsWire.json(ContactsWire.synced, now.json))
            return now
        }
        let before = withJournal { $0.token }
        try send(ContactsWire.json(ContactsWire.begin, ["e": before.epoch ?? "", "g": before.gen, "full": true]))
        var hashes: [String: UInt64] = [:]
        try scanPhotos { id, bytes in
            let h = ContactsWire.fnv64(bytes)
            hashes[id] = h
            try send(photoFrame(id, h, bytes))
        }
        let now: ContactsToken = withJournal { j in
            j.applyPhotos(hashes)
            j.photosHistory = history
            return j.token
        }
        save()
        try send(ContactsWire.json(ContactsWire.synced, now.json))
        return now
    }

    // MARK: Contacts

    private func listKeys() -> [CNKeyDescriptor] {
        var k: [String] = [
            CNContactTypeKey, CNContactNamePrefixKey, CNContactGivenNameKey, CNContactMiddleNameKey,
            CNContactFamilyNameKey, CNContactNameSuffixKey, CNContactNicknameKey, CNContactOrganizationNameKey,
            CNContactDepartmentNameKey, CNContactJobTitleKey, CNContactPhoneNumbersKey, CNContactEmailAddressesKey,
            CNContactPostalAddressesKey, CNContactBirthdayKey, CNContactImageDataAvailableKey,
        ]
        if notesAllowed { k.append(CNContactNoteKey) }
        return k.map { $0 as NSString as CNKeyDescriptor }
    }

    private let photoKeys = [CNContactImageDataAvailableKey, CNContactThumbnailImageDataKey] as [CNKeyDescriptor]

    /// Every contact with the list keys: (id, record JSON, digest of it).
    private func scanFields(_ each: (String, Data, UInt64) throws -> Void) throws {
        try withNotesFallback {
            try enumerate(keys: listKeys()) { c in
                let row = record(c)
                try each(c.identifier, row, ContactsWire.fnv64(row))
            }
        }
    }

    /// Every contact that has a thumbnail.
    private func scanPhotos(_ each: (String, Data) throws -> Void) throws {
        try enumerate(keys: photoKeys) { c in
            if c.imageDataAvailable, let d = c.thumbnailImageData, !d.isEmpty {
                try each(c.identifier, d)
            }
        }
    }

    /// Retries once without notes when the store refuses the fetch with the note key.
    private func withNotesFallback(_ f: () throws -> Void) throws {
        do {
            try f()
        } catch where notesAllowed && Self.authorized {
            notesAllowed = false
            try f()
        }
    }

    private func enumerate(keys: [CNKeyDescriptor], _ each: (CNContact) throws -> Void) throws {
        let req = CNContactFetchRequest(keysToFetch: keys)
        var failure: Error?
        // the SDK does not mark the block non-escaping in every version
        try withoutActuallyEscaping(each) { each in
            try store.enumerateContacts(with: req) { c, stop in
                do { try each(c) } catch { failure = error; stop.pointee = true }
            }
        }
        if let failure { throw failure }
    }

    private func fetch(ids: [String], keys: [CNKeyDescriptor], _ each: (CNContact) throws -> Void) throws {
        let pred = CNContact.predicateForContacts(withIdentifiers: ids)
        let found: [CNContact]
        do {
            found = try store.unifiedContacts(matching: pred, keysToFetch: keys)
        } catch where notesAllowed && Self.authorized {
            notesAllowed = false
            let noNotes = keys.filter { !(($0 as? NSString)?.isEqual(to: CNContactNoteKey) ?? false) }
            found = try store.unifiedContacts(matching: pred, keysToFetch: noNotes)
        }
        for c in found { try each(c) }
    }

    /// Compact JSON with one-letter keys (contacts_ios::record::Record), sorted for a stable digest.
    private func record(_ c: CNContact) -> Data {
        var o: [String: Any] = ["i": c.identifier]
        func put(_ k: String, _ v: String) { if !v.isEmpty { o[k] = v } }
        if c.contactType == .organization { o["k"] = true }
        put("p", c.namePrefix); put("g", c.givenName); put("m", c.middleName); put("f", c.familyName)
        put("s", c.nameSuffix); put("n", c.nickname); put("o", c.organizationName)
        put("d", c.departmentName); put("j", c.jobTitle)
        let phones = c.phoneNumbers.map { [ContactsWire.cleanLabel($0.label), $0.value.stringValue] }
        if !phones.isEmpty { o["t"] = phones }
        let emails = c.emailAddresses.map { [ContactsWire.cleanLabel($0.label), $0.value as String] }
        if !emails.isEmpty { o["e"] = emails }
        let addrs = c.postalAddresses.map { lv -> [String] in
            let a = lv.value
            return [ContactsWire.cleanLabel(lv.label), a.street, a.city, a.state, a.postalCode, a.country]
        }
        if !addrs.isEmpty { o["a"] = addrs }
        if let b = c.birthday {
            put("b", ContactsWire.birthday(year: b.year, month: b.month, day: b.day))
        }
        if c.isKeyAvailable(CNContactNoteKey) { put("x", c.note) }
        if c.imageDataAvailable { o["im"] = true }
        return (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data()
    }

    // MARK: frames

    private func array(_ rows: [Data]) -> Data {
        var d = Data("[".utf8)
        for (n, r) in rows.enumerated() {
            if n > 0 { d.append(UInt8(ascii: ",")) }
            d.append(r)
        }
        d.append(UInt8(ascii: "]"))
        return d
    }

    /// Raw deflate when it is smaller (NSData's zlib is raw deflate, as the PC reads it).
    private func packed(_ type: UInt8, _ payload: Data) -> Data {
        if payload.count > 256, let z = try? (payload as NSData).compressed(using: .zlib) as Data, z.count < payload.count {
            return ContactsWire.frame(type, z, flags: ContactsWire.flagDeflate)
        }
        return ContactsWire.frame(type, payload)
    }

    private func photoFrame(_ id: String, _ hash: UInt64, _ bytes: Data) -> Data {
        ContactsWire.frame(ContactsWire.photo, ContactsWire.photoPayload(id: id, hash: hash, bytes: Self.shrink(bytes)))
    }

    /// Large thumbnails become a 160 pt JPEG; the hash stays the original's.
    private static func shrink(_ d: Data) -> Data {
        guard d.count > maxThumb, let img = UIImage(data: d) else { return d }
        let side: CGFloat = 160
        let scale = min(1, side / max(img.size.width, img.size.height))
        let size = CGSize(width: img.size.width * scale, height: img.size.height * scale)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        let out = UIGraphicsImageRenderer(size: size, format: fmt).jpegData(withCompressionQuality: 0.75) { _ in
            img.draw(in: CGRect(origin: .zero, size: size))
        }
        return out.count < d.count ? out : d
    }

    private func chunks(_ a: [String], _ n: Int) -> [[String]] {
        stride(from: 0, to: a.count, by: n).map { Array(a[$0..<min($0 + n, a.count)]) }
    }
}
