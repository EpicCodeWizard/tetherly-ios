import Foundation
import Testing
@testable import MicrophoneSettings

/// Every static setting ID that has ever shipped. Settings are never removed: when a build adds
/// settings, append their IDs here; never delete a line. The test fails if any ID disappears.
let schemaHistory: [String] = [
    "sess.category", "sess.mode", "sess.mixWithOthers", "sess.duckOthers", "sess.interruptSpokenAudioAndMix",
    "sess.allowBluetoothHFP", "sess.allowBluetoothA2DP", "sess.allowAirPlay", "sess.defaultToSpeaker",
    "sess.overrideMutedMicInterruption", "sess.sampleRate", "sess.ioBufferDuration", "sess.inputGain",
    "sess.inputOrientation", "sess.allowHaptics", "sess.noSystemAlertInterruptions", "sess.interruptOnRouteDisconnect",
    "sess.aggregatedIO", "sess.echoCancelledInput",
    "in.port", "in.dataSource", "in.polarPattern",
    "fmt.sampleFormat", "fmt.channels",
    "unit.type", "unit.vpBypass", "unit.vpAGC", "unit.vpMuteOutput", "unit.maxFramesPerSlice",
    "sock.nodelay", "sock.sndbuf", "sock.notsentLowat", "sock.serviceType", "sock.sendMode", "proto.stats",
    "thr.transportQoS", "thr.senderWorkgroup", "thr.senderComputationUs",
    "app.idleTimerDisabled", "app.backgroundCapture", "app.liveMeter", "app.hudStageTable", "app.restartOnRouteChange",
    "sock.queueWhenBlocked", "app.keepUnitWarm",
    "build.backgroundModes",
]

private var byID: [String: SettingDescriptor] { Dictionary(uniqueKeysWithValues: StaticCatalogue.all.map { ($0.id, $0) }) }

@Suite struct SchemaTests {
    @Test func noSettingEverRemoved() {
        let missing = Set(schemaHistory).subtracting(StaticSchema.ids)
        #expect(missing.isEmpty, "removed settings: \(missing.sorted())")
    }

    @Test func idsAreUnique() {
        #expect(StaticCatalogue.all.count == StaticSchema.ids.count)
    }

    @Test func gatedSettingsShipOff() {
        for d in StaticCatalogue.all where d.gate != nil { #expect(d.shipped == .notSet, "\(d.id)") }
    }

    @Test func choiceDefaultsAreChoices() {
        for d in StaticCatalogue.all {
            guard case .choice(let c) = d.kind, let v = d.shipped.value else { continue }
            #expect(c.contains { $0.value == v }, "\(d.id) shipped \(v) is not one of its choices")
        }
    }

    @Test func presetsNameRealUngatedSettings() {
        let all = byID
        for p in StaticCatalogue.presets {
            for id in p.values.keys {
                #expect(all[id] != nil, "\(p.id) names unknown \(id)")
                #expect(all[id]?.gate == nil, "\(p.id) names gated \(id)")
            }
        }
    }
}

@Suite struct SimpleSettingsTests {
    @Test func rowsNameRealUngatedSettings() {
        let all = byID
        for row in SimpleSettings.rows {
            for id in row.ids {
                #expect(all[id] != nil, "\(row.key) names unknown \(id)")
                #expect(all[id]?.gate == nil, "\(row.key) names gated \(id)")
            }
        }
    }

    @Test func exactlyOneShippedOptionPerRow() {
        for row in SimpleSettings.rows {
            #expect(row.options.filter(\.isShipped).count == 1, "\(row.key)")
        }
    }

    @Test func freshInstallMatchesShippedOption() {
        let all = byID
        for row in SimpleSettings.rows {
            let shipped: (String) -> SettingState = { all[$0]?.shipped ?? .notSet }
            let i = SimpleSettings.match(row, state: shipped, shipped: shipped)
            #expect(i != nil && row.options[i!].isShipped, "\(row.key)")
        }
    }

    @Test func optionsAreDistinct() {
        let all = byID
        for row in SimpleSettings.rows {
            let shipped: (String) -> SettingState = { all[$0]?.shipped ?? .notSet }
            for (i, o) in row.options.enumerated() {
                let state: (String) -> SettingState = { o.values[$0] ?? shipped($0) }
                #expect(SimpleSettings.match(row, state: state, shipped: shipped) == i, "\(row.key) option \(o.title)")
            }
        }
    }
}

@Suite struct StoreTests {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("microphone-\(UUID().uuidString).json")
    }

    @Test func defaultsAndExplicitChoices() {
        let store = SettingsStore(url: nil)
        let d = byID["sess.sampleRate"]!
        #expect(store.state(d) == .set(.double(48000)))
        store.set(d, .notSet)
        #expect(store.state(d) == .notSet && store.isExplicit(d))
        store.clear(d)
        #expect(store.state(d) == .set(.double(48000)) && !store.isExplicit(d))
    }

    @Test func gatedNeedsExplicitAndNoFailure() {
        let store = SettingsStore(url: nil)
        let d = byID["thr.senderComputationUs"]!
        #expect(store.shouldApply(d) == nil)
        store.set(d, .set(.int(300)))
        #expect(store.shouldApply(d) == .int(300))
        store.markFailed(d.id, "demoted")
        #expect(store.shouldApply(d) == nil)
        store.set(d, .set(.int(200)))
        #expect(store.shouldApply(d) == .int(200))
    }

    @Test func persistsAndImports() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let a = SettingsStore(url: url)
        a.set(byID["fmt.channels"]!, .set(.int(2)))
        let b = SettingsStore(url: url)
        #expect(b.state(byID["fmt.channels"]!) == .set(.int(2)))
        let exported = try b.exportData()
        let c = SettingsStore(url: nil)
        c.markFailed("thr.senderComputationUs", "here")
        try c.importData(exported)
        #expect(c.state(byID["fmt.channels"]!) == .set(.int(2)))
        #expect(c.failure("thr.senderComputationUs") == "here")
    }

    @Test func presetRefusesGated() {
        let store = SettingsStore(url: nil)
        let p = Preset(id: "x", title: "x", info: "", values: ["thr.senderComputationUs": .set(.int(1)), "fmt.channels": .set(.int(2))])
        let refused = store.apply(preset: p, descriptors: byID)
        #expect(refused == ["thr.senderComputationUs"])
        #expect(store.state(byID["fmt.channels"]!) == .set(.int(2)))
    }

    @Test func newerFileRejected() {
        let data = Data(#"{"schemaVersion":99,"values":{},"failedOnDevice":{},"lastResults":{}}"#.utf8)
        #expect(throws: (any Error).self) { try SettingsStore.decode(data) }
    }
}

@Suite struct RiskTests {
    @Test func gatedAsksAndDefaultsDoNot() {
        for d in StaticCatalogue.all { #expect(Risks.warning(for: d, d.shipped) == nil, "\(d.id)") }
        #expect(Risks.warning(for: byID["thr.senderComputationUs"]!, .set(.int(500))) != nil)
        #expect(Risks.warning(for: byID["sock.sndbuf"]!, .set(.int(65536))) == nil)
    }

    @Test func failureMarkCanBeCleared() {
        let d = byID["thr.senderComputationUs"]!
        let store = SettingsStore(url: nil)
        store.set(d, .set(.int(500)))
        store.markFailed(d.id, "demoted")
        #expect(store.shouldApply(d) == nil)
        store.clearFailure(d.id)
        #expect(store.shouldApply(d) == .int(500))
    }
}
