import CamerafySettings
import Foundation
import Testing

@Suite struct LowLatencySettingsTests {
    @Test func profileIsOffByDefault() {
        let byID = Dictionary(uniqueKeysWithValues: StaticCatalogue.all.map { ($0.id, $0) })
        #expect(byID["ll.enabled"]?.shipped == .set(.bool(false)))
        #expect(byID["ll.bitrate"]?.shipped == .set(.int(14_000_000)))
        #expect(byID["exp.sensor120"]?.shipped == .notSet)
        #expect(byID["exp.sensor120"]?.gate != nil)
        #expect(byID["ll.codec"]?.gate?.kind == .receiverMayMisparse)
        // No preset turns the profile or the experimental switch on.
        for p in StaticCatalogue.presets {
            #expect(p.values["ll.enabled"] == nil && p.values["exp.sensor120"] == nil)
        }
    }

    @Test func frameRateSettingsReachTheFullRange() {
        for d in StaticCatalogue.all where FrameRateLimits.frameRateIDs.contains(d.id) {
            if case .double(_, let mx, _) = d.kind { #expect(mx == FrameRateLimits.maxFPS) }
            // the default never asks for more than 60
            #expect((d.shipped.value?.doubleValue ?? 0) <= FrameRateLimits.safeFPS)
        }
    }

    @Test func storedRatesAbove60AreKept() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ll-keep-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = SettingsFile(values: [
            "enc.expectedFrameRate": .set(.double(120)),
            "dev.frameRateOverride|cam1": .set(.double(240)),
            "vt.ExpectedFrameRate": .set(.int(120)),
            "enc.bitrate1080p60": .set(.int(150_000_000)),
        ])
        try JSONEncoder().encode(file).write(to: url)
        #expect(SettingsStore(url: url).snapshot().values == file.values)
    }

    @Test func settingAbove60IsKeptAndAsksFirst() {
        let d = StaticCatalogue.all.first { $0.id == "enc.expectedFrameRate" }!
        let store = SettingsStore(url: nil)
        store.set(d, .set(.double(120)))
        #expect(store.state(d) == .set(.double(120)))
        #expect(Risks.warning(for: d, .set(.double(120)))?.message.contains("2026-11-10") == true)
        #expect(Risks.warning(for: d, .set(.double(60))) == nil)
    }

    @Test func simpleScreenHasTheProfileToggle() {
        let row = SimpleSettings.rows.first { $0.key == "lowLatencyProfile" }
        #expect(row?.isToggle == true)
        #expect(row?.ids == ["ll.enabled"])
    }
}
