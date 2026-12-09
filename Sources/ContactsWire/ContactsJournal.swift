import Foundation

/// The phone's record of what it has sent, so a PC that comes back gets only the changes. Every
/// scan that finds a difference bumps `gen` once and stamps the changed contacts with it; a PC's
/// token `{epoch, gen}` then selects what is newer. A token from another epoch, or older than the
/// pruned tombstones (`horizon`), gets everything again.
public struct ContactsJournal: Codable, Equatable {
    public struct Entry: Codable, Equatable {
        /// Fields digest, or thumbnail hash (0: the thumbnail was removed).
        public var hash: UInt64
        public var gen: UInt64
    }

    public static let maxTombstones = 5000

    public private(set) var epoch: String
    public private(set) var gen: UInt64 = 0
    public private(set) var horizon: UInt64 = 0
    public private(set) var fields: [String: Entry] = [:]
    public private(set) var photos: [String: Entry] = [:]
    public private(set) var deleted: [String: UInt64] = [:]
    /// The store's history token at the last full scan of each kind; equal means nothing changed.
    public var fieldsHistory: Data?
    public var photosHistory: Data?
    public private(set) var fieldsScanned = false
    public private(set) var photosScanned = false

    public init(epoch: String = UUID().uuidString) {
        self.epoch = epoch
    }

    public var token: ContactsToken { ContactsToken(epoch: epoch, gen: gen) }

    /// The PC's token can be served with a delta.
    public func canDelta(_ t: ContactsToken, photos: Bool) -> Bool {
        (photos ? photosScanned : fieldsScanned) && t.epoch == epoch && t.gen >= horizon && t.gen <= gen
    }

    /// A whole scan: id to fields digest. Returns true when anything changed.
    @discardableResult
    public mutating func applyFields(_ scan: [String: UInt64]) -> Bool {
        let next = gen + 1
        var changed = false
        for (id, h) in scan where fields[id]?.hash != h {
            fields[id] = Entry(hash: h, gen: next)
            deleted[id] = nil
            changed = true
        }
        for id in fields.keys where scan[id] == nil {
            fields[id] = nil
            photos[id] = nil
            deleted[id] = next
            changed = true
        }
        fieldsScanned = true
        if changed {
            gen = next
            prune()
        }
        return changed
    }

    /// A whole scan of the contacts that have a thumbnail: id to hash.
    @discardableResult
    public mutating func applyPhotos(_ scan: [String: UInt64]) -> Bool {
        let next = gen + 1
        var changed = false
        for (id, h) in scan where photos[id]?.hash != h {
            photos[id] = Entry(hash: h, gen: next)
            changed = true
        }
        for (id, e) in photos where scan[id] == nil && e.hash != 0 {
            // a deleted contact needs no entry; a removed picture is sent as empty
            photos[id] = fields[id] == nil ? nil : Entry(hash: 0, gen: next)
            changed = true
        }
        photosScanned = true
        if changed { gen = next }
        return changed
    }

    public func fieldsDelta(since g: UInt64) -> (upserts: [String], deletes: [String]) {
        (fields.filter { $0.value.gen > g }.map(\.key).sorted(),
         deleted.filter { $0.value > g }.map(\.key).sorted())
    }

    /// (id, hash) newer than `g`; hash 0 means removed.
    public func photosDelta(since g: UInt64) -> [(String, UInt64)] {
        photos.filter { $0.value.gen > g }.map { ($0.key, $0.value.hash) }.sorted { $0.0 < $1.0 }
    }

    private mutating func prune() {
        guard deleted.count > Self.maxTombstones else { return }
        let drop = deleted.sorted { $0.value < $1.value }.prefix(deleted.count - Self.maxTombstones)
        for (id, g) in drop {
            deleted[id] = nil
            horizon = max(horizon, g)
        }
    }
}
