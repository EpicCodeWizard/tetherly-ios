import Foundation
import Testing
@testable import LinkProbeCore

@Suite struct PhoneConnectivityTests {
    let now = Date(timeIntervalSince1970: 1_000_000)

    func facts(cable: Bool = false, cableAgo: TimeInterval? = nil, bt: Bool? = false, sub: Bool = false, btAgo: TimeInterval? = nil, wifi: Bool = false) -> PhoneConnectivityFacts {
        var f = PhoneConnectivityFacts()
        f.cableOpen = cable
        f.cableLastSeen = cableAgo.map { now.addingTimeInterval(-$0) }
        f.bluetoothPoweredOn = bt
        f.bluetoothSubscribed = sub
        f.bluetoothLastSeen = btAgo.map { now.addingTimeInterval(-$0) }
        f.wifiLink = wifi
        return f
    }

    @Test func hardOnlyWhenNothingReachesThePC() {
        #expect(PhoneConnectivity.hard(facts(), now: now))
        #expect(!PhoneConnectivity.hard(facts(cable: true), now: now))
        #expect(!PhoneConnectivity.hard(facts(bt: true), now: now))
        #expect(!PhoneConnectivity.hard(facts(wifi: true), now: now))
        #expect(!PhoneConnectivity.hard(facts(sub: true), now: now))
    }

    @Test func chargingKeepsTheHardPromptAway() {
        var f = facts()
        f.charging = true
        #expect(PhoneConnectivity.wired(f, now: now))
        #expect(!PhoneConnectivity.hard(f, now: now))
    }

    @Test func unknownBluetoothIsNotAHardCase() {
        #expect(!PhoneConnectivity.hard(facts(bt: nil), now: now))
    }

    @Test func anUnplugShowsAtOnceButARecentBluetoothSessionCounts() {
        #expect(PhoneConnectivity.hard(facts(cableAgo: 1), now: now))
        #expect(!PhoneConnectivity.hard(facts(btAgo: 60), now: now))
        #expect(PhoneConnectivity.hard(facts(btAgo: PhoneConnectivity.recent + 1), now: now))
    }
}
