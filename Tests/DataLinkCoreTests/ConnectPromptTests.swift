import Foundation
import Testing
@testable import DataLinkCore

@Suite struct ConnectPromptTests {
    /// active and unlinked from t = 0
    private func idle() -> ConnectPromptGate {
        var g = ConnectPromptGate()
        g.scene(active: true, at: 0)
        g.link(unlinked: true, at: 0)
        return g
    }

    @Test func showsOnlyAfterActiveAndUnlinkedForAWhile() {
        let g = idle()
        #expect(!g.shows(at: 4.9))
        #expect(g.nextCheck(at: 1) == 5)
        #expect(g.shows(at: 5))
    }

    @Test func aSessionHidesItAtOnce() {
        var g = idle()
        #expect(g.shows(at: 6))
        g.link(unlinked: false, at: 6)
        #expect(!g.shows(at: 6))
        #expect(g.nextCheck(at: 6) == nil)
        // gone again: another full wait
        g.link(unlinked: true, at: 7)
        #expect(!g.shows(at: 11.9))
        #expect(g.shows(at: 12))
    }

    @Test func inactiveHidesAtOnceAndTheWaitStartsOverOnReturn() {
        var g = idle()
        #expect(g.shows(at: 6))
        // the app switcher or a system sheet (the Bluetooth pairing request)
        g.scene(active: false, at: 6)
        #expect(!g.shows(at: 6))
        #expect(!g.shows(at: 100))
        #expect(g.nextCheck(at: 100) == nil)
        g.scene(active: true, at: 100)
        #expect(!g.shows(at: 104.9))
        #expect(g.shows(at: 105))
    }

    @Test func returningFromTheBackgroundGetsAReconnectGrace() {
        var g = idle()
        g.scene(active: false, at: 1)
        g.scene(active: false, background: true, at: 2)
        g.scene(active: true, at: 50)
        #expect(!g.shows(at: 55))
        #expect(!g.shows(at: 59.9))
        #expect(g.nextCheck(at: 55) == 60)
        // the session comes back within the grace: never shown
        g.link(unlinked: false, at: 52)
        #expect(!g.shows(at: 70))
        // a later trip to the app switcher (inactive only) gets no extra grace
        g.link(unlinked: true, at: 80)
        g.scene(active: false, at: 81)
        g.scene(active: true, at: 82)
        #expect(g.shows(at: 87))
    }

    @Test func noPromptWhilePairingAndAFullWaitAfterIt() {
        var g = idle()
        g.pairing(true, at: 1)
        #expect(!g.shows(at: 10))
        // the pairing sheet makes the app inactive, then active again
        g.scene(active: false, at: 10)
        g.scene(active: true, at: 20)
        #expect(!g.shows(at: 30))
        g.pairing(false, at: 30)
        #expect(!g.shows(at: 34.9))
        #expect(g.shows(at: 35))
    }

    @Test func aPeerThatNeverBringsASessionUpDoesNotHideItForEver() {
        var g = idle()
        g.pairing(true, at: 1)
        #expect(!g.shows(at: 60))
        #expect(g.nextCheck(at: 30) == 61)
        #expect(g.shows(at: 61))
    }

    @Test func notActiveAtLaunchNeverShows() {
        var g = ConnectPromptGate()
        g.link(unlinked: true, at: 0)
        #expect(!g.shows(at: 100))
        g.scene(active: true, at: 100)
        #expect(g.shows(at: 105))
    }
}
