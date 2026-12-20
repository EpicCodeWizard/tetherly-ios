import Foundation
import Testing
@testable import ClipboardCore

@Suite struct PairingProfilesTests {
    private func rec(_ host: String, port: UInt16 = 47433) -> PairingRecord {
        PairingRecord(pcName: "Desk", host: host, port: port, token: "t")
    }

    @Test func namesHotspotAndWifiAndNumbersDuplicates() {
        #expect(ProfileList.defaultName(for: rec("172.20.10.3"), existing: []) == "Hotspot")
        #expect(ProfileList.defaultName(for: rec("192.168.1.20"), existing: []) == "Wi-Fi")
        let one = [PairingProfile(name: "Wi-Fi", record: rec("192.168.1.20"))]
        #expect(ProfileList.defaultName(for: rec("10.0.0.5"), existing: one) == "Wi-Fi 2")
    }

    @Test func upsertRefreshesSameAddressAndAddsNewOnes() {
        var (list, first) = ProfileList.upsert(rec("172.20.10.3"), into: [])
        list[0].name = "Work"
        var refreshed = rec("172.20.10.3"); refreshed.token = "new"
        let (again, sameID) = ProfileList.upsert(refreshed, into: list)
        #expect(again.count == 1 && sameID == first && again[0].name == "Work" && again[0].record.token == "new")
        let (two, otherID) = ProfileList.upsert(rec("192.168.1.20"), into: again)
        #expect(two.count == 2 && otherID != first && two[1].name == "Wi-Fi")
        let (three, _) = ProfileList.upsert(rec("172.20.10.3", port: 5000), into: two)
        #expect(three.count == 3)
    }

    @Test func cleanNameFallsBackWhenEmpty() {
        let p = PairingProfile(name: "x", record: rec("172.20.10.3"))
        #expect(ProfileList.cleanName("  ", for: p, in: [p]) == "Hotspot")
        #expect(ProfileList.cleanName(" Home ", for: p, in: [p]) == "Home")
    }

    @Test func pickRules() {
        let a = UUID(), b = UUID()
        #expect(ProfileSelector.pick(working: [], current: a) == .none)
        #expect(ProfileSelector.pick(working: [b], current: a) == .one(b))
        #expect(ProfileSelector.pick(working: [a, b], current: b) == .several(chosen: b, options: [a, b]))
        #expect(ProfileSelector.pick(working: [a, b], current: nil) == .several(chosen: a, options: [a, b]))
    }

    @Test func probeAllKeepsInputOrderAndRunsInParallel() async {
        let ps = ["10.0.0.1", "10.0.0.2", "10.0.0.3"].map { PairingProfile(name: $0, record: rec($0)) }
        let gauge = Gauge()
        let ok = await ProfileSelector.probeAll(ps, timeout: .seconds(1)) { r, _ in
            await gauge.enter()
            try? await Task.sleep(for: .milliseconds(300))
            await gauge.leave()
            return r.host != "10.0.0.2"
        }
        #expect(ok == [ps[0].id, ps[2].id])
        #expect(await gauge.peak == 3)
    }
}

private actor Gauge {
    private(set) var peak = 0
    private var now = 0
    func enter() { now += 1; peak = max(peak, now) }
    func leave() { now -= 1 }
}
