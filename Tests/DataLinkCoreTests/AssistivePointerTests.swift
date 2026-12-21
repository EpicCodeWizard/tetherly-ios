import Foundation
import Testing
@testable import DataLinkCore

@Suite struct AssistivePointerTests {
    private func wanted() -> AssistivePointerGate {
        var g = AssistivePointerGate()
        g.remote(true)
        return g
    }

    @Test func aLinkMoveKeepsTheModal() {
        var g = wanted()
        g.lastChannelEnded(at: 10)
        let r12 = g.tick(at: 12)
        #expect(!r12)
        #expect(g.wanted)
        #expect(g.nextCheck(at: 12) == 14)
        // the PC's channel on the new transport says remote control is still on
        g.remote(true)
        #expect(g.lostAt == nil)
        #expect(g.nextCheck(at: 13) == nil)
        let r100 = g.tick(at: 100)
        #expect(!r100)
        #expect(g.wanted)
    }

    @Test func noNewChannelEndsItAfterTheGrace() {
        var g = wanted()
        g.lastChannelEnded(at: 10)
        let r13_9 = g.tick(at: 13.9)
        #expect(!r13_9)
        let r14 = g.tick(at: 14)
        #expect(r14)
        #expect(!g.wanted)
        #expect(g.nextCheck(at: 14) == nil)
    }

    @Test func aNewChannelSayingOffEndsItAtOnce() {
        var g = wanted()
        g.lastChannelEnded(at: 10)
        g.remote(false)
        #expect(!g.wanted)
        #expect(g.nextCheck(at: 11) == nil)
    }

    @Test func notNowSurvivesTheMoveButNotANewSession() {
        var g = wanted()
        g.notNow()
        g.lastChannelEnded(at: 10)
        g.remote(true)
        // the same session over the new link: still dismissed
        #expect(g.dismissed)
        g.remote(false)
        g.remote(true)
        #expect(!g.dismissed)
    }

    @Test func aSecondDropKeepsTheFirstDeadline() {
        var g = wanted()
        g.lastChannelEnded(at: 10)
        // a channel opened and ended again without a word
        g.lastChannelEnded(at: 12)
        #expect(g.nextCheck(at: 12) == 14)
        let r14 = g.tick(at: 14)
        #expect(r14)
    }

    @Test func nothingWantedStartsNoGrace() {
        var g = AssistivePointerGate()
        g.lastChannelEnded(at: 10)
        #expect(g.lostAt == nil)
        #expect(g.nextCheck(at: 10) == nil)
    }

    @Test func showAsksAgainAndCancelsTheGrace() {
        var g = wanted()
        g.notNow()
        g.lastChannelEnded(at: 10)
        g.show()
        #expect(g.wanted && !g.dismissed)
        #expect(g.lostAt == nil)
    }
}
