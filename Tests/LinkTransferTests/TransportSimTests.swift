import XCTest
@testable import LinkTransfer

final class TransportSimTests: XCTestCase {
    struct Out { var ok: Bool; var secs: Double; var mbps: Double; var stats: BulkStats }

    func run(_ cfg: SimCfg, size: Int, params: BulkParams = BulkParams(), limit: Double = 120) -> Out {
        let data = randomData(size, seed: 42)
        let sim = Sim(cfg)
        let tx = BulkSender(xfer: 7, data: data, params: params)
        let rx = BulkReceiver()
        var got = [[UInt8]?](repeating: nil, count: tx.progress.total)
        let t = runPair(sim, tx, rx, limit: limit, done: { tx.isComplete && rx.isComplete }, hook: { _ in
            for (c, d) in rx.popChunks() { got[Int(c)] = d }
        })
        var ok = rx.isComplete && tx.isComplete
        var out: [UInt8] = []
        for g in got { if let g = g { out += g } else { ok = false } }
        ok = ok && out == data
        return Out(ok: ok, secs: t, mbps: Double(size) * 8 / t / 1e6, stats: tx.stats)
    }

    func testCleanPathReachesMostOfTheCapacity() {
        let o = run(SimCfg(rateMbps: 50, delayMs: 10), size: 4 << 20, limit: 60)
        XCTAssertTrue(o.ok)
        XCTAssertGreaterThan(o.mbps, 25, "\(o.mbps)")
    }

    func testByteExactUnderRandomLoss1To50Percent() {
        for (loss, minMbps) in [(0.01, 18.0), (0.05, 15.0), (0.10, 13.0), (0.20, 9.0), (0.35, 5.0), (0.50, 3.0)] {
            let o = run(SimCfg(rateMbps: 30, delayMs: 8, loss: loss, seed: 3), size: 1 << 20)
            XCTAssertTrue(o.ok, "loss \(loss) not byte exact")
            XCTAssertGreaterThan(o.mbps, minMbps, "loss \(loss): \(o.mbps) Mbit/s")
        }
    }

    func testByteExactUnderBurstyLossAndReordering() {
        for pgb in [0.2 * 0.1 / 0.9, 0.2 * 0.3 / 0.7] {
            let o = run(SimCfg(rateMbps: 30, delayMs: 8, ge: (pgb, 0.2, 1.0), reorder: 0.02, seed: 5), size: 1 << 20)
            XCTAssertTrue(o.ok)
            XCTAssertGreaterThan(o.mbps, 2)
        }
    }

    func testSurvivesABlackoutAndLostAcks() {
        let o = run(SimCfg(rateMbps: 40, delayMs: 6, loss: 0.02, ackLoss: 0.3, blackout: (0.4, 1.0), seed: 9), size: 4 << 20)
        XCTAssertTrue(o.ok)
    }

    func testGoodputApproachesTheModelsPrediction() {
        for (cap, loss) in [(40.0, 0.03), (40.0, 0.12)] {
            let o = run(SimCfg(rateMbps: cap, delayMs: 8, loss: loss, seed: 21), size: 5 << 20)
            var p = PathModel(reliable: false, capMbps: cap, rtt: Rtt(n: 400, p50: 17, p99: 24))
            p.loss = loss; p.conf = 0.95; p.matched = true
            let predicted = evaluate(p, StreamSpec.defaultFor(.bulk)).mbps
            XCTAssertTrue(o.ok)
            XCTAssertGreaterThan(o.mbps, 0.5 * predicted, "sim \(o.mbps) model \(predicted)")
            XCTAssertLessThan(o.mbps, 1.1 * predicted, "sim \(o.mbps) model \(predicted)")
        }
    }

    func testResumeAfterAPathSwitchDoesNotResendFinishedChunks() {
        let data = randomData(4 << 20, seed: 77)
        let sim = Sim(SimCfg(rateMbps: 40, delayMs: 6, loss: 0.03, seed: 13))
        let tx = BulkSender(xfer: 5, data: data)
        let rx = BulkReceiver()
        var got = [[UInt8]?](repeating: nil, count: tx.progress.total)
        let n = got.count
        runPair(sim, tx, rx, limit: 60, done: { rx.progress.done * 10 >= n * 4 }, hook: { _ in for (c, d) in rx.popChunks() { got[Int(c)] = d } })
        let sentBefore = tx.stats.packetsSent
        let sim2 = Sim(SimCfg(rateMbps: 60, delayMs: 3, loss: 0.06, seed: 14))
        sim2.now = sim.now
        tx.pathChanged(now: sim.now, newCap: .infinity)
        runPair(sim2, tx, rx, limit: 120, done: { tx.isComplete && rx.isComplete }, hook: { _ in for (c, d) in rx.popChunks() { got[Int(c)] = d } })
        XCTAssertEqual(got.compactMap { $0 }.joined().map { $0 }, data)
        let total = (Double(data.count) / 1160).rounded(.up)
        XCTAssertLessThan(Double(tx.stats.packetsSent - sentBefore), total * 0.8)
    }

    func testResumeFromSavedReceiverStateInANewConnection() {
        let data = randomData(2 << 20, seed: 78)
        let sim = Sim(SimCfg(rateMbps: 40, delayMs: 6, loss: 0.02, seed: 15))
        let tx = BulkSender(xfer: 6, data: data)
        let rx = BulkReceiver()
        var got = [[UInt8]?](repeating: nil, count: tx.progress.total)
        let n = got.count
        runPair(sim, tx, rx, limit: 60, done: { rx.progress.done * 2 >= n }, hook: { _ in for (c, d) in rx.popChunks() { got[Int(c)] = d } })
        let saved = rx.exportState()!
        let sim2 = Sim(SimCfg(rateMbps: 40, delayMs: 6, loss: 0.02, seed: 16))
        let tx2 = BulkSender(xfer: 6, data: data)
        let rx2 = BulkReceiver(resume: saved)
        runPair(sim2, tx2, rx2, limit: 120, done: { tx2.isComplete && rx2.isComplete }, hook: { _ in for (c, d) in rx2.popChunks() { got[Int(c)] = d } })
        XCTAssertEqual(got.compactMap { $0 }.joined().map { $0 }, data)
        XCTAssertLessThan(Double(tx2.stats.packetsSent), (Double(data.count) / 1160).rounded(.up) * 0.75)
    }

    // MARK: live

    final class Cam: Endpoint {
        let tx: LiveSender
        var next = 0.2, fps = 60.0, bitrate: Double, follow: Bool, end: Double, n = 0
        init(_ tx: LiveSender, bitrate: Double, follow: Bool, end: Double) { self.tx = tx; self.bitrate = bitrate; self.follow = follow; self.end = end }
        func pollTransmit(_ now: Double) -> [UInt8]? {
            while now >= next && next < end {
                if follow { bitrate = tx.recommendedBitrate }
                let key = n % 120 == 0 || tx.takeKeyframeRequest()
                let bytes = Int(bitrate / fps / 8 * (key ? 1.5 : 1))
                tx.sendFrame(now: now, data: (0..<bytes).map { UInt8(truncatingIfNeeded: $0 ^ n) }, key: key)
                n += 1
                next += 1 / fps
            }
            return tx.pollTransmit(now)
        }
        func onDatagram(_ now: Double, _ d: [UInt8]) { tx.onDatagram(now, d) }
        func nextWakeup(_ now: Double) -> Double? { [next < end ? next : nil, tx.nextWakeup(now)].compactMap { $0 }.min() }
        func onTimeout(_ now: Double) {}
    }

    func live(_ cfg: SimCfg, _ lc: LiveConfig, bitrate: Double, secs: Double, follow: Bool = false) -> (cam: Cam, rx: LiveReceiver, events: [(Double, LiveEvent)]) {
        let sim = Sim(cfg)
        let cam = Cam(LiveSender(lc), bitrate: bitrate, follow: follow, end: secs)
        let rx = LiveReceiver(lc)
        var events: [(Double, LiveEvent)] = []
        runPair(sim, cam, rx, limit: secs + 0.5, done: { false }, hook: { now in for e in rx.popEvents() { events.append((now, e)) } })
        return (cam, rx, events)
    }

    func frames(_ e: [(Double, LiveEvent)]) -> Int { e.filter { if case .frame = $0.1 { return true } else { return false } }.count }

    func testNackIsUsedOnlyWhenTheRepairFitsTheDeadline() {
        var lc = LiveConfig()
        lc.deadlineMs = 60; lc.fecRatio = 0; lc.adaptFec = false
        let near = live(SimCfg(rateMbps: 100, delayMs: 6, loss: 0.03, seed: 6), lc, bitrate: 8e6, secs: 6)
        let far = live(SimCfg(rateMbps: 100, delayMs: 50, loss: 0.03, seed: 6), lc, bitrate: 8e6, secs: 6)
        XCTAssertGreaterThan(near.rx.stats.nacksSent, 10)
        XCTAssertGreaterThan(Double(frames(near.events)), 0.97 * Double(near.cam.n))
        XCTAssertEqual(far.rx.stats.nacksSent, 0, "an RTT of 100 ms cannot fit a repair in 60 ms")
        XCTAssertLessThan(Double(frames(far.events)), 0.95 * Double(far.cam.n))
    }

    func testUnrecoverableLossAsksForAKeyframeAndNoFrameIsLate() {
        var lc = LiveConfig()
        lc.deadlineMs = 60; lc.fecRatio = 0.1
        let r = live(SimCfg(rateMbps: 100, delayMs: 5, blackout: (2.0, 0.15), seed: 8), lc, bitrate: 10e6, secs: 5)
        let dropped = r.events.filter { if case .dropped = $0.1 { return true } else { return false } }.count
        XCTAssertGreaterThanOrEqual(dropped, 5)
        XCTAssertGreaterThanOrEqual(r.rx.stats.keyreqs, 1)
        for (_, e) in r.events { if case .frame(_, _, _, let lat) = e { XCTAssertLessThanOrEqual(lat, 60.5) } }
        XCTAssertTrue(r.events.contains { $0.0 > 3.0 && { if case .frame = $0.1 { return true } else { return false } }($0) })
    }

    func testBitrateRecommendationTracksABottleneck() {
        var lc = LiveConfig()
        lc.deadlineMs = 80; lc.startBps = 40e6; lc.maxBps = 60e6; lc.fecRatio = 0.05
        let r = live(SimCfg(rateMbps: 20, queueMs: 30, delayMs: 8, jitterMs: 0.3, seed: 12), lc, bitrate: 40e6, secs: 14, follow: true)
        let last = r.events.filter { $0.0 > 9 }
        let ok = frames(last)
        let rate = r.cam.tx.recommendedBitrate / 1e6
        XCTAssertLessThan(rate, 24); XCTAssertGreaterThan(rate, 8)
        XCTAssertGreaterThan(Double(ok), 0.85 * Double(last.count))
    }

    // MARK: stream

    func testStreamTransferVerifiesAndRefetchesOnlyTheFlippedChunk() {
        let data = randomData(1 << 20, seed: 3)
        let tx = StreamSender(xfer: 1, data: data, chunk: 64 * 1024)
        let rx = StreamReceiver()
        var flipped = false
        for _ in 0..<1000 {
            var w = tx.pollBytes(max: 1 << 20)
            if !flipped && w.count > 1100 { w[1000] ^= 1; flipped = true }
            var i = 0
            while i < w.count { rx.onBytes(Array(w[i..<Swift.min(i + 777, w.count)])); i += 777 }
            tx.onBytes(rx.pollBytes())
            if tx.complete { break }
        }
        XCTAssertTrue(tx.complete && rx.complete)
        XCTAssertEqual(rx.badChunks, 1)
        XCTAssertEqual(tx.resent, 1)
        var got = [[UInt8]?](repeating: nil, count: 16)
        for (c, d) in rx.popChunks() { got[Int(c)] = d }
        XCTAssertEqual(got.compactMap { $0 }.joined().map { $0 }, data)
    }

    func testStaleQueueDropsOldFramesAndKeepsKeyframes() {
        let q = StaleQueue(maxBytes: 10_000, deadline: 0.06)
        q.push(now: 0, key: true, data: [UInt8](repeating: 0, count: 4000))
        for i in 1..<6 { q.push(now: Double(i) * 0.016, key: false, data: [UInt8](repeating: UInt8(i), count: 4000)) }
        XCTAssertGreaterThanOrEqual(q.dropped, 3)
        XCTAssertNotNil(q.pop(now: 0.1))
        q.push(now: 1.0, key: false, data: [1])
        XCTAssertNil(q.pop(now: 1.5))
    }
}
