import Foundation

/// The link the PC chose, kept for later revalidation without the cable.
public struct StoredLink: Codable, Equatable, Sendable {
    public var version = 1
    public var method: String
    public var set: ProbeSet
    /// address the PC named in `choose` (or the one that worked when it named none), "ip:port"
    public var addr: String
    /// every PC address from its blob: same set "ips4"/"ips6" (a), diff set "type ip:port"
    public var peerAddresses: [String]
    /// PC ports by method key (same set: tcp, udp, tls, quic, ...; diff set: udp, tcp, quic)
    public var peerPorts: [String: Int]
    /// phone ports the PC can reach the phone on (same keys)
    public var phonePorts: [String: Int]
    /// SHA-256 of the PC's certificate (hex), for tls/https/wss/quic/quicdg/quic-punch; "" when none
    public var pin: String
    /// PING/PONG keys of the probe: the phone's and the PC's token from the blobs
    public var phoneToken: String
    public var peerToken: String
    public var peerHost: String
    /// interface that carried it on the phone, e.g. "en0 wifi" or "pdp_ip0 cellular"
    public var interface: String
    public var network: NetworkIdentity
    public var chosenAt: Date
    public var metrics: LinkMetrics?

    public init(method: String, set: ProbeSet, addr: String, peerAddresses: [String], peerPorts: [String: Int],
                phonePorts: [String: Int], pin: String, phoneToken: String, peerToken: String, peerHost: String,
                interface: String, network: NetworkIdentity, chosenAt: Date = Date(), metrics: LinkMetrics? = nil) {
        self.method = method; self.set = set; self.addr = addr; self.peerAddresses = peerAddresses
        self.peerPorts = peerPorts; self.phonePorts = phonePorts; self.pin = pin; self.phoneToken = phoneToken
        self.peerToken = peerToken; self.peerHost = peerHost; self.interface = interface; self.network = network
        self.chosenAt = chosenAt; self.metrics = metrics
    }
}

/// What network the phone was on when the link was chosen.
public struct NetworkIdentity: Codable, Equatable, Sendable {
    /// Wi-Fi name; nil without com.apple.developer.networking.wifi-info (see `ssidNote`)
    public var ssid: String?
    public var ssidNote: String
    /// "wifi", "cellular", "wired", "other", "none"
    public var interfaceType: String
    public var interfaceName: String
    public var localAddress: String
    /// IPv4 subnet of the Wi-Fi interface, "192.168.1.0/24"; "" when not on Wi-Fi
    public var subnet: String

    public init(ssid: String?, ssidNote: String, interfaceType: String, interfaceName: String, localAddress: String, subnet: String) {
        self.ssid = ssid; self.ssidNote = ssidNote; self.interfaceType = interfaceType
        self.interfaceName = interfaceName; self.localAddress = localAddress; self.subnet = subnet
    }

    /// Same network for a same-set link: the SSID matches when both are known, else the subnet.
    public func sameNetwork(as other: NetworkIdentity) -> Bool {
        if let a = ssid, let b = other.ssid { return a == b }
        return !subnet.isEmpty && subnet == other.subnet
    }
}

/// IPv4 subnet in CIDR form from an address and a dotted mask ("" if either is invalid).
public func cidrSubnet(_ ip: String, _ mask: String) -> String {
    func parts(_ s: String) -> [UInt32]? {
        let p = s.split(separator: ".").compactMap { UInt32($0) }
        return p.count == 4 && p.allSatisfy { $0 < 256 } ? p : nil
    }
    guard let a = parts(ip), let m = parts(mask) else { return "" }
    let av = a.reduce(0) { $0 << 8 | $1 }, mv = m.reduce(0) { $0 << 8 | $1 }
    let net = av & mv
    let bits = mv.nonzeroBitCount
    return "\(net >> 24).\(net >> 16 & 255).\(net >> 8 & 255).\(net & 255)/\(bits)"
}

/// JSON file store for the chosen link (Application Support/linkprobe-link.json in the app).
public final class LinkStore: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()

    public init(url: URL) { self.url = url }

    public static func appDefault() -> LinkStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return LinkStore(url: base.appendingPathComponent("linkprobe-link.json"))
    }

    public func load() -> StoredLink? {
        lock.lock(); defer { lock.unlock() }
        guard let d = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(StoredLink.self, from: d)
    }

    public func save(_ link: StoredLink) throws {
        lock.lock(); defer { lock.unlock() }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try enc.encode(link).write(to: url, options: .atomic)
    }

    public func clear() {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(at: url)
    }
}
