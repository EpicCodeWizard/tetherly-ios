import Foundation
import Network
import CryptoKit
import LinkProbeCore

/// While the app is open and no probe runs: answers the PC's PING on the phone ports of the saved
/// links the PC dials (TCP and UDP methods), with each link's stored key, so the PC can tell that
/// a saved link works without the cable. It only answers; it sends nothing of its own and binds
/// nothing a probe needs (stopped before the probe engines boot).
final class LinkResponder {
    private let q = DispatchQueue(label: "com.tetherly.dev.linkprobe.responder")
    private var listeners: [NWListener] = []
    private var udp: [UDPSock] = []
    private var keys: [SymmetricKey] = []
    private var conns: [NWConnection] = []
    var logLine: ((String) -> Void)?
    /// Called (on the responder's queue) after each PONG: the PC reached the phone.
    var onAnswered: (() -> Void)?

    /// Starts answering for `links` (replaces what ran before).
    func start(links: [StoredLink]) {
        stop()
        q.sync {
            var tokens = Set<String>(), tcp = Set<UInt16>(), udpPorts = Set<UInt16>()
            for l in links where !l.phoneToken.isEmpty {
                for (k, p) in l.phonePorts {
                    guard let port = UInt16(exactly: p), port != 0 else { continue }
                    if k == "udp" { udpPorts.insert(port); tokens.insert(l.phoneToken) }
                    if k == "tcp" { tcp.insert(port); tokens.insert(l.phoneToken) }
                }
            }
            keys = tokens.map(keyFor)
            for port in tcp { listenTCP(port) }
            for port in udpPorts { listenUDP(port) }
            if !tcp.isEmpty || !udpPorts.isEmpty {
                logLine?("answering saved links on tcp \(tcp.sorted()) udp \(udpPorts.sorted())")
            }
        }
    }

    /// Stops and waits (briefly) until the ports are free again. Safe from any thread.
    func stop() {
        let (ls, us, cs): ([NWListener], [UDPSock], [NWConnection]) = q.sync {
            defer { listeners = []; udp = []; conns = []; keys = [] }
            return (listeners, udp, conns)
        }
        cs.forEach { $0.cancel() }
        us.forEach { $0.shutdown() }
        let g = DispatchGroup()
        for l in ls {
            g.enter()
            var left = false
            l.stateUpdateHandler = { st in
                switch st {
                case .cancelled, .failed:
                    if !left { left = true; g.leave() }
                default: break
                }
            }
            l.cancel()
        }
        _ = g.wait(timeout: .now() + 0.5)
    }

    private func listenTCP(_ port: UInt16) {
        guard let p = Network.NWEndpoint.Port(rawValue: port), let l = try? NWListener(using: .tcp, on: p) else {
            logLine?("responder: tcp \(port) busy")
            return
        }
        l.newConnectionHandler = { [weak self] c in
            guard let self = self else { c.cancel(); return }
            self.conns.append(c)
            c.start(queue: self.q)
            self.readLines(c, Data())
        }
        l.start(queue: q)
        listeners.append(l)
    }

    private func listenUDP(_ port: UInt16) {
        for family in [AF_INET, AF_INET6] {
            guard let s = UDPSock(family: family, port: port, queue: q) else { continue }
            s.onRecv = { [weak self, weak s] d, h, pt in
                self?.answer(String(decoding: d, as: UTF8.self)) { r in _ = s?.send(Data(r.utf8), host: h, port: pt) }
            }
            udp.append(s)
        }
    }

    private func readLines(_ c: NWConnection, _ buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, complete, err in
            guard let self = self else { return }
            var buf = buffer
            if let d = data { buf.append(d) }
            while let nl = buf.firstIndex(of: 0x0A) {
                let line = String(decoding: buf[buf.startIndex..<nl], as: UTF8.self)
                buf = Data(buf[buf.index(after: nl)...])
                self.answer(line) { c.send(content: Data(($0 + "\n").utf8), completion: .contentProcessed { _ in }) }
            }
            if err == nil && !complete && buf.count < 65536 {
                self.readLines(c, buf)
            } else {
                c.cancel()
                self.conns.removeAll { $0 === c }
            }
        }
    }

    /// The probe's PING (`P2P1|method|win|PING|nonce|mac`): PONG with the key that signed it.
    private func answer(_ text: String, reply: (String) -> Void) {
        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let p = raw.trimmingCharacters(in: .whitespaces).components(separatedBy: "|")
            guard p.count == 6, p[0] == "P2P1", p[2] == "win", p[3] == "PING" else { continue }
            let base = p[0...4].joined(separator: "|")
            if let k = keys.first(where: { macHex($0, base) == p[5] }) {
                reply(makeMsg(p[1], "ios", "PONG", p[4], k))
                onAnswered?()
            }
        }
    }
}
