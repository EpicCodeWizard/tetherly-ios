import XCTest
@testable import LinkProbeCore

final class RoundsTests: XCTestCase {
    func testSweepFramesRoundTrip() {
        let w = MeasureFrame.sweepStart(method: "udp", step: 2, kbps: 5000, seq0: 100, count: 400)
        XCTAssertEqual(MeasureFrame.parse(w.text), w)
        XCTAssertEqual(w.text, "P2PW|udp|2|5000|100|400")
        let q = MeasureFrame.sweepQuery(method: "udp", step: 2)
        XCTAssertEqual(MeasureFrame.parse(q.text), q)
        let g = SweepStats(expected: 400, received: 380, owdP50: 12.5, owdP90: 14.25, gapMs: 8, reorder: 3, runs: 7, spanMs: 301.5, bytes: 456000)
        let r = MeasureFrame.sweepReport(method: "udp", step: 2, stats: g)
        XCTAssertEqual(r.text, "P2PG|udp|2|400|380|12.500|14.250|8.000|3|7|301.500|456000")
        XCTAssertEqual(MeasureFrame.parse(r.text), r)
        for f in [w, q, r] { XCTAssertTrue(MeasureFrame.isFrame(Substring(f.text))) }
    }

    func testReceiverReportsLossRunsReorderAndGaps() {
        var rx = SweepRx()
        rx.start(step: 1, seq0: 10, count: 20)
        // sequence 10...29 with 14, 15 and 22 missing, 19 arriving late
        let order = [10, 11, 12, 13, 16, 17, 18, 20, 19, 21, 23, 24, 25, 26, 27, 28, 29]
        for (i, s) in order.enumerated() { rx.add(seq: s, sendMs: 1000 + Double(i), atMs: 1010 + Double(i) * 2 + (i == 8 ? 30 : 0), bytes: 1200) }
        let g = rx.stats(step: 1)
        XCTAssertEqual(g.expected, 20)
        XCTAssertEqual(g.received, 17)
        XCTAssertEqual(g.runs, 2)   // runs {14, 15} and {22}
        XCTAssertEqual(g.reorder, 1)
        XCTAssertEqual(g.bytes, 17 * 1200)
        XCTAssertGreaterThan(g.gapMs, 10)
    }

    func testPlannerClimbsAndStopsAtTheKnee() {
        func step(_ rate: Double, cap: Double) -> SweepStepRecord {
            let sent = 100
            let loss = rate > cap ? 1 - cap / rate : 0
            return SweepStepRecord(rateMbps: rate, sent: sent, received: Int(Double(sent) * (1 - loss)), owdP50: rate > cap ? 28 : 3, owdP90: 5, gapMs: 5, reorderDepth: 0, lossRuns: 0, senderOK: true)
        }
        var done: [SweepStepRecord] = []
        while let r = SweepPlanner.nextRate(done: done, maxRate: 160) { done.append(step(r, cap: 30)); if done.count > 12 { break } }
        XCTAssertEqual(done.first?.rateMbps, 2)
        XCTAssertLessThanOrEqual(done.count, 8)
        XCTAssertTrue(done.contains { $0.rateMbps > 30 })
        XCTAssertLessThan(done.last!.rateMbps, 100)
        // a sender that cannot keep the rate ends the sweep
        var s = step(5, cap: 1000); s.senderOK = false
        XCTAssertNil(SweepPlanner.nextRate(done: [step(2, cap: 1000), s], maxRate: 160))
    }

    func testRoundJSONHasTheFieldsThePCReads() {
        var b = RoundBuilder()
        b.idle = [5.1, 5.3]; b.goodputMbps = 93.1; b.steps = [SweepStepRecord(rateMbps: 10, sent: 100, received: 99, owdP50: 3, owdP90: 4, gapMs: 6, reorderDepth: 1, lossRuns: 1, senderOK: true)]
        let j = b.json
        XCTAssertEqual(j["goodput_mbps"]?.double, 93.1)
        XCTAssertEqual(j["steps"]?.array?.count, 1)
        XCTAssertEqual(j["steps"]?.array?.first?["sender_ok"]?.bool, true)
        XCTAssertEqual(j["idle"]?.array?.count, 2)
    }

    func testMeasureMessageCarriesTheRound() {
        let m = LinkMessage.measure(method: "tcp", set: .diff, secs: 4, round: 2)
        XCTAssertEqual(LinkMessage.parse(m.line), m)
        XCTAssertEqual(LinkMessage.parse(#"{"t":"measure","method":"tcp","secs":5}"#), .measure(method: "tcp", set: nil, secs: 5, round: nil))
    }
}
