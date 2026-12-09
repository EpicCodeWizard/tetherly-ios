import CamerafyWire
import Testing

@Suite struct PaceTests {
    @Test func noLimitAdmitsEverything() {
        var g = cf_inflight()
        for _ in 0..<100 { cf_inflight_submitted(&g) }
        #expect(cf_inflight_admit(&g, 0))
    }

    @Test func limitHoldsAtN() {
        var g = cf_inflight()
        #expect(cf_inflight_admit(&g, 3))
        cf_inflight_submitted(&g)
        cf_inflight_submitted(&g)
        #expect(cf_inflight_admit(&g, 3))
        cf_inflight_submitted(&g)
        #expect(!cf_inflight_admit(&g, 3))
        cf_inflight_done(&g)
        #expect(cf_inflight_admit(&g, 3))
        #expect(cf_inflight_count(&g) == 2)
    }

    @Test func doneNeverGoesNegative() {
        // A late callback from a session that was already reset must not open extra room.
        var g = cf_inflight()
        cf_inflight_submitted(&g)
        cf_inflight_reset(&g)
        cf_inflight_done(&g)
        cf_inflight_done(&g)
        #expect(cf_inflight_count(&g) == 0)
        cf_inflight_submitted(&g)
        #expect(!cf_inflight_admit(&g, 1))
    }

    @Test func wakeCoalesces() {
        var w = cf_wake()
        #expect(cf_wake_arm(&w))      // first producer signals
        #expect(!cf_wake_arm(&w))     // later ones do not, until the sleeper woke
        #expect(!cf_wake_arm(&w))
        cf_wake_clear(&w)
        #expect(cf_wake_arm(&w))
    }
}
