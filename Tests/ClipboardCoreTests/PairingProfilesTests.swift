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
}
