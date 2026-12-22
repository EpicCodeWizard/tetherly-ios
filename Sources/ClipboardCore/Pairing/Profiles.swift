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
}
