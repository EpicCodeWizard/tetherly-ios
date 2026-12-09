import Foundation
import TetherlyKit
import Network
import SwiftUI

// Wireless speed test: ten ways to move data between phone and PC with no cable, on the
// same network and across networks. The PC side is netbench.

private enum BenchPort {
    static let control: UInt16 = 47100, tcp: UInt16 = 47101, udp: UInt16 = 47102, quic: UInt16 = 47103
    static let http: UInt16 = 47104, beacon: UInt16 = 47110
    static let alpn = "tetherbench"
    static let service = "_tetherbench._tcp"
}

struct BenchError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Resumes a continuation exactly once (callbacks can race a timeout).
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ f: () -> Void) {
        lock.lock()
        if done { lock.unlock(); return }
        done = true
        lock.unlock()
        f()
    }
}

private func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
private func le32(_ v: UInt32) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)] }

private final class Link: @unchecked Sendable {
    let c: NWConnection
    let q: DispatchQueue
    private var buffer = Data()

    init(_ endpoint: NWEndpoint, _ params: NWParameters, label: String) {
        c = NWConnection(to: endpoint, using: params)
        q = DispatchQueue(label: "bench.\(label)")
    }

    init(connection: NWConnection, label: String) {
        c = connection
        q = DispatchQueue(label: "bench.\(label)")
    }

    func open(timeout: Double = 8) async throws {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            let once = Once()
            c.stateUpdateHandler = { st in
                switch st {
                case .ready: once.run { k.resume() }
                case .failed(let e): once.run { k.resume(throwing: e) }
                case .cancelled: once.run { k.resume(throwing: BenchError(message: "cancelled")) }
                default: break
                }
            }
            c.start(queue: q)
            q.asyncAfter(deadline: .now() + timeout) { [c] in
                once.run {
                    c.cancel()
                    k.resume(throwing: BenchError(message: "could not connect (timed out)"))
                }
            }
        }
    }

    func send(_ d: Data) async throws {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            c.send(content: d, completion: .contentProcessed { e in
                if let e { k.resume(throwing: e) } else { k.resume() }
            })
        }
    }

    func sendEnd() async throws {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { e in
                if let e { k.resume(throwing: e) } else { k.resume() }
            })
        }
    }

    func receive(max: Int = 1 << 20) async throws -> Data? {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Data?, Error>) in
            c.receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, complete, e in
                if let data, !data.isEmpty { k.resume(returning: data) }
                else if complete { k.resume(returning: nil) }
                else if case .posix(let code)? = e, code == .ENODATA || code == .ECONNRESET { k.resume(returning: nil) }
                else if let e { k.resume(throwing: e) }
                else { k.resume(returning: Data()) }
            }
        }
    }

    func readLine() async throws -> String {
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...nl)
                return line
            }
            guard let d = try await receive(max: 65536) else { throw BenchError(message: "the PC closed the connection") }
            buffer.append(d)
        }
    }

    func command(_ line: String, timeout: Double = 20) async throws -> String {
        let watchdog = DispatchWorkItem { [c] in c.cancel() }
        q.asyncAfter(deadline: .now() + timeout, execute: watchdog)
        defer { watchdog.cancel() }
        try await send(Data((line + "\n").utf8))
        return try await readLine()
    }

    /// nil after `timeout` seconds of silence.
    func receiveDatagram(timeout: Double) async -> Data? {
        await withCheckedContinuation { (k: CheckedContinuation<Data?, Never>) in
            let once = Once()
            c.receiveMessage { data, _, _, _ in once.run { k.resume(returning: data) } }
            q.asyncAfter(deadline: .now() + timeout) { once.run { k.resume(returning: nil) } }
        }
    }

    func close() { c.cancel() }
}


enum BenchGroup: String, Sendable { case same = "Protocols, over the PC's Mobile hotspot", different = "Ways to link without a cable" }

struct BenchTest: Identifiable, Sendable {
    let id: String
    let group: BenchGroup
    let name: String
}

struct BenchResult: Identifiable, Sendable {
    var id: String { test.id }
    let test: BenchTest
    var up: Double?        // MB/s, phone to PC
    var down: Double?      // MB/s, PC to phone
    var latencyMs: Double? // median round trip
    var note: String = ""
    var score: Double? {   // average of both directions
        guard let up, let down else { return up ?? down }
        return (up + down) / 2
    }
}

struct BenchPrompt: Identifiable, Sendable {
    let id = UUID()
    let title: String
    let steps: [String]
}

enum PromptAnswer: Sendable { case go, skip, stop }

private enum Tests {
    // protocols, on the PC's Mobile hotspot: this Wi-Fi isolates devices
    static let tcp = BenchTest(id: "p1", group: .same, name: "TCP, 4 streams")
    static let quic = BenchTest(id: "p2", group: .same, name: "QUIC, 4 streams")
    static let udp = BenchTest(id: "p3", group: .same, name: "UDP datagrams")
    static let http = BenchTest(id: "p4", group: .same, name: "HTTP upload and download")
    static let rudp = BenchTest(id: "p6", group: .same, name: "Reliable UDP (our own resending, no bytes lost)")
    static let webrtc = BenchTest(id: "p5", group: .same, name: "WebRTC data channel")
    // links, each with TCP 4 streams (hole punching uses UDP: no TCP path)
    static let holePunch = BenchTest(id: "l0", group: .different, name: "NAT hole punching over this Wi-Fi (how WebRTC connects)")
    static let mobileHotspot = BenchTest(id: "l1", group: .different, name: "Windows Mobile hotspot, phone joins")
    static let wifiDirect = BenchTest(id: "l2", group: .different, name: "Network hosted by the PC (Wi-Fi Direct), phone joins")
    static let hotspotWifi = BenchTest(id: "l3", group: .different, name: "Phone's Personal Hotspot over Wi-Fi, PC joins")
    static let hotspotBluetooth = BenchTest(id: "l4", group: .different, name: "Phone's Personal Hotspot over Bluetooth, PC joins")
    static let notHere = [
        BenchTest(id: "x1", group: .different, name: "Same Wi-Fi as the PC"),
        BenchTest(id: "x2", group: .different, name: "Internet, phone on cellular"),
    ]
}


final class SpeedTestRunner: @unchecked Sendable {
    var onStatus: (@Sendable (String) -> Void)?
    var onResult: (@Sendable (BenchResult) -> Void)?
    var ask: (@Sendable (BenchPrompt) async -> PromptAnswer)?

    private let seconds = 4.0
    private var host: NWEndpoint.Host = "127.0.0.1"
    private var control: Link?
    private var cellularOnly = false
    private var lines: [String] = []
    private var lastPCAddress: NWEndpoint.Host?
    private var tcpRate: Double = 20 // MB/s, sizes the HTTP test
    private var stopped = false

    private func status(_ s: String) { onStatus?(s) }
    private func publish(_ r: BenchResult) {
        var l = "\(r.test.group.rawValue), \(r.test.name): "
        if let up = r.up { l += String(format: "up %.1f MB/s ", up) }
        if let down = r.down { l += String(format: "down %.1f MB/s ", down) }
        if let lat = r.latencyMs { l += String(format: "latency %.1f ms ", lat) }
        if !r.note.isEmpty { l += "(\(r.note))" }
        lines.append(l)
        onResult?(r)
    }

    private func prompt(_ title: String, _ steps: [String]) async -> PromptAnswer {
        guard let ask else { return .go }
        let a = await ask(BenchPrompt(title: title, steps: steps))
        if a == .stop { stopped = true }
        return a
    }


    private func tcpParams() -> NWParameters {
        let t = NWProtocolTCP.Options()
        t.noDelay = true
        let p = NWParameters(tls: nil, tcp: t)
        if cellularOnly { p.requiredInterfaceType = .cellular }
        return p
    }

    private func udpParams() -> NWParameters {
        let p = NWParameters.udp
        if cellularOnly { p.requiredInterfaceType = .cellular }
        return p
    }

    private func quicParams() -> NWParameters {
        let o = NWProtocolQUIC.Options(alpn: [BenchPort.alpn])
        o.idleTimeout = 30_000
        // throwaway self-signed cert on the PC: accept it (test data only)
        sec_protocol_options_set_verify_block(o.securityProtocolOptions, { _, _, done in done(true) },
                                              DispatchQueue(label: "bench.verify"))
        let p = NWParameters(quic: o)
        if cellularOnly { p.requiredInterfaceType = .cellular }
        return p
    }

    private func endpoint(_ port: UInt16) -> NWEndpoint { .hostPort(host: host, port: NWEndpoint.Port(rawValue: port)!) }


    func run(typedHost: String, phone: String, phoneName: String) async -> String {
        lines = ["Wireless speed test, \(Date().formatted())", "Phone: \(phone)"]
        var results: [BenchResult] = []
        let record: (BenchResult) -> Void = { r in results.append(r); self.publish(r) }
        let skipped: (BenchTest, String) -> Void = { t, why in record(BenchResult(test: t, note: why)) }
        let typed = typedHost.trimmingCharacters(in: .whitespaces)
        let pcNet: [NWEndpoint.Host] = ["192.168.137.1"] // the PC on networks it hosts

        // 0. hole punching, on the Wi-Fi that keeps devices apart
        var punch: BenchResult?
        if await prompt("NAT hole punching over this Wi-Fi", [
            "Keep this phone and the PC on your normal Wi-Fi (the one that keeps devices apart). Do not join the PC's hotspot yet.",
            "Keep the USB cable plugged in: it only carries the two setup messages. The test data goes over Wi-Fi.",
            "netbench must be running on the PC.",
        ]) == .go {
            punch = await runHolePunch(record: record)
        } else if !stopped {
            skipped(Tests.holePunch, "skipped")
        }

        // 1. the PC's Mobile hotspot: every protocol
        if await prompt("Join the PC's Mobile hotspot", [
            "The PC is hosting a Wi-Fi network (Windows Mobile hotspot). Its name and password are on the PC.",
            "On this phone, open Settings > Wi-Fi and join it.",
            "Come back here and tap Continue.",
        ]) == .go, await connect(phoneName: phoneName, typed: typed, candidates: pcNet) {
            await runStreamTest(Tests.tcp, quic: false, record: record)
            if let tcp = results.last, tcp.test.id == Tests.tcp.id {
                var link = tcp
                link = BenchResult(test: Tests.mobileHotspot, up: tcp.up, down: tcp.down, latencyMs: tcp.latencyMs, note: tcp.note)
                record(link)
            }
            await runStreamTest(Tests.quic, quic: true, record: record)
            await runUDP(record: record)
            await runReliableUDP(record: record)
            await runHTTP(record: record)
            skipped(Tests.webrtc, "not run: needs Google's WebRTC library in the app, which is waiting for approval")
        } else {
            for t in [Tests.tcp, Tests.quic, Tests.udp, Tests.http, Tests.webrtc, Tests.mobileHotspot] where !stopped {
                skipped(t, stopped ? "stopped" : "skipped or could not reach the PC")
            }
        }

        // 2. a network the PC hosts with Wi-Fi Direct
        if !stopped {
            var wfd: (String, String)?
            var alive = false
            if let c = control { alive = (try? await c.command("PING 0")) != nil }
            if !alive { _ = await connect(phoneName: phoneName, typed: typed, candidates: pcNet, quiet: true) }
            if let r = try? await control?.command("SWITCHTOHOSTAP") {
                let p = r.split(separator: " ").map(String.init)
                if p.count == 3, p[1] != "none" { wfd = (p[1], p[2]) }
            }
            if let (ssid, pass) = wfd {
                if await prompt("Join the PC's Wi-Fi Direct network", [
                    "The PC turned off Mobile hotspot and is starting its own network \"\(ssid)\" (Wi-Fi Direct).",
                    "On this phone, open Settings > Wi-Fi and join \"\(ssid)\" with password \(pass).",
                    "If it does not appear within a minute, this PC's Wi-Fi adapter cannot host one: tap Skip.",
                ]) == .go, await connect(phoneName: phoneName, typed: "", candidates: pcNet) {
                    await runStreamTest(Tests.wifiDirect, quic: false, record: record)
                    _ = try? await control?.send(Data("HOSTAPSTOP\n".utf8))  // no reply: the network goes away
                    control?.close()
                    control = nil
                } else {
                    skipped(Tests.wifiDirect, stopped ? "stopped" : "skipped or could not reach the PC")
                }
            } else {
                skipped(Tests.wifiDirect, "could not reach the PC to start it")
            }
        }

        // 3 and 4. the phone's Personal Hotspot (needs a cellular plan on most carriers)
        if !stopped {
            if await prompt("Personal Hotspot over Wi-Fi (optional)", [
                "This needs Personal Hotspot, which most carriers only allow with a working plan. If Settings has no Personal Hotspot, or it is greyed out, tap Skip.",
                "Otherwise turn on Settings > Personal Hotspot > Allow Others to Join, with Maximize Compatibility off.",
                "On the PC, join this phone's hotspot from the Wi-Fi menu, then tap Continue.",
            ]) == .go, await connect(phoneName: phoneName, typed: "", candidates: [], useBeacon: true) {
                await runStreamTest(Tests.hotspotWifi, quic: false, record: record)
            } else {
                skipped(Tests.hotspotWifi, stopped ? "stopped" : "skipped (Personal Hotspot unavailable or not joined)")
            }
        }
        if !stopped {
            if await prompt("Personal Hotspot over Bluetooth (optional)", [
                "Also needs Personal Hotspot; tap Skip if it is unavailable.",
                "On the PC, leave the hotspot's Wi-Fi, pair with this phone over Bluetooth, then in Control Panel > Devices and Printers right-click this iPhone > Connect using > Access point.",
                "Tap Continue once connected.",
            ]) == .go, await connect(phoneName: phoneName, typed: "", candidates: [], useBeacon: true) {
                await runStreamTest(Tests.hotspotBluetooth, quic: false, seconds: 3, record: record)
            } else {
                skipped(Tests.hotspotBluetooth, stopped ? "stopped" : "skipped (Personal Hotspot unavailable or not joined)")
            }
        }
        for t in Tests.notHere {
            skipped(t, t.id == "x1" ? "not possible here: this Wi-Fi keeps devices from reaching each other"
                                    : "not possible here: no cellular service")
        }

        lines.append("")
        let measured = results.filter { $0.score != nil }
        func best(_ rs: [BenchResult]) -> String {
            guard let b = rs.max(by: { ($0.score ?? 0) < ($1.score ?? 0) }) else { return "none measured" }
            return String(format: "%@ (%.1f MB/s average of both directions)", b.test.name, b.score ?? 0)
        }
        // UDP has no resending: listed, not counted as the fastest way to move files
        let reliable = measured.filter { $0.test.id != Tests.udp.id && $0.test.id != Tests.holePunch.id }
        let summary = [
            "Fastest protocol: " + best(reliable.filter { $0.test.group == .same }),
            "Fastest link: " + best(reliable.filter { $0.test.group == .different }),
            "Fastest overall: " + best(reliable),
            "Hole punching: " + (punch.flatMap { p in p.score.map { String(format: "works, %.1f MB/s of raw UDP", $0) } }
                                 ?? (punch?.note.isEmpty == false ? "did not work (\(punch!.note))" : "not run")),
        ]
        lines += summary
        let report = lines.joined(separator: "\n")
        var reachable = control != nil
        if !reachable {
            reachable = await connect(phoneName: phoneName, typed: typed, candidates: pcNet, quiet: true)
        }
        if reachable {
            _ = try? await control?.command("REPORT\n" + report + "\nEND")
        }
        control?.close()
        status(summary.joined(separator: "\n"))
        return report
    }


    private func runHolePunch(record: (BenchResult) -> Void) async -> BenchResult {
        var r = BenchResult(test: Tests.holePunch)
        defer { record(r) }
        status("Hole punching: waiting for the PC over the cable")
        guard let conn = await HolePunch.waitForPC(timeout: 25) else {
            r.note = "the PC did not connect over the cable (is netbench running and the cable plugged in?)"
            return r
        }
        let sig = Link(connection: conn, label: "signal")
        guard (try? await sig.open(timeout: 5)) != nil else { r.note = "the cable link failed"; return r }
        defer { sig.close() }
        guard let sock = PunchSocket() else { r.note = "could not open a UDP socket"; return r }
        status("Hole punching: asking a STUN server for the public address")
        let mapped = await Task.detached { HolePunch.stun(sock) }.value
        let second = await Task.detached { HolePunch.stun(sock, secondServer: true) }.value
        let symmetric = mapped != nil && second != nil && mapped!.1 != second!.1
        let pcLine = (try? await sig.readLine()) ?? ""
        guard let (pubIP, pubPort) = mapped else {
            try? await sig.send(Data("CAND none no STUN answer\n".utf8))
            r.note = "no STUN server answered the phone (UDP to the internet may be blocked)"
            return r
        }
        try? await sig.send(Data("CAND \(pubIP) \(pubPort) \(HolePunch.lanAddress()) \(sock.localPort)\n".utf8))
        let pc = pcLine.split(separator: " ").map(String.init)
        guard pc.count >= 5, pc[1] != "none", let pcPub = UInt16(pc[2]), let pcLan = UInt16(pc[4]) else {
            r.note = "the PC got no public address: \(pcLine)"
            return r
        }
        let sameNAT = pubIP == pc[1]
        lines.append("Hole punching: phone \(pubIP):\(pubPort), PC \(pc[1]):\(pc[2]) (LAN \(pc[3]):\(pc[4]))"
                     + (sameNAT ? ", same public address" : ""))
        status("Hole punching: both sides sending to open a path")
        let targets: [(String, UInt16)] = [(pc[1], pcPub), (pc[3], pcLan)]
        let peer: (String, UInt16)? = await Task.detached {
            let start = now()
            while now() - start < 8 {
                for t in targets { sock.send([UInt8(ascii: "h")], to: t.0, port: t.1) }
                if let (m, ip, port) = sock.receive(timeout: 0.05), let f = m.first,
                   f == UInt8(ascii: "h") || f == UInt8(ascii: "H") {
                    for _ in 0..<5 { sock.send([UInt8(ascii: "H")], to: ip, port: port) }
                    return (ip, port)
                }
            }
            return nil
        }.value
        let pcSaid = (try? await sig.readLine()) ?? ""
        guard let peer else {
            r.note = symmetric
                ? "no path: this network's NAT gives a new public port for every destination (symmetric NAT, port \(mapped!.1) vs \(second!.1)); hole punching cannot work here without a relay"
                : sameNAT
                ? "no path: both share one public address and the router does not loop traffic back (no hairpinning)"
                : "no path opened (\(pcSaid))"
            _ = try? await sig.send(Data("BYE\n".utf8))
            return r
        }
        r.note = peer.0 == pc[3] ? "path opened directly on the Wi-Fi" : "path opened through \(peer.0) (through the router)"

        status("Hole punching: latency")
        let rtts: [Double] = await Task.detached {
            var out: [Double] = []
            for i in 0..<20 {
                let t = now()
                sock.send([UInt8(ascii: "p")] + le32(UInt32(i)), to: peer.0, port: peer.1)
                let until = now() + 1
                while now() < until {
                    if let (m, _, _) = sock.receive(timeout: until - now()), m.first == UInt8(ascii: "P") {
                        out.append(now() - t)
                        break
                    }
                }
            }
            return out
        }.value
        r.latencyMs = median(rtts)

        status("Hole punching: phone to PC")
        let sent: Double = await Task.detached {
            let pkt = [UInt8(ascii: "u")] + [UInt8](repeating: 0, count: 1399)
            var n = 0.0
            let end = now() + self.seconds
            while now() < end { if sock.send(pkt, to: peer.0, port: peer.1) { n += 1 } }
            return n
        }.value
        if let up = try? await sig.command("UPSTAT") {
            let v = up.split(separator: " ").dropFirst().compactMap { Double($0) }
            if v.count == 3 {
                r.up = mb(v[0], v[1] / 1e6)
                r.note += String(format: ", %.1f%% lost going up", sent > 0 ? max(0, 1 - v[2] / sent) * 100 : 0)
            }
        }

        status("Hole punching: PC to phone")
        try? await sig.send(Data("DOWN \(Int(seconds * 1000))\n".utf8))
        let got: (Double, Double, Double) = await Task.detached {
            var bytes = 0.0, packets = 0.0, first = 0.0, last = 0.0
            let hardStop = now() + self.seconds + 6
            while now() < hardStop {
                guard let (m, _, _) = sock.receive(timeout: first == 0 ? 3 : 1.5, max: 2048) else { break }
                guard m.first == UInt8(ascii: "d") else { continue }
                let t = now()
                if first == 0 { first = t }
                last = t
                bytes += Double(m.count)
                packets += 1
            }
            return (bytes, packets, last - first)
        }.value
        if let done = try? await sig.readLine(), let pcSent = Double(done.split(separator: " ").last ?? "") {
            r.down = mb(got.0, got.2)
            r.note += String(format: ", %.1f%% lost coming down", pcSent > 0 ? max(0, 1 - got.1 / pcSent) * 100 : 0)
        }
        _ = try? await sig.send(Data("BYE\n".utf8))
        return r
    }


    /// Typed address, given addresses, hotspot beacon and Bonjour; whichever answers first.
    private func connect(phoneName: String, typed: String, candidates: [NWEndpoint.Host], token: String = "-",
                         useBeacon: Bool = false, quiet: Bool = false) async -> Bool {
        control?.close()
        control = nil
        if !quiet { status("Looking for the PC") }
        var targets: [NWEndpoint] = candidates.map { .hostPort(host: $0, port: NWEndpoint.Port(rawValue: BenchPort.control)!) }
        if !typed.isEmpty { targets.insert(.hostPort(host: NWEndpoint.Host(typed), port: NWEndpoint.Port(rawValue: BenchPort.control)!), at: 0) }
        let deadline = now() + 25
        var tryBonjour = !cellularOnly
        while now() < deadline && !stopped {
            for t in targets {
                if let l = await tryControl(t, timeout: 3) { return await hello(l, phoneName: phoneName, token: token) }
            }
            if useBeacon, let h = await listenForBeacon(timeout: 3) {
                if let l = await tryControl(.hostPort(host: h, port: NWEndpoint.Port(rawValue: BenchPort.control)!), timeout: 3) {
                    return await hello(l, phoneName: phoneName, token: token)
                }
            }
            if tryBonjour, let ep = try? await discover(timeout: 6) {
                if let l = await tryControl(ep, timeout: 5) { return await hello(l, phoneName: phoneName, token: token) }
            } else {
                tryBonjour = tryBonjour && !cellularOnly
            }
        }
        if !quiet { status("Could not find the PC") }
        return false
    }

    private func tryControl(_ ep: NWEndpoint, timeout: Double) async -> Link? {
        let l = Link(ep, tcpParams(), label: "control")
        do {
            try await l.open(timeout: timeout)
            return l
        } catch {
            l.close()
            return nil
        }
    }

    private func hello(_ l: Link, phoneName: String, token: String) async -> Bool {
        guard let r = try? await l.command("HELLO \(token) \(phoneName)"), r.hasPrefix("OK") else {
            l.close()
            return false
        }
        control = l
        if case .hostPort(let h, _)? = l.c.currentPath?.remoteEndpoint { host = h }
        if !cellularOnly { lastPCAddress = host }
        let path = l.c.currentPath
        let via = path?.usesInterfaceType(.cellular) == true ? "cellular"
            : path?.usesInterfaceType(.wifi) == true ? "Wi-Fi"
            : path?.usesInterfaceType(.wiredEthernet) == true ? "Ethernet" : "network"
        let iface = path?.availableInterfaces.first?.name ?? "?"
        lines.append("Connected to \(r.dropFirst(3)) at \(host) over \(via) (\(iface))")
        status("Connected to \(r.dropFirst(3)) over \(via)")
        return true
    }

    private func discover(timeout: Double) async throws -> NWEndpoint {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<NWEndpoint, Error>) in
            let once = Once()
            let q = DispatchQueue(label: "bench.browse")
            let b = NWBrowser(for: .bonjour(type: BenchPort.service, domain: nil), using: NWParameters())
            b.browseResultsChangedHandler = { results, _ in
                if let first = results.first { once.run { b.cancel(); k.resume(returning: first.endpoint) } }
            }
            b.stateUpdateHandler = { st in
                if case .failed(let e) = st { once.run { b.cancel(); k.resume(throwing: e) } }
            }
            b.start(queue: q)
            q.asyncAfter(deadline: .now() + timeout) {
                once.run { b.cancel(); k.resume(throwing: BenchError(message: "no PC found")) }
            }
        }
    }

    /// On this phone's hotspot the PC sends "TBCN <name>" every second.
    private func listenForBeacon(timeout: Double) async -> NWEndpoint.Host? {
        guard let listener = try? NWListener(using: .udp, on: NWEndpoint.Port(rawValue: BenchPort.beacon)!) else { return nil }
        return await withCheckedContinuation { (k: CheckedContinuation<NWEndpoint.Host?, Never>) in
            let once = Once()
            let q = DispatchQueue(label: "bench.beacon")
            listener.newConnectionHandler = { conn in
                conn.start(queue: q)
                conn.receiveMessage { data, _, _, _ in
                    if let data, data.starts(with: Array("TBCN".utf8)),
                       case .hostPort(let h, _) = conn.endpoint {
                        once.run { listener.cancel(); k.resume(returning: h) }
                    }
                    conn.cancel()
                }
            }
            listener.start(queue: q)
            q.asyncAfter(deadline: .now() + timeout) { once.run { listener.cancel(); k.resume(returning: nil) } }
        }
    }


    private func median(_ s: [Double]) -> Double? {
        guard !s.isEmpty else { return nil }
        return s.sorted()[s.count / 2] * 1000
    }

    private func statLine(_ id: UInt32) async throws -> [Double] {
        guard let control else { throw BenchError(message: "not connected") }
        let s = try await control.command("STAT \(id)")
        let p = s.split(separator: " ").dropFirst().compactMap { Double($0) }
        guard p.count == 4 else { throw BenchError(message: "bad reply from the PC: \(s)") }
        return p // bytes, micros, udp packets received, udp packets sent
    }

    private func latencyTCP() async -> Double? {
        guard let control else { return nil }
        var samples: [Double] = []
        for i in 0..<20 {
            let t = now()
            guard (try? await control.command("PING \(i)")) != nil else { break }
            samples.append(now() - t)
        }
        return median(samples)
    }

    private func runStreamTest(_ test: BenchTest, quic: Bool, seconds secs: Double? = nil,
                               record: (BenchResult) -> Void) async {
        let secs = secs ?? seconds
        status("\(test.name): phone to PC")
        var r = BenchResult(test: test)
        do {
            r.up = try await streamUp(streams: 4, quic: quic, seconds: secs)
            status("\(test.name): PC to phone")
            r.down = try await streamDown(streams: 4, quic: quic, seconds: secs)
            r.latencyMs = quic ? (try? await latencyQUIC()) : await latencyTCP()
            if !quic, let up = r.up, let down = r.down, test.id == Tests.tcp.id { tcpRate = max(up, down) }
        } catch {
            r.note = "failed: \(error.localizedDescription)"
        }
        record(r)
    }

    private func latencyQUIC() async throws -> Double? {
        let l = Link(endpoint(BenchPort.quic), quicParams(), label: "quicping")
        defer { l.close() }
        try await l.open()
        try await l.send(Data("ECHO\n".utf8))
        var samples: [Double] = []
        let ping = Data(count: 8)
        for _ in 0..<20 {
            let t = now()
            try await l.send(ping)
            var got = 0
            while got < 8 {
                guard let d = try await l.receive(max: 8 - got) else { throw BenchError(message: "echo closed") }
                got += d.count
            }
            samples.append(now() - t)
        }
        return median(samples)
    }

    private func mb(_ bytes: Double, _ secs: Double) -> Double? { secs > 0 ? bytes / secs / 1_048_576 : nil }

    private func streamUp(streams: Int, quic: Bool, seconds secs: Double) async throws -> Double? {
        let id = UInt32.random(in: 1...UInt32.max)
        let chunk = Data(count: 1 << 20)
        let deadline = now() + secs
        try await withThrowingTaskGroup(of: Void.self) { g in
            for i in 0..<streams {
                g.addTask {
                    let l = Link(self.endpoint(quic ? BenchPort.quic : BenchPort.tcp),
                                 quic ? self.quicParams() : self.tcpParams(), label: "up\(i)")
                    defer { l.close() }
                    try await l.open()
                    try await l.send(Data("UP \(id)\n".utf8))
                    while now() < deadline { try await l.send(chunk) }
                    try await l.sendEnd()
                    _ = try await l.receive(max: 1) // the PC's "got it all"
                }
            }
            try await g.waitForAll()
        }
        let s = try await statLine(id)
        return mb(s[0], s[1] / 1e6)
    }

    private func streamDown(streams: Int, quic: Bool, seconds secs: Double) async throws -> Double? {
        let id = UInt32.random(in: 1...UInt32.max)
        let ms = Int(secs * 1000)
        let counter = Counter()
        try await withThrowingTaskGroup(of: Void.self) { g in
            for i in 0..<streams {
                g.addTask {
                    let l = Link(self.endpoint(quic ? BenchPort.quic : BenchPort.tcp),
                                 quic ? self.quicParams() : self.tcpParams(), label: "down\(i)")
                    defer { l.close() }
                    try await l.open()
                    try await l.send(Data("DOWN \(id) \(ms)\n".utf8))
                    while let d = try await l.receive() { counter.add(d.count) }
                }
            }
            try await g.waitForAll()
        }
        return mb(counter.bytes, counter.span)
    }

    private func runUDP(record: (BenchResult) -> Void) async {
        var r = BenchResult(test: Tests.udp)
        do {
            status("UDP: phone to PC")
            let (up, upLoss) = try await udpUp()
            status("UDP: PC to phone")
            let (down, downLoss) = try await udpDown()
            r.up = up
            r.down = down
            r.latencyMs = await latencyUDP()
            r.note = String(format: "%.1f%% lost going up, %.1f%% coming down; no resending", upLoss, downLoss)
        } catch {
            r.note = "failed: \(error.localizedDescription)"
        }
        record(r)
    }

    private func latencyUDP() async -> Double? {
        let u = Link(endpoint(BenchPort.udp), udpParams(), label: "udpping")
        defer { u.close() }
        guard (try? await u.open()) != nil else { return nil }
        var samples: [Double] = []
        for i in 0..<20 {
            let t = now()
            try? await u.send(Data([UInt8(ascii: "P")] + le32(UInt32(i))))
            if await u.receiveDatagram(timeout: 1) != nil { samples.append(now() - t) }
        }
        return median(samples)
    }

    private func udpUp() async throws -> (Double?, Double) {
        let id = UInt32.random(in: 1...UInt32.max)
        let u = Link(endpoint(BenchPort.udp), udpParams(), label: "udpup")
        defer { u.close() }
        try await u.open()
        let head: [UInt8] = [UInt8(ascii: "U")] + le32(id)
        let payload = [UInt8](repeating: 0, count: 1400 - 9)
        var seq: UInt32 = 0
        let deadline = now() + seconds
        while now() < deadline {
            var last: Data?
            u.c.batch {
                for _ in 0..<64 {
                    let pkt = Data(head + le32(seq) + payload)
                    seq &+= 1
                    u.c.send(content: pkt, completion: .idempotent)
                    last = pkt
                }
            }
            if let last { try await u.send(last); seq &+= 1 } // waits for the stack to take the batch
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let s = try await statLine(id)
        let loss = seq > 0 ? max(0, 1 - s[2] / Double(seq)) * 100 : 0
        return (mb(s[0], s[1] / 1e6), loss)
    }

    private func udpDown() async throws -> (Double?, Double) {
        let id = UInt32.random(in: 1...UInt32.max)
        let u = Link(endpoint(BenchPort.udp), udpParams(), label: "udpdown")
        defer { u.close() }
        try await u.open()
        var req: [UInt8] = [UInt8(ascii: "D")] + le32(id) + le32(UInt32(seconds * 1000))
        req += [UInt8(1400 & 0xFF), UInt8(1400 >> 8)]
        try await u.send(Data(req))
        var bytes = 0.0, packets = 0.0, first = 0.0, last = 0.0
        while let d = await u.receiveDatagram(timeout: first == 0 ? 3 : 1) {
            if d.first == UInt8(ascii: "e") { break }
            let t = now()
            if first == 0 { first = t }
            last = t
            bytes += Double(d.count)
            packets += 1
        }
        let s = try await statLine(id)
        let loss = s[3] > 0 ? max(0, 1 - packets / s[3]) * 100 : 0
        return (mb(bytes, last - first), loss)
    }

    /// Reliable UDP both ways; a result counts only if every byte arrived.
    private func runReliableUDP(record: (BenchResult) -> Void) async {
        var r = BenchResult(test: Tests.rudp)
        defer { record(r) }
        let ip = "\(host)"
        guard !ip.contains(":"), let sock = ReliableUDP.Sock(ip: ip, port: ReliableUDP.port) else {
            r.note = "needs an IPv4 address for the PC"
            return
        }
        let total = Int(min(256, max(32, tcpRate * seconds))) << 20
        do {
            status("Reliable UDP: phone to PC")
            let id = UInt32.random(in: 1...UInt32.max)
            guard let ok = try await control?.command("RUP \(id) \(total)"), ok == "OK" else {
                r.note = "the PC did not take the upload"
                return
            }
            let sent = await Task.detached { ReliableUDP.send(sock, id: id, total: total) }.value
            let st = (try await control?.command("RSTAT \(id)") ?? "").split(separator: " ").dropFirst().compactMap { Double($0) }
            if sent, st.count == 3, st[2] == 1, st[0] == Double(total) { r.up = mb(st[0], st[1] / 1e6) }
            else { r.note = "upload did not complete" }

            status("Reliable UDP: PC to phone")
            let id2 = UInt32.random(in: 1...UInt32.max)
            let (complete, secs) = await Task.detached { ReliableUDP.receive(sock, id: id2, total: total) }.value
            if complete { r.down = mb(Double(total), secs) }
            else { r.note += r.note.isEmpty ? "download did not complete" : ", download did not complete" }
            if r.note.isEmpty { r.note = "every byte arrived both ways" }
        } catch {
            r.note = "failed: \(error.localizedDescription)"
        }
    }

    /// HTTP: four uploads and four downloads at once, sized to take about four seconds.
    private func runHTTP(record: (BenchResult) -> Void) async {
        var r = BenchResult(test: Tests.http)
        let hostText: String = {
            let h = "\(host)"
            return h.contains(":") ? "[" + h.replacingOccurrences(of: "%", with: "%25") + "]" : h
        }()
        let base = "http://\(hostText):\(BenchPort.http)"
        let per = Int(min(64, max(8, tcpRate * seconds / 4))) << 20
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 4
        cfg.timeoutIntervalForRequest = 60
        let sink = HTTPSink()
        let session = URLSession(configuration: cfg, delegate: sink, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            status("HTTP: phone to PC")
            let id = UInt32.random(in: 1...UInt32.max)
            let body = Data(count: per)
            try await withThrowingTaskGroup(of: Void.self) { g in
                for _ in 0..<4 {
                    g.addTask {
                        var req = URLRequest(url: URL(string: "\(base)/up/\(id)")!)
                        req.httpMethod = "PUT"
                        let (_, resp) = try await session.upload(for: req, from: body)
                        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw BenchError(message: "upload refused") }
                    }
                }
                try await g.waitForAll()
            }
            let s = try await statLine(id)
            r.up = mb(s[0], s[1] / 1e6)
            status("HTTP: PC to phone")
            try await withThrowingTaskGroup(of: Void.self) { g in
                for _ in 0..<4 {
                    g.addTask { try await sink.fetch(session, URL(string: "\(base)/down/\(per)")!) }
                }
                try await g.waitForAll()
            }
            r.down = mb(sink.counter.bytes, sink.counter.span)
        } catch {
            r.note = "failed: \(error.localizedDescription)"
        }
        record(r)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var bytes = 0.0
    private var first = 0.0, last = 0.0
    var span: Double { lock.lock(); defer { lock.unlock() }; return last - first }
    func add(_ n: Int) {
        let t = now()
        lock.lock()
        if first == 0 { first = t }
        last = t
        bytes += Double(n)
        lock.unlock()
    }
}

private final class HTTPSink: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let counter = Counter()
    private let lock = NSLock()
    private var waiting: [Int: CheckedContinuation<Void, Error>] = [:]

    func fetch(_ s: URLSession, _ url: URL) async throws {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            let t = s.dataTask(with: url)
            lock.lock(); waiting[t.taskIdentifier] = k; lock.unlock()
            t.resume()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        counter.add(data.count)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let k = waiting.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        if let error { k?.resume(throwing: error) } else { k?.resume() }
    }
}


@MainActor
final class SpeedTestModel: ObservableObject {
    @Published var results: [BenchResult] = []
    @Published var status = "Start netbench on the PC, then tap Run all tests."
    @Published var running = false
    @Published var report = ""
    @Published var prompt: BenchPrompt?
    private var answer: CheckedContinuation<PromptAnswer, Never>?

    func reply(_ a: PromptAnswer) {
        prompt = nil
        answer?.resume(returning: a)
        answer = nil
    }

    func ask(_ p: BenchPrompt) async -> PromptAnswer {
        await withCheckedContinuation { k in
            answer = k
            prompt = p
        }
    }

    func start(host: String) {
        running = true
        results = []
        report = ""
        let runner = SpeedTestRunner()
        runner.onStatus = { [weak self] s in Task { @MainActor in self?.status = s } }
        runner.onResult = { [weak self] r in Task { @MainActor in self?.results.append(r) } }
        runner.ask = { [weak self] p in
            guard let self else { return .stop }
            return await self.ask(p)
        }
        let phone = "\(UIDevice.current.model) iOS \(UIDevice.current.systemVersion)"
        let phoneName = UIDevice.current.name
        // iOS pauses the network when the phone locks
        ScreenAwake.shared.set("files.speedtest", true)
        Task.detached {
            let text = await runner.run(typedHost: host, phone: phone, phoneName: phoneName)
            DiagnosticsFiles.write(text + "\n", "Wireless speed test.txt", DiagnosticsFiles.folder)
            await MainActor.run {
                self.report = text
                self.running = false
                ScreenAwake.shared.set("files.speedtest", false)
            }
        }
    }
}

struct SpeedTestSheet: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("speedTestHost") private var host = ""
    @StateObject private var model = SpeedTestModel()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("PC address (leave blank to find it)", text: $host)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(model.running ? "Testing..." : "Run all tests") { model.start(host: host) }
                        .disabled(model.running)
                } footer: {
                    Text("Compares TCP, QUIC, UDP and HTTP over the PC's Mobile hotspot, then other cable-free links. Before each step that needs you, it says what to do.")
                }
                Section("Status") {
                    HStack(alignment: .top) {
                        if model.running { ProgressView().padding(.trailing, 4) }
                        Text(model.status).font(.footnote)
                    }
                }
                ForEach([BenchGroup.same, BenchGroup.different], id: \.rawValue) { group in
                    let rows = model.results.filter { $0.test.group == group }
                    if !rows.isEmpty {
                        Section(group.rawValue) {
                            ForEach(rows) { r in ResultRow(r: r) }
                        }
                    }
                }
                if !model.report.isEmpty {
                    Section {
                        Button("Copy results") { UIPasteboard.general.string = model.report }
                    }
                }
            }
            .navigationTitle("Wireless speed test")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(item: $model.prompt) { p in PromptSheet(p: p) { model.reply($0) } }
        }
    }
}

private struct ResultRow: View {
    let r: BenchResult
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(r.test.name).font(.subheadline)
            if r.up != nil || r.down != nil {
                Text(rates).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            }
            if !r.note.isEmpty { Text(r.note).font(.caption).foregroundStyle(.secondary) }
        }
    }
    private var rates: String {
        var parts: [String] = []
        if let up = r.up { parts.append(String(format: "up %.1f MB/s", up)) }
        if let down = r.down { parts.append(String(format: "down %.1f MB/s", down)) }
        if let l = r.latencyMs { parts.append(String(format: "%.1f ms", l)) }
        return parts.joined(separator: ", ")
    }
}

private struct PromptSheet: View {
    let p: BenchPrompt
    let answer: (PromptAnswer) -> Void
    var body: some View {
        NavigationStack {
            List {
                Section("Before this test") {
                    ForEach(Array(p.steps.enumerated()), id: \.offset) { i, step in
                        HStack(alignment: .top) {
                            Text("\(i + 1).").monospacedDigit().foregroundStyle(.secondary)
                            Text(step)
                        }
                    }
                }
                Section {
                    Button("Continue") { answer(.go) }.bold()
                    Button("Skip this test") { answer(.skip) }
                    Button("Stop testing", role: .destructive) { answer(.stop) }
                }
            }
            .navigationTitle(p.title)
            .navigationBarTitleDisplayMode(.inline)
        }
        .interactiveDismissDisabled()
    }
}
