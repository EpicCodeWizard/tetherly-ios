@testable import CameraSettings
import Testing

@Suite struct LatencyPolicyTests {
    @Test func encoderGateDefaults() {
        // The default stream has no limit; the profile's switch gives 3; a hand setting wins.
        #expect(EncoderGate.limit(setting: nil, lowLatency: false) == 0)
        #expect(EncoderGate.limit(setting: nil, lowLatency: true) == 3)
        #expect(EncoderGate.limit(setting: 1, lowLatency: true) == 1)
        #expect(EncoderGate.limit(setting: 0, lowLatency: true) == 0)
        #expect(EncoderGate.limit(setting: 99, lowLatency: false) == EncoderGate.maxLimit)
        #expect(EncoderGate.limit(setting: -4, lowLatency: false) == 0)
    }

    @Test func newSettingsAreOffByDefault() {
        let byID = Dictionary(uniqueKeysWithValues: StaticCatalogue.all.map { ($0.id, $0) })
        // Nothing here may change the default stream or the default start-up order.
        #expect(byID["enc.maxInFlight"]?.shipped == .notSet)
        #expect(byID["app.parallelStart"]?.shipped == .notSet)
        // The profile's switch is on while the profile is on, like its other switches.
        #expect(byID["ll.encoderBacklog"]?.shipped == .set(.bool(true)))
        #expect(byID["ll.encoderBacklog"]?.scope == .encoderRebuild)
    }

    @Test func rateCheckPassesAtRate() {
        let w = RateCheck.Window(frames: 595)
        #expect(RateCheck.shortfall(w, seconds: 10, expected: 60) == nil)
        #expect(abs(RateCheck.fps(w, seconds: 10) - 59.5) < 0.001)
        // Unknown expected rate or an empty window says nothing.
        #expect(RateCheck.shortfall(w, seconds: 10, expected: 0) == nil)
        #expect(RateCheck.shortfall(w, seconds: 0, expected: 60) == nil)
    }

    @Test func rateCheckNamesTheCause() {
        let pool = RateCheck.Window(frames: 300, dropLate: 10, dropOutOfBuffers: 290)
        #expect(RateCheck.shortfall(pool, seconds: 10, expected: 60)?.contains("out of buffers") == true)
        let late = RateCheck.Window(frames: 300, dropLate: 290, dropOutOfBuffers: 10)
        #expect(RateCheck.shortfall(late, seconds: 10, expected: 60)?.contains("late") == true)
        let relock = RateCheck.Window(frames: 300, relocks: 1)
        #expect(RateCheck.shortfall(relock, seconds: 10, expected: 60)?.contains("locked again") == true)
        let camera = RateCheck.Window(frames: 300)
        #expect(RateCheck.shortfall(camera, seconds: 10, expected: 60)?.contains("camera itself") == true)
        #expect(RateCheck.shortfall(camera, seconds: 10, expected: 60)?.hasPrefix("delivered 30.0 of 60 fps") == true)
    }
}
