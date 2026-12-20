import Foundation

/// The PC keeps one token, so profiles of the same PC usually differ only by address.
public struct PairingProfile: Sendable, Equatable, Codable, Identifiable {
    public var id: UUID
    public var name: String
    public var record: PairingRecord
    public init(id: UUID = UUID(), name: String, record: PairingRecord) {
        self.id = id; self.name = name; self.record = record
    }
}

public enum ProfilePick: Sendable, Equatable {
    /// Nothing answered (PC off, PC in wired mode, or no network). Keep the current profile.
    case none
    case one(UUID)
    /// Several answered: `chosen` is used until the user picks; `options` keeps the input order.
    case several(chosen: UUID, options: [UUID])
}

public enum ProfileList {
    /// Phones put their hotspot clients in 172.20.10.0/28.
    public static func isHotspotAddress(_ host: String) -> Bool { host.hasPrefix("172.20.10.") }

    public static func defaultName(for record: PairingRecord, existing: [PairingProfile]) -> String {
        let base = isHotspotAddress(record.host) ? "Hotspot" : "Wi-Fi"
        let taken = Set(existing.map(\.name))
        if !taken.contains(base) { return base }
        var n = 2
        while taken.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    /// Adds a pairing, or refreshes the profile with the same address and port (keeping its id and name).
    public static func upsert(_ record: PairingRecord, into list: [PairingProfile]) -> (list: [PairingProfile], id: UUID) {
        var out = list
        if let i = out.firstIndex(where: { $0.record.host.lowercased() == record.host.lowercased() && $0.record.port == record.port }) {
            out[i].record = record
            return (out, out[i].id)
        }
        let p = PairingProfile(name: defaultName(for: record, existing: list), record: record)
        out.append(p)
        return (out, p.id)
    }

    public static func cleanName(_ name: String, for profile: PairingProfile, in list: [PairingProfile]) -> String {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? defaultName(for: profile.record, existing: list.filter { $0.id != profile.id }) : String(t.prefix(40))
    }
}

public enum ProfileSelector {
    public static func pick(working: [UUID], current: UUID?) -> ProfilePick {
        switch working.count {
        case 0: return .none
        case 1: return .one(working[0])
        default:
            let chosen = current.flatMap { working.contains($0) ? $0 : nil } ?? working[0]
            return .several(chosen: chosen, options: working)
        }
    }

    /// Probes every profile at once. Returns the ids that answered, in the input order.
    public static func probeAll(_ profiles: [PairingProfile], timeout: Duration,
                                probe: @escaping @Sendable (PairingRecord, Duration) async -> Bool) async -> [UUID] {
        let ok = await withTaskGroup(of: (UUID, Bool).self) { group in
            for p in profiles {
                let record = p.record, id = p.id
                group.addTask { (id, await probe(record, timeout)) }
            }
            var set = Set<UUID>()
            for await (id, works) in group where works { set.insert(id) }
            return set
        }
        return profiles.map(\.id).filter(ok.contains)
    }
}
