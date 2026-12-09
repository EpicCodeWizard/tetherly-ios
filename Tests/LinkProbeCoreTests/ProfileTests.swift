import Foundation
import Testing
@testable import LinkProbeCore

// MARK: - Bluetooth framing

@Suite struct BLEFramingTests {
    @Test func uuidsAreTheDocumentedOnes() {
        #expect(BLEWire.serviceUUID == "8B1F5A00-6C2D-4E37-9A41-7D5E0C3B2F10")
        #expect(BLEWire.pcToPhoneUUID == "8B1F5A01-6C2D-4E37-9A41-7D5E0C3B2F10")
        #expect(BLEWire.phoneToPCUUID == "8B1F5A02-6C2D-4E37-9A41-7D5E0C3B2F10")
    }

    @Test func sameBytesAsThePCSide() {
        // the Rust tests assert exactly these chunks
        #expect(BLEFramer.chunks(for: Array("hi\n".utf8), chunkSize: 20) == [[0, 3, 104, 105, 10]])
        #expect(BLEFramer.chunks(for: Array("hello".utf8), chunkSize: 3) == [[0, 5, 104], [101, 108, 108], [111]])
        var re = BLEReassembler()
        #expect(re.push([0, 4, 1]).isEmpty)
        #expect(re.push([2, 3, 4, 0, 1, 9]) == [[1, 2, 3, 4], [9]])
        var bad = BLEReassembler()
        #expect(bad.push([0, 0, 5]).isEmpty && bad.pending == 0)
    }

    @Test func chunkSizeFollowsTheMTU() {
        #expect(BLEWire.chunkSize(forMTU: 23) == 20)
        #expect(BLEWire.chunkSize(forMTU: 185) == 182)
        #expect(BLEWire.chunkSize(forMTU: 5) == 20, "never below the default MTU")
    }

    @Test func roundTripAtEveryMTU() {
        let data = (0..<20_000).map { UInt8($0 % 251) }
        for mtu in [23, 24, 50, 100, 185, 247, 517] {
            let chunks = BLEFramer.chunks(for: data, chunkSize: BLEWire.chunkSize(forMTU: mtu))
            #expect(chunks.allSatisfy { !$0.isEmpty && $0.count <= mtu - 3 })
            var re = BLEReassembler()
            var out: [UInt8] = []
            for c in chunks { for p in re.push(c) { out += p } }
            #expect(out == data, "mtu \(mtu)")
            #expect(re.pending == 0)
        }
    }

    @Test func linesSurviveTinyChunks() {
        let lines = ["{\"t\":\"hello\",\"v\":1}", "{\"t\":\"blob\",\"data\":\"" + String(repeating: "x", count: 500) + "\"}"]
        let stream = Array((lines.joined(separator: "\n") + "\n").utf8)
        var re = BLEReassembler(), lb = LineBuffer()
        var got: [String] = []
        for c in BLEFramer.chunks(for: stream, chunkSize: 20) { for p in re.push(c) { got += lb.push(p) } }
        #expect(got == lines)
    }

    @Test func sendQueueWaitsWhenTheRadioIsFull() {
        var q = BLESendQueue(mtu: 23)
        q.enqueue(Array(repeating: 7, count: 100))   // 102 framed bytes: 6 chunks of 20
        #expect(q.count == 6)
        var sent: [[UInt8]] = []
        var budget = 2
        let done = q.drain { c in
            if budget == 0 { return false }
            budget -= 1; sent.append(c); return true
        }
        #expect(!done && sent.count == 2 && q.count == 4, "the refused chunk stays at the front")
        budget = 10
        #expect(q.drain { c in sent.append(c); return true } && q.isEmpty)
        var re = BLEReassembler()
        let payloads = sent.flatMap { re.push($0) }
        #expect(payloads == [Array(repeating: 7, count: 100)])
        q.setMTU(185)
        #expect(q.chunkSize == 182)
    }

    @Test func largeWritesAreCutIntoSegments() {
        let chunks = BLEFramer.chunks(for: Array(repeating: 1, count: BLEWire.maxSegment * 2 + 5), chunkSize: 182)
        var re = BLEReassembler()
        let payloads = chunks.flatMap { re.push($0) }
        #expect(payloads.map(\.count) == [BLEWire.maxSegment, BLEWire.maxSegment, 5])
    }
}

// MARK: - profile messages

@Suite struct ProfileWireTests {
    @Test func helloCarriesTheProfilesCapability() {
        #expect(LinkMessage.hello(v: 1, role: "phone", profiles: 1).line == "{\"profiles\":1,\"role\":\"phone\",\"t\":\"hello\",\"v\":1}\n")
        #expect(LinkMessage.hello(v: 1, role: "pc", profiles: 1, mode: "reconnect").line
                == "{\"mode\":\"reconnect\",\"profiles\":1,\"role\":\"pc\",\"t\":\"hello\",\"v\":1}\n")
        // an older PC's hello has neither field
        #expect(LinkMessage.parse("{\"t\":\"hello\",\"v\":1,\"role\":\"pc\"}") == .hello(v: 1, role: "pc"))
        #expect(LinkMessage.parse("{\"t\":\"hello\",\"v\":1,\"role\":\"pc\",\"profiles\":1,\"mode\":\"reconnect\"}")
                == .hello(v: 1, role: "pc", profiles: 1, mode: "reconnect"))
    }

    static let pcLine = "{\"t\":\"profile\",\"id\":\"7b0f\",\"name\":\"Home\",\"active\":true,\"network\":{\"label\":\"Home\",\"kind\":\"wifi\"},"
        + "\"link\":{\"method\":{\"set\":\"same\",\"name\":\"tcp\"},\"local_ip\":\"192.168.1.20\",\"ports\":{\"tcp\":47001},\"pc_token\":\"pc1\","
        + "\"phone_token\":\"ph1\",\"cert_pin\":\"ab\",\"client\":\"pc\",\"peer_addr\":\"192.168.1.37:47001\"},\"transport\":\"wired\","
        + "\"created_ms\":1,\"updated_ms\":2,\"last_used_ms\":3}"

    @Test func profileParsesAndRoundTrips() {
        guard case .profile(let p)? = LinkMessage.parse(Self.pcLine) else { Issue.record("profile"); return }
        #expect(p.id == "7b0f" && p.name == "Home" && p.active && p.transport == "wired")
        #expect(p.network["kind"]?.string == "wifi" && p.link?["pc_token"]?.string == "pc1")
        #expect(p.createdMs == 1 && p.updatedMs == 2 && p.lastUsedMs == 3)
        #expect(LinkMessage.parse(LinkMessage.profile(p).line) == .profile(p))
        // a profile without a wireless link
        if case .profile(let n)? = LinkMessage.parse("{\"t\":\"profile\",\"id\":\"a\",\"name\":\"Cafe\",\"link\":null}") { #expect(n.link == nil) } else { Issue.record("null link") }
        // no id: ignored, not a crash
        if case .unknown(let t, _)? = LinkMessage.parse("{\"t\":\"profile\",\"name\":\"x\"}") { #expect(t == "profile") } else { Issue.record("no id") }
    }

    @Test func ackListAndForgetLines() {
        #expect(LinkMessage.profileAck(id: "7b0f", ok: true, detail: "stored").line
                == "{\"detail\":\"stored\",\"id\":\"7b0f\",\"ok\":true,\"t\":\"profile_ack\"}\n")
        #expect(LinkMessage.parse("{\"t\":\"forget_profile\",\"id\":\"a\"}") == .forgetProfile(id: "a"))
        let list = "{\"t\":\"profiles\",\"active\":\"b\",\"list\":[{\"id\":\"a\",\"name\":\"Home\"},{\"id\":\"b\",\"name\":\"Home\",\"active\":true},{\"name\":\"bad\"}]}"
        guard case .profiles(let l, let active)? = LinkMessage.parse(list) else { Issue.record("profiles"); return }
        #expect(l.map(\.id) == ["a", "b"] && l.map(\.name) == ["Home", "Home"] && active == "b")
    }
}

// MARK: - profile store

@Suite struct ProfileStoreTests {
    func store() -> ProfileStore {
        ProfileStore(url: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lp-\(UUID().uuidString)/profiles.json"))
    }

    func wire(_ id: String, _ name: String, active: Bool = false, method: String? = "tcp", token: String = "pc1", used: Double = 0) -> WireProfile {
        let link: JSONValue? = method.map { .object(["method": ["set": "same", "name": .string($0)], "local_ip": "192.168.1.20", "ports": ["tcp": 47001],
                                                     "pc_token": .string(token), "phone_token": "ph1", "cert_pin": "ab", "client": "pc",
                                                     "peer_addr": "192.168.1.37:47001"]) }
        return WireProfile(id: id, name: name, active: active, network: ["label": .string(name), "kind": "wifi"], link: link, lastUsedMs: used)
    }

    @Test func storesProfilesAndDuplicateNames() throws {
        let s = store()
        #expect(s.profiles.isEmpty && s.active == nil)
        try s.apply(wire("a", "Home", active: true), subnet: "192.168.1.0/24")
        try s.apply(wire("b", "Home"), subnet: "10.0.0.0/24")
        #expect(s.profiles.map(\.id) == ["a", "b"] && s.profiles.map(\.name) == ["Home", "Home"], "two profiles may share a name")
        #expect(s.active?.id == "a")
        // reload from disk
        let again = ProfileStore(url: s.url)
        #expect(again.profiles == s.profiles)
        #expect(again.profile(id: "a")?.subnets == ["192.168.1.0/24"])
        // the PC's link became the phone's: PC address and port, both tokens, the pin
        let l = again.profile(id: "a")?.link
        #expect(l?.method == "tcp" && l?.addr == "192.168.1.20:47001" && l?.phoneToken == "ph1" && l?.peerToken == "pc1" && l?.pin == "ab")
        #expect(l?.phonePorts["tcp"] == 47001)
        let text = try String(contentsOf: s.url, encoding: .utf8)
        #expect(!text.contains("cert_key"))
    }

    @Test func aReconnectTakesTheNewTokenAndKeepsTheOwnLink() throws {
        let s = store()
        var own = sampleLink(method: "tcp"); own.peerHost = "MY-PC"
        try s.apply(wire("a", "Home", active: true), ownLink: own, subnet: "192.168.1.0/24")
        #expect(s.profile(id: "a")?.link?.peerHost == "MY-PC", "the link from the probe itself wins")
        try s.apply(wire("a", "Home", active: true, token: "pc2"), subnet: "192.168.1.0/24")
        let l = s.profile(id: "a")?.link
        #expect(l?.peerToken == "pc2" && l?.peerHost == "MY-PC", "fresh PC token, the rest kept")
        // a profile whose network has no wireless link
        try s.apply(wire("a", "Home", method: nil))
        #expect(s.profile(id: "a")?.link == nil)
    }

    @Test func listReplacesAndForgetRemoves() throws {
        let s = store()
        try s.apply(wire("a", "Home", active: true))
        try s.apply(wire("old", "Gone"))
        let n = try s.replace(list: [wire("a", "Home"), wire("c", "Work", active: true)], active: "c", subnet: "172.16.0.0/16")
        #expect(n == 2)
        #expect(s.profiles.map(\.id) == ["a", "c"] && s.active?.id == "c")
        #expect(s.profile(id: "c")?.subnets == ["172.16.0.0/16"])
        try s.forget(id: "c")
        #expect(s.profiles.map(\.id) == ["a"] && s.active?.id == "a")
        try s.markUsed(id: "a", subnet: "192.168.1.0/24")
        #expect((s.profile(id: "a")?.lastUsedMs ?? 0) > 1.7e12 && s.profile(id: "a")?.subnets == ["192.168.1.0/24"])
        s.clear()
        #expect(s.profiles.isEmpty)
    }

    @Test func tryOrderMatchingNetworkThenRecentUse() {
        func p(_ id: String, _ used: Double, _ set: ProbeSet, subnets: [String] = []) -> Profile {
            var l = sampleLink(method: set == .same ? "tcp" : "udp-srflx"); l.set = set
            return Profile(id: id, name: id, link: l, subnets: subnets, lastUsedMs: used)
        }
        let all = [p("old-home", 10, .same, subnets: ["192.168.1.0/24"]), p("new-work", 90, .same, subnets: ["10.0.0.0/24"]),
                   p("cell", 50, .diff), p("new-home", 30, .same, subnets: ["192.168.1.0/24"]), Profile(id: "no-link", name: "x", lastUsedMs: 99)]
        #expect(ProfileOrder.candidates(all, subnet: "192.168.1.0/24", onCellular: false).map(\.id) == ["new-home", "old-home", "new-work", "cell"],
                "matching network first (most recently used), then the others by use; no link: skipped")
        #expect(ProfileOrder.candidates(all, subnet: nil, onCellular: false).map(\.id) == ["new-work", "cell", "new-home", "old-home"])
        #expect(ProfileOrder.candidates(all, subnet: nil, onCellular: true).map(\.id) == ["cell"], "same-network links are skipped on cellular")
    }
}

// MARK: - reconnect over the coordination session

@Suite(.serialized) struct ReconnectSessionTests {
    @Test func reconnectSessionStoresProfilesWithoutBootingTheProbe() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lp-\(UUID().uuidString)/profiles.json")
        let ps = ProfileStore(url: url)
        let backend = FakeBackend(), log = EventLog()
        let host = ProbeHost(port: 0, backend: backend, store: nil, profiles: ps, subnet: { "192.168.1.0/24" }) { log.add($0) }
        let port = try host.start()
        defer { host.stop() }
        guard let pc = TestClient(port: port) else { Issue.record("connect"); return }
        defer { pc.shut() }

        pc.send("{\"t\":\"hello\",\"v\":1,\"role\":\"pc\",\"profiles\":1,\"mode\":\"reconnect\"}")
        let hello = pc.next("hello")
        #expect(hello?["role"]?.string == "phone" && hello?["profiles"]?.int == 1)
        pc.send("{\"t\":\"profiles\",\"active\":\"a\",\"list\":[{\"id\":\"a\",\"name\":\"Home\",\"active\":true,\"link\":null},{\"id\":\"b\",\"name\":\"Home\"}]}")
        let sync = pc.next("ack")
        #expect(sync?["of"]?.string == "profiles" && sync?["ok"]?.bool == true && sync?["detail"]?.string == "2 stored")
        pc.send(ProfileWireTests.pcLine)
        let ack = pc.next("profile_ack")
        #expect(ack?["id"]?.string == "7b0f" && ack?["ok"]?.bool == true)
        #expect(ps.profiles.map(\.id) == ["a", "b", "7b0f"] && ps.active?.id == "7b0f")
        #expect(ps.profile(id: "7b0f")?.subnets == ["192.168.1.0/24"])
        pc.send("{\"t\":\"forget_profile\",\"id\":\"b\"}")
        #expect(pc.next("ack")?["of"]?.string == "forget_profile")
        #expect(ps.profile(id: "b") == nil)
        // no blob was sent: nothing was booted
        pc.send("{\"t\":\"bye\"}")
        Thread.sleep(forTimeInterval: 0.3)
        #expect(log.all.contains { if case .profileStored = $0 { return true }; return false })
        #expect(log.all.contains { if case .reconnectDone = $0 { return true }; return false })
        #expect(!log.all.contains { if case .failed = $0 { return true }; return false })
        // the same listener then takes a normal probe session
        guard let pc2 = TestClient(port: port) else { Issue.record("connect 2"); return }
        defer { pc2.shut() }
        pc2.send("{\"t\":\"hello\",\"v\":1,\"role\":\"pc\",\"profiles\":1}")
        _ = pc2.next("hello")
        #expect(pc2.next("blob")?["side"]?.string == "phone")
    }

    @Test func theProfileAfterTheChoiceKeepsThePhonesOwnLink() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lp-\(UUID().uuidString)")
        let ps = ProfileStore(url: base.appendingPathComponent("profiles.json"))
        let host = ProbeHost(port: 0, backend: FakeBackend(), store: LinkStore(url: base.appendingPathComponent("link.json")), profiles: ps) { _ in }
        let port = try host.start()
        defer { host.stop() }
        guard let pc = TestClient(port: port) else { Issue.record("connect"); return }
        defer { pc.shut() }
        pc.send("{\"t\":\"hello\",\"v\":1,\"role\":\"pc\",\"profiles\":1}")
        _ = pc.next("blob")
        pc.send("{\"t\":\"choose\",\"method\":\"udp\",\"addr\":\"192.168.1.20:47002\"}")
        #expect(pc.next("ack")?["ok"]?.bool == true)
        let line = ProfileWireTests.pcLine.replacingOccurrences(of: "\"name\":\"tcp\"", with: "\"name\":\"udp\"")
        pc.send(line)
        #expect(pc.next("profile_ack")?["ok"]?.bool == true)
        let l = ps.profile(id: "7b0f")?.link
        #expect(l?.method == "udp" && l?.addr == "192.168.1.20:47002" && l?.peerHost == "PC", "the link the phone stored from the probe")
    }

    @Test func ultraquickListsAndEndsWithoutAChoice() throws {
        let backend = FakeBackend(), log = EventLog()
        let host = ProbeHost(port: 0, backend: backend, store: nil, profiles: nil) { log.add($0) }
        let port = try host.start()
        defer { host.stop() }
        guard let pc = TestClient(port: port) else { Issue.record("connect"); return }
        defer { pc.shut() }
        pc.send("{\"t\":\"hello\",\"v\":1,\"role\":\"pc\",\"profiles\":1,\"mode\":\"list\"}")
        _ = pc.next("hello")
        #expect(pc.next("blob")?["side"]?.string == "phone")
        pc.send("{\"t\":\"run\",\"id\":1,\"set\":\"all\",\"secs\":60}")
        _ = pc.next("done")
        pc.send("{\"t\":\"bye\"}")
        Thread.sleep(forTimeInterval: 0.3)
        #expect(log.all.contains { if case .listed(let n) = $0 { return n == ["udp"] }; return false })
        #expect(!log.all.contains { if case .failed = $0 { return true }; return false })
        #expect(!log.all.contains { if case .noLink = $0 { return true }; return false })
    }

    @Test func aPhoneWithoutAProfileStoreSaysSo() throws {
        let host = ProbeHost(port: 0, backend: FakeBackend(), store: nil) { _ in }
        let port = try host.start()
        defer { host.stop() }
        guard let pc = TestClient(port: port) else { Issue.record("connect"); return }
        defer { pc.shut() }
        pc.send("{\"t\":\"hello\",\"v\":1,\"role\":\"pc\",\"profiles\":1,\"mode\":\"reconnect\"}")
        _ = pc.next("hello")
        pc.send(ProfileWireTests.pcLine)
        #expect(pc.next("profile_ack")?["ok"]?.bool == false)
    }
}
