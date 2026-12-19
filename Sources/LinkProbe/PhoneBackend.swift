import Foundation
import Network
import LinkProbeCore

/// The phone's ProbeBackend: both engines side by side (their ports don't overlap), so one run
/// covers the same-network and the different-network methods together.
final class PhoneBackend: ProbeBackend {
    let same = SameNetEngine()
    let diff = DiffNetEngine()
    private let lock = NSLock()
    private var measurers: [ObjectIdentifier: Measurer] = [:]
    /// Called before the engines bind their ports (the saved-link responder steps aside).
    var onBoot: (() -> Void)?

    init(log: @escaping (String) -> Void) {
        same.logLine = log
        diff.logLine = log
    }

    /// Each set's details go the moment that set is ready (same-network: the listeners, within
    /// milliseconds; cross-network: after STUN and port mapping), each WebRTC offer once gathered.
    func prepare(part: @escaping (JSONValue) -> Void, offer: @escaping (ProbeSet, String) -> Void) {
        onBoot?()
        same.onOffer = { offer(.same, $0) }
        diff.onOffer = { offer(.diff, $0) }
        same.boot { s in part(JSONValue.fromFoundation(["same": s]) ?? .object([:])) }
        diff.boot { d in part(JSONValue.fromFoundation(["diff": d]) ?? .object([:])) }
    }

    func rtcAnswer(set: ProbeSet, sdp: String) {
        if set == .same { same.setAnswer(sdp) } else { diff.setAnswer(sdp) }
    }

    func peerBlob(_ data: JSONValue) {
        func dict(_ v: JSONValue?) -> [String: Any]? { v?.foundationObject() as? [String: Any] }
        // the PC's token for this run opens data links at once, before its profile lands
        for v in [data["same"], data["diff"], data] { if let t = dict(v)?["token"] as? String, !t.isEmpty { LiveProbeTokens.add(t) } }
        if data["same"] != nil || data["diff"] != nil {
            if let s = dict(data["same"]) { same.setPeer(s) }
            if let d = dict(data["diff"]) { diff.setPeer(d) }
        } else if let flat = dict(data) {
            // one object for both sets: each engine reads the keys it knows
            same.setPeer(flat); diff.setPeer(flat)
        }
    }

    func run(id: Int, sets: [ProbeSet], secs: Int, emit: @escaping (ProbeResult) -> Void, done: @escaping () -> Void) {
        let g = DispatchGroup()
        same.emit = emit; diff.emit = emit
        if sets.contains(.same) { g.enter(); same.runAll(secs: secs) { g.leave() } }
        if sets.contains(.diff) { g.enter(); diff.runAll(secs: secs) { g.leave() } }
        g.notify(queue: .global()) { done() }
    }

    /// The engine a method name belongs to. webrtc and webrtcu exist in both sets: `set` decides,
    /// else "x-webrtc"/"x-webrtcu" mean the different-network ones, else the set where it worked.
    func resolve(_ method: String, _ set: ProbeSet?) -> (EngineBase, String)? {
        if let s = set { return s == .same ? (same, method) : (diff, method) }
        if method.hasPrefix("x-") { return (diff, String(method.dropFirst(2))) }
        let inSame = SameNetEngine.methods.contains(method), inDiff = DiffNetEngine.methods.contains(method)
        if inSame && inDiff {
            let sameOK = same.q.sync { same.winners[method] != nil || same.inb[method] != nil }
            let diffOK = diff.q.sync { diff.winners[method] != nil || diff.inb[method] != nil }
            return (!sameOK && diffOK) ? (diff, method) : (same, method)
        }
        if inSame { return (same, method) }
        if inDiff { return (diff, method) }
        return nil
    }

    func measure(method: String, set: ProbeSet?, secs: Int, done: @escaping (LinkMetrics) -> Void) {
        measure(method: method, set: set, secs: secs, round: nil, done: done)
    }

    func measure(method: String, set: ProbeSet?, secs: Int, round: Int?, done: @escaping (LinkMetrics) -> Void) {
        guard let (e, m) = resolve(method, set) else {
            done(LinkMetrics(method: method, set: set ?? .same, ok: false, detail: "unknown method", reliable: false, secs: Double(secs)))
            return
        }
        let target = e.q.sync { e.winners[m]?.target }
        var meas: Measurer!
        meas = Measurer(engine: e, method: m, secs: secs, target: target, round: round != nil) { [weak self] r in
            guard let self = self else { done(r); return }
            self.lock.lock(); self.measurers[ObjectIdentifier(meas)] = nil; self.lock.unlock()
            done(r)
        }
        lock.lock(); measurers[ObjectIdentifier(meas)] = meas; lock.unlock()
        meas.start()
    }

    func link(method: String, set: ProbeSet?, addr: String?, metrics: LinkMetrics?) -> (StoredLink?, String) {
        guard let (e, m) = resolve(method, set) else { return (nil, "unknown method \(method)") }
        return e.q.sync { () -> (StoredLink?, String) in
            let w = e.winners[m], inVia = e.inb[m]
            guard w != nil || inVia != nil else { return (nil, "\(method) did not work in this run") }
            let iface = ifaceOf(w?.via ?? "").isEmpty ? ifaceOf(inVia ?? "") : ifaceOf(w?.via ?? "")
            let chosenAddr = addr ?? w?.label ?? ""
            if let s = e as? SameNetEngine {
                let addrs = (s.peer?["ips4"] as? [[String: Any]] ?? []).compactMap { $0["a"] as? String }
                    + (s.peer?["ips6"] as? [[String: Any]] ?? []).compactMap { $0["a"] as? String }
                var ports = s.pPorts
                for (k, v) in SameNetEngine.ports where ports[k] == nil { ports[k] = Int(v) }
                return (StoredLink(method: m, set: .same, addr: chosenAddr, peerAddresses: addrs, peerPorts: ports,
                                   phonePorts: SameNetEngine.ports.mapValues { Int($0) }, pin: s.pin, phoneToken: s.token,
                                   peerToken: s.peer?["token"] as? String ?? "", peerHost: s.peer?["host"] as? String ?? "",
                                   interface: iface.isEmpty ? "\(s.wifiName) wifi" : iface,
                                   network: currentNetwork(interface: iface.isEmpty ? "\(s.wifiName) wifi" : iface),
                                   metrics: metrics), "")
            }
            let d = e as! DiffNetEngine
            let addrs = ["udp", "tcp", "quic"].flatMap { k in d.peerCands(k).map { "\(k) \($0.type) \($0.ip):\($0.port)" } }
            return (StoredLink(method: m, set: .diff, addr: chosenAddr, peerAddresses: addrs,
                               peerPorts: DiffNetEngine.ports.mapValues { Int($0) }, phonePorts: DiffNetEngine.ports.mapValues { Int($0) },
                               pin: d.pin, phoneToken: d.token, peerToken: d.peer?["token"] as? String ?? "",
                               peerHost: d.peer?["host"] as? String ?? "", interface: iface,
                               network: currentNetwork(interface: iface), metrics: metrics), "")
        }
    }

    func stop() {
        same.q.async { self.same.stop() }
        diff.q.async { self.diff.stop() }
    }
}

let ssidNote = "not read: the Wi-Fi name needs entitlement com.apple.developer.networking.wifi-info (not on a free account); the subnet identifies the network"

/// The network the phone is on now. `interface` is a tag like "en0 wifi" (empty = the Wi-Fi interface).
func currentNetwork(interface: String) -> NetworkIdentity {
    let parts = interface.split(separator: " ").map(String.init)
    let name = parts.first ?? "en0"
    let type = parts.count > 1 ? parts[1] : (name.hasPrefix("pdp_ip") ? "cellular" : "wifi")
    let ifs = interfaces()
    let v4 = ifs.first { $0.name == name && !$0.v6 } ?? ifs.first { $0.name == "en0" && !$0.v6 }
    let wifi4 = ifs.first { $0.name == "en0" && !$0.v6 }
    return NetworkIdentity(ssid: nil, ssidNote: ssidNote, interfaceType: type.isEmpty ? "none" : type, interfaceName: name,
                           localAddress: v4?.addr ?? "", subnet: wifi4.map { cidrSubnet($0.addr, $0.mask) } ?? "")
}

/// The PC tokens of the probe runs since launch (from each run's blob): a method that works is
/// brought up as a data link right away with its run's token, before the profile that carries it
/// is stored (over a busy Bluetooth link that takes seconds).
public enum LiveProbeTokens {
    private static let lock = NSLock()
    private static var tokens = Set<String>()

    static func add(_ t: String) {
        lock.lock(); tokens.insert(t); lock.unlock()
    }

    public static var all: Set<String> {
        lock.lock(); defer { lock.unlock() }
        return tokens
    }
}
