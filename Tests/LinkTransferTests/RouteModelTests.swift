import XCTest
@testable import LinkTransfer

final class RouteModelTests: XCTestCase {
    func plan(_ sc: [String: Any]) -> LinkPlan {
        let cands = (sc["paths"] as! [[String: Any]]).map { p -> PathCandidate in
            PathCandidate(key: p["key"] as! String, model: pathModel(from: Measured(json: p["m"] as! [String: Any])), group: "wifi")
        }
        return buildPlan(cands, specs: defaultSpecs())
    }

    var scenarios: [[String: Any]] { Vectors.json("linkplan/golden.json")["scenarios"] as! [[String: Any]] }

    func testGoldenScenariosPickWhatTheModelExpects() {
        for sc in scenarios {
            let name = sc["name"] as! String
            let plan = plan(sc)
            for (cls, want) in sc["expect"] as! [String: String] {
                let pick = plan.pick(TrafficClass(rawValue: cls)!)!
                if want == "model" {
                    XCTAssertTrue(pick.reason.contains("p99"), "\(name) \(cls): \(pick.reason)")
                } else {
                    XCTAssertEqual(pick.primary, want, "\(name) \(cls): \(pick.reason)")
                }
            }
            if let r = sc["bulk_recovery"] as? [String: Any] {
                let rec = plan.pick(.bulk)!.recovery
                XCTAssertEqual(rec.mode, r["mode"] as? String)
                XCTAssertEqual(rec.nack, r["nack"] as? Bool)
                XCTAssertGreaterThanOrEqual(rec.fecRatio, r["fec_min"] as! Double)
            }
            if let r = sc["video_recovery"] as? [String: Any] {
                let rec = plan.pick(.liveVideo)!.recovery
                XCTAssertEqual(rec.mode, r["mode"] as? String)
                XCTAssertGreaterThanOrEqual(rec.fecRatio, r["fec_min"] as! Double)
            }
        }
    }

    /// The Swift model gives the numbers the Rust model wrote into vectors.json.
    func testSwiftMatchesTheRustModelNumbers() {
        let plans = Vectors.json("linkxfer/vectors.json")["plans"] as! [[String: Any]]
        XCTAssertEqual(plans.count, scenarios.count)
        for (sc, want) in zip(scenarios, plans) {
            let name = sc["name"] as! String
            let got = plan(sc)
            for p in want["picks"] as! [[String: Any]] {
                let cls = TrafficClass(rawValue: p["class"] as! String)!
                let g = got.pick(cls)!
                XCTAssertEqual(g.primary, p["primary"] as? String, "\(name) \(cls)")
                XCTAssertEqual(g.score, p["score"] as! Double, accuracy: 2e-4, "\(name) \(cls) score")
                XCTAssertEqual(g.raw, p["raw"] as! Double, accuracy: 2e-4, "\(name) \(cls) raw")
                XCTAssertEqual(g.mbps, p["mbps"] as! Double, accuracy: 2e-3 * Swift.max(1, g.mbps), "\(name) \(cls) mbps")
                XCTAssertEqual(g.recovery.copies, p["copies"] as? Int)
                XCTAssertEqual(g.recovery.nack, p["nack"] as? Bool)
                XCTAssertEqual(g.recovery.mode, p["mode"] as? String)
                XCTAssertEqual(g.recovery.fecRatio, p["fec"] as! Double, accuracy: 2e-4)
            }
            let mp = (want["multipath"] as? [String]) ?? []
            XCTAssertEqual(got.multipath?.paths.map { $0.key } ?? [], mp, name)
        }
    }

    func testTheCameraIsNeverCarriedOnA1_5MbitPathWhenAFastPathExists() {
        for sc in scenarios.prefix(2) {
            let v = plan(sc).pick(.liveVideo)!
            XCTAssertFalse(v.primary.contains("webrtc"), v.reason)
            XCTAssertGreaterThan(v.recovery.bitrateMbps, 20)
        }
    }

    func testOneUsablePathIsUsedThroughTheModel() {
        let m = Measured(json: ((scenarios[0]["paths"] as! [[String: Any]])[3]["m"] as! [String: Any]))
        let p = buildPlan([PathCandidate(key: "diff:webrtcu", model: pathModel(from: m))], specs: defaultSpecs())
        XCTAssertTrue(p.picks.allSatisfy { $0.primary == "diff:webrtcu" })
        XCTAssertLessThan(p.pick(.liveVideo)!.recovery.bitrateMbps, 10)
    }

    func testHysteresisKeepsTheIncumbentOnANearTie() {
        func cand(_ key: String, _ mbps: Double) -> PathCandidate {
            var m = Measured(); m.reliable = true; m.mbps = mbps; m.rttP50 = 10; m.rttP99 = 30; m.jitter = 1; m.rttSamples = 100; m.secs = 5
            return PathCandidate(key: key, model: pathModel(from: m))
        }
        let first = buildPlan([cand("same:tcp", 90), cand("same:tls", 92)], specs: defaultSpecs())
        let winner = first.pick(.bulk)!.primary
        let other = winner == "same:tcp" ? "same:tls" : "same:tcp"
        let again = buildPlan([cand(winner, 90), cand(other, 94)], specs: defaultSpecs(), incumbent: first)
        XCTAssertEqual(again.pick(.bulk)!.primary, winner)
    }
}
