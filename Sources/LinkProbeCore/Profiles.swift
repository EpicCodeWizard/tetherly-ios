import Foundation

/// A connection profile on the phone: what the PC sent (`profile`, `profiles`) plus the phone's
/// own view of the link. The PC owns the list; the phone only stores it, so a reconnect on the
/// cable is the way to change anything.
public struct Profile: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var networkLabel: String
    /// "wifi", "wired", "hotspot", "unknown": the PC's word, display only
    public var networkKind: String
    /// the PC's stored link as received (tokens, ports, addresses; no private key); nil when no
    /// wireless method worked on that network
    public var pcLink: JSONValue?
    /// the phone's own link, in the form `revalidate` uses; nil until a probe or a derivation made one
    public var link: StoredLink?
    /// "auto" or "wired": the transport the PC prefers for this profile (nil: the global default)
    public var transport: String?
    /// Wi-Fi subnets the phone was on when it stored or used this profile ("192.168.1.0/24").
    /// The phone cannot read the SSID (no entitlement), so the subnet is how it recognises a network.
    public var subnets: [String]
    public var createdMs: Double
    public var updatedMs: Double
    public var lastUsedMs: Double

    public init(id: String, name: String, networkLabel: String = "", networkKind: String = "unknown", pcLink: JSONValue? = nil,
                link: StoredLink? = nil, transport: String? = nil, subnets: [String] = [], createdMs: Double = 0,
                updatedMs: Double = 0, lastUsedMs: Double = 0) {
        self.id = id; self.name = name; self.networkLabel = networkLabel; self.networkKind = networkKind
        self.pcLink = pcLink; self.link = link; self.transport = transport; self.subnets = subnets
        self.createdMs = createdMs; self.updatedMs = updatedMs; self.lastUsedMs = lastUsedMs
    }
}

public struct ProfileFile: Codable, Equatable, Sendable {
    public var version = 1
    public var active: String?
    public var profiles: [Profile] = []
    public init(active: String? = nil, profiles: [Profile] = []) { self.active = active; self.profiles = profiles }
}

extension StoredLink {
    /// The phone's link built from the PC's stored link (`StoredLink` of the Rust side, as JSON):
    /// the PC address and port, both tokens, the pin. Best effort: a probe on the phone gives a
    /// richer one (`peerHost`, every address). nil when the profile has no wireless method.
    public static func fromPC(_ pc: JSONValue, network: NetworkIdentity) -> StoredLink? {
        guard let name = pc["method"]?["name"]?.string, let setText = pc["method"]?["set"]?.string,
              let set = ProbeSet(rawValue: setText) else { return nil }
        var ports: [String: Int] = [:]
        for (k, v) in pc["ports"]?.object ?? [:] { if let n = v.int { ports[k] = n } }
        let key: String
        switch name {
        case "tfo": key = "tfo"
        case "tls", "https", "http", "ws", "wss": key = name
        case "quic", "quicdg", "quic-punch": key = "quic"
        default: key = name.hasPrefix("udp") || name.hasPrefix("quic") ? "udp" : "tcp"
        }
        let ip = pc["local_ip"]?.string ?? ""
        let port = ports[key] ?? ports[name]
        let addr: String
        if let p = port, !ip.isEmpty { addr = ip.contains(":") ? "[\(ip)]:\(p)" : "\(ip):\(p)" } else { addr = ip }
        var phonePorts: [String: Int] = [:]
        if pc["client"]?.string == "pc", let peer = pc["peer_addr"]?.string, let p = peer.split(separator: ":").last.flatMap({ Int($0) }) {
            phonePorts[key] = p
        }
        return StoredLink(method: name, set: set, addr: addr, peerAddresses: ip.isEmpty ? [] : [ip], peerPorts: ports,
                          phonePorts: phonePorts, pin: pc["cert_pin"]?.string ?? "", phoneToken: pc["phone_token"]?.string ?? "",
                          peerToken: pc["pc_token"]?.string ?? "", peerHost: "", interface: pc["iface"]?.string ?? "",
                          network: network, chosenAt: Date(timeIntervalSince1970: (pc["chosen_at_ms"]?.double ?? 0) / 1000))
    }
}

/// The order `revalidateBestProfile` tries profiles in, and which links make sense on the path
/// the phone has now.
public enum ProfileOrder {
    /// Matching network first (the phone's Wi-Fi subnet is one the profile was stored on), then
    /// the rest; each group most recently used first. Same-network links are skipped on
    /// cellular (there is no shared Wi-Fi), profiles with no link are skipped always.
    public static func candidates(_ profiles: [Profile], subnet: String?, onCellular: Bool) -> [Profile] {
        func usable(_ p: Profile) -> Bool {
            guard let set = p.link?.set ?? p.pcLink?["method"]?["set"]?.string.flatMap(ProbeSet.init(rawValue:)) else { return false }
            return !(onCellular && set == .same)
        }
        let all = profiles.filter(usable).sorted { $0.lastUsedMs > $1.lastUsedMs }
        guard let s = subnet, !s.isEmpty else { return all }
        return all.filter { $0.subnets.contains(s) } + all.filter { !$0.subnets.contains(s) }
    }
}

/// JSON file of the profiles (`Application Support/linkprobe-profiles.json` in the app), written
/// atomically; on iOS with file protection "until first user authentication" (the system default
/// for app files, stated so it stays that way) because it holds the link tokens.
public final class ProfileStore: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()

    public init(url: URL) { self.url = url }

    public static func appDefault() -> ProfileStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return ProfileStore(url: base.appendingPathComponent("linkprobe-profiles.json"))
    }

    public func load() -> ProfileFile {
        lock.lock(); defer { lock.unlock() }
        return read()
    }

    private func read() -> ProfileFile {
        guard let d = try? Data(contentsOf: url) else { return ProfileFile() }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode(ProfileFile.self, from: d)) ?? ProfileFile()
    }

    private func write(_ f: ProfileFile) throws {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var opts: Data.WritingOptions = [.atomic]
        #if os(iOS)
        opts.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try enc.encode(f).write(to: url, options: opts)
    }

    public var profiles: [Profile] { load().profiles }
    public var active: Profile? { let f = load(); return f.profiles.first { $0.id == f.active } }
    public func profile(id: String) -> Profile? { load().profiles.first { $0.id == id } }

    private static func merge(_ w: WireProfile, into old: Profile?, ownLink: StoredLink?, subnet: String?) -> Profile {
        var p = old ?? Profile(id: w.id, name: w.name)
        p.name = w.name
        p.networkLabel = w.network["label"]?.string ?? p.networkLabel
        p.networkKind = w.network["kind"]?.string ?? p.networkKind
        p.pcLink = w.link
        p.transport = w.transport
        p.createdMs = w.createdMs
        p.updatedMs = w.updatedMs
        p.lastUsedMs = max(w.lastUsedMs, p.lastUsedMs)
        if let s = subnet, !s.isEmpty, !p.subnets.contains(s) { p.subnets.append(s) }
        if w.link == nil {
            p.link = nil
        } else if let own = ownLink, own.method == w.link?["method"]?["name"]?.string {
            p.link = own                                  // the link the phone just stored from the same probe
        } else if var l = p.link, l.method == w.link?["method"]?["name"]?.string {
            // a reconnect: same method, the PC's new token
            if let t = w.link?["pc_token"]?.string { l.peerToken = t }
            p.link = l
        } else {
            p.link = StoredLink.fromPC(w.link ?? .null, network: NetworkIdentity(ssid: nil, ssidNote: "", interfaceType: "wifi",
                                       interfaceName: "en0", localAddress: "", subnet: subnet ?? ""))
        }
        return p
    }

    /// Stores one profile from the PC (replaces the one with the same id). `ownLink`: the link
    /// the phone itself just stored from the probe this profile came with. `subnet`: the Wi-Fi
    /// subnet the phone is on now (nil: unknown, e.g. on cellular).
    @discardableResult
    public func apply(_ w: WireProfile, ownLink: StoredLink? = nil, subnet: String? = nil) throws -> Profile {
        lock.lock(); defer { lock.unlock() }
        var f = read()
        let i = f.profiles.firstIndex { $0.id == w.id }
        let p = ProfileStore.merge(w, into: i.map { f.profiles[$0] }, ownLink: ownLink, subnet: subnet)
        if let i = i { f.profiles[i] = p } else { f.profiles.append(p) }
        if w.active || f.active == nil { f.active = p.id }
        try write(f)
        return p
    }

    /// The PC's list replaces the phone's (profiles the PC no longer has are dropped).
    @discardableResult
    public func replace(list: [WireProfile], active: String?, subnet: String? = nil) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        let old = read()
        let profiles = list.map { w in ProfileStore.merge(w, into: old.profiles.first { $0.id == w.id }, ownLink: nil, subnet: nil) }
        var f = ProfileFile(active: active, profiles: profiles)
        if f.active == nil || !profiles.contains(where: { $0.id == f.active }) { f.active = list.first { $0.active }?.id ?? profiles.first?.id }
        if let s = subnet, !s.isEmpty, let a = f.active, let i = f.profiles.firstIndex(where: { $0.id == a }), !f.profiles[i].subnets.contains(s) {
            f.profiles[i].subnets.append(s)
        }
        try write(f)
        return profiles.count
    }

    public func forget(id: String) throws {
        lock.lock(); defer { lock.unlock() }
        var f = read()
        f.profiles.removeAll { $0.id == id }
        if f.active == id { f.active = f.profiles.max { $0.lastUsedMs < $1.lastUsedMs }?.id }
        try write(f)
    }

    /// A link of this profile worked just now: counts as used, and the subnet is remembered.
    public func markUsed(id: String, subnet: String?, link: StoredLink? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        var f = read()
        guard let i = f.profiles.firstIndex(where: { $0.id == id }) else { return }
        f.profiles[i].lastUsedMs = (Date().timeIntervalSince1970 * 1000).rounded()
        if let s = subnet, !s.isEmpty, !f.profiles[i].subnets.contains(s) { f.profiles[i].subnets.append(s) }
        if let l = link { f.profiles[i].link = l }
        f.active = id
        try write(f)
    }

    public func clear() {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(at: url)
    }
}
