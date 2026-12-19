import Foundation
import Testing
@testable import CamerafySettings

/// Every static setting ID that has ever shipped. Settings are never removed: when a build adds
/// settings, append their IDs here; never delete a line. The test fails if any ID disappears.
let schemaHistory: [String] = [
        "enc.spec.requireHW",
        "enc.spec.enableHW",
        "enc.spec.lowLatencyRC",
        "enc.spec.encoderID",
        "enc.codec",
        "enc.profile",
        "enc.entropy",
        "enc.bitrate1080p60",
        "enc.dataRateFactor",
        "enc.realTime",
        "enc.realTimeInHFR",
        "enc.expectedFrameRate",
        "enc.allowFrameReordering",
        "enc.maxKeyFrameInterval",
        "enc.maxKeyFrameIntervalDuration",
        "enc.prioritizeSpeed",
        "enc.maximizePowerEfficiency",
        "enc.maxFrameDelayCount",
        "enc.targetSlices",
        "enc.colorTags",
        "enc.warmupFrames",
        "enc.setupTimeout",
        "enc.flushEachFrame",
        "enc.allowRefusedFormats",
        "sess.preset",
        "sess.autoWideColor",
        "sess.usesApplicationAudioSession",
        "sess.autoConfigAppAudioSession",
        "sess.multitasking",
        "out.discardLate",
        "out.pixelFormat",
        "out.autoBufferDimensions",
        "out.previewSized",
        "out.queueQoS",
        "conn.stabilization",
        "conn.rotationAngle",
        "conn.mirrored",
        "dev.colorSpace",
        "dev.faceDrivenAE",
        "dev.faceDrivenAF",
        "dev.autoVideoFrameRate",
        "dev.lowLightBoostAuto",
        "dev.videoHDR",
        "dev.gdc",
        "dev.globalToneMapping",
        "dev.subjectAreaMonitoring",
        "dev.focusMode",
        "dev.focusPOI",
        "dev.smoothAutoFocus",
        "dev.afRange",
        "dev.lensPosition",
        "dev.exposureMode",
        "dev.exposurePOI",
        "dev.customExposure",
        "dev.customISO",
        "dev.exposureBias",
        "dev.maxExposureDuration",
        "dev.wbMode",
        "dev.wbTemperature",
        "dev.wbTint",
        "dev.zoom",
        "dev.zoomRampRate",
        "dev.torchMode",
        "dev.torchLevel",
        "dev.frameRateOverride",
        "dev.depthFormat",
        "dev.centerStage",
        "dev.centerStageControlMode",
        "thr.sessionQueueQoS",
        "thr.transportQoS",
        "thr.transportRT",
        "thr.transportPrecedence",
        "thr.captureRT",
        "thr.encoderRT",
        "thr.sendMode",
        "sock.nodelay",
        "sock.sndbuf",
        "sock.rcvbuf",
        "sock.notsentLowat",
        "sock.serviceType",
        "sock.keepalive",
        "sock.keepidle",
        "sock.keepintvl",
        "sock.keepcnt",
        "sock.writeMode",
        "sock.dropToIDRBytes",
        "sock.trafficClass",
        "sock.videoPort",
        "sock.sidebandPort",
        "proto.sei",
        "proto.aud",
        "proto.frameTiming",
        "app.idleTimerDisabled",
        "app.pipAutoStart",
        "app.previewDivisor",
        "app.pipHideControls",
        "app.audioMixWithOthers",
        "app.silentKeepalive",
        "app.pressurePolicy",
        "app.hudStageTable",
        "build.gameMode",
        "build.backgroundModes",
        "build.proMotion",
        "build.increasedMemoryLimit",
        "build.extendedVirtualAddressing",
        "build.multitaskingEntitlement",
        "priv.custom",
        "dev.preferBinned",
        "app.audioSession",
        "app.audioDefaultToSpeaker",
        "app.audioAllowBluetoothA2DP",
        "app.audioAllowBluetoothHFP",
        "app.popOutAudio",
]

@Suite struct SchemaTests {
    @Test func noSettingEverRemoved() {
        let missing = schemaHistory.filter { !StaticSchema.ids.contains($0) }
        #expect(missing.isEmpty, "settings removed from the catalogue: \(missing)")
    }

    @Test func idsAreUnique() {
        let ids = StaticCatalogue.all.map(\.id)
        #expect(ids.count == Set(ids).count)
        #expect(StaticSchema.retired.isDisjoint(with: ids), "a retired ID is back in the catalogue")
    }

    @Test func gatedSettingsDefaultOff() {
        for d in StaticCatalogue.all where d.gate != nil {
            // A gated setting's default must never turn the dangerous thing on.
            if case .set(let v) = d.shipped {
                // Protocol settings ship ON (the known-good wire format); gating guards turning them OFF.
                #expect(d.gate?.kind == .receiverMayMisparse || v == .bool(false) || v == .string("h264"),
                        "\(d.id) ships enabled: \(v)")
            }
        }
    }

    @Test func presetsNeverContainGatedSettings() {
        let byID = Dictionary(uniqueKeysWithValues: StaticCatalogue.all.map { ($0.id, $0) })
        for p in StaticCatalogue.presets {
            for id in p.values.keys {
                #expect(byID[id] != nil, "preset \(p.id) names unknown setting \(id)")
                #expect(byID[id]?.gate == nil, "preset \(p.id) contains gated setting \(id)")
            }
        }
    }
}

@Suite struct StateTests {
    let plain = SettingDescriptor("t.plain", group: "T", title: "plain", kind: .bool, scope: .live)
    let shipped = SettingDescriptor("t.shipped", group: "T", title: "shipped", kind: .int(min: nil, max: nil, unit: nil), scope: .live, shipped: .set(.int(42)))
    let gated = SettingDescriptor("t.gated", group: "T", title: "gated", kind: .bool, scope: .live,
                                  gate: Gate(.hangsThisDevice, "hangs", evidence: "test"))

    @Test func notSetSetUnsupported() {
        let store = SettingsStore(url: nil)
        // Not set: default, nothing applied.
        #expect(store.state(plain) == .notSet)
        #expect(store.shouldApply(plain) == nil)
        #expect(SettingStatus.resolve(store.state(plain), .notApplied) == .notSet)
        // Shipped default applies without an explicit choice.
        #expect(store.state(shipped) == .set(.int(42)))
        #expect(store.shouldApply(shipped) == .int(42))
        // Explicit not-set overrides the shipped default ("do not touch it").
        store.set(shipped, .notSet)
        #expect(store.shouldApply(shipped) == nil)
        store.set(plain, .set(.bool(true)))
        #expect(SettingStatus.resolve(store.state(plain), .applied) == .set(.bool(true)))
        // Unsupported wins over the choice and keeps the error.
        #expect(SettingStatus.resolve(store.state(plain), .unsupported("-12900")) == .unsupported("-12900"))
        #expect(SettingStatus.resolve(store.state(plain), .failed("hung")) == .failedOnDevice("hung"))
    }

    @Test func gatedNeverAutoReappliedAfterFailure() {
        let store = SettingsStore(url: nil)
        #expect(store.shouldApply(gated) == nil)  // off by default
        store.set(gated, .set(.bool(true)))
        #expect(store.shouldApply(gated) == .bool(true))
        store.markFailed(gated.id, "setup hung")
        #expect(store.shouldApply(gated) == nil)  // not re-applied (e.g. on the next launch)
        store.set(gated, .set(.bool(true)))       // the user re-enables it by hand
        #expect(store.shouldApply(gated) == .bool(true))
    }

    @Test func resetNeverEnablesGated() {
        let store = SettingsStore(url: nil)
        store.set(gated, .set(.bool(true)))
        store.set(plain, .set(.bool(true)))
        store.reset()
        #expect(store.shouldApply(gated) == nil)
        #expect(store.state(plain) == .notSet)
        #expect(store.state(shipped) == .set(.int(42)))
    }

    @Test func presetRefusesGatedKeys() {
        let store = SettingsStore(url: nil)
        let all = [plain, shipped, gated]
        let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        let preset = Preset(id: "p", title: "p", info: "", values: ["t.plain": .set(.bool(true)), "t.gated": .set(.bool(true))])
        let diff = store.diff(preset: preset, descriptors: byID)
        #expect(diff.map(\.id).contains("t.plain"))
        let refused = store.apply(preset: preset, descriptors: byID)
        #expect(refused == ["t.gated"])
        #expect(store.shouldApply(gated) == nil)
        #expect(store.state(plain) == .set(.bool(true)))
    }

    @Test func perDeviceKeys() {
        let store = SettingsStore(url: nil)
        let d = SettingDescriptor("t.dev", group: "T", title: "dev", kind: .bool, scope: .live, perDevice: true)
        store.set(d, .set(.bool(true)), device: "camA")
        #expect(store.state(d, device: "camA") == .set(.bool(true)))
        #expect(store.state(d, device: "camB") == .notSet)
    }
}

@Suite struct SimpleSettingsTests {
    let byID = Dictionary(uniqueKeysWithValues: StaticCatalogue.all.map { ($0.id, $0) })

    /// Gated settings may appear, but only off out of the box and with a popup before they turn on.
    @Test func onlyExistingIDsAndGatedOnesAskFirst() {
        for row in SimpleSettings.rows {
            #expect(!row.ids.isEmpty, "row \(row.key) has no settings")
            for id in row.ids {
                #expect(byID[id] != nil, "row \(row.key) names unknown setting \(id)")
                guard let d = byID[id], d.gate != nil else { continue }
                for option in row.options {
                    if option.isShipped {
                        #expect(option.values[id] == nil, "row \(row.key) turns \(id) on out of the box")
                    } else if let target = option.values[id] {
                        #expect(Risks.warning(for: d, target) != nil, "row \(row.key) option \(option.title) sets gated \(id) without a warning")
                    }
                }
            }
            for option in row.options {
                for id in option.values.keys {
                    #expect(row.ids.contains(id), "row \(row.key) option \(option.title) sets \(id) outside the row")
                }
            }
        }
    }

    /// A fresh install must show one real choice selected, never "Custom" and never two matches.
    @Test func exactlyOneShippedOptionPerRow() {
        for row in SimpleSettings.rows {
            let atShipped = row.options.filter { option in
                row.ids.allSatisfy { id in (option.values[id] ?? byID[id]!.shipped) == byID[id]!.shipped }
            }
            #expect(atShipped.count == 1, "row \(row.key) has \(atShipped.count) options equal to the shipped state")
            #expect(row.options.filter(\.isShipped).count == 1, "row \(row.key) needs exactly one out-of-the-box option")
            #expect(!row.options.contains { $0.title == "Default" || $0.title.contains("(default)") }, "row \(row.key) lists a Default entry")
        }
    }

    @Test func presetRowsFollowPresets() {
        #expect(SimpleSettings.preset("maxQuality") != nil)
        #expect(SimpleSettings.preset("lowLatency") != nil)
        let latency = SimpleSettings.rows.first { $0.key == "latency" }
        #expect(latency?.options.first { $0.title == "Lowest" }?.values == SimpleSettings.preset("lowLatency")?.values)
        let quality = SimpleSettings.rows.first { $0.key == "quality" }
        let sharper = quality?.options.first { $0.title == "Sharper" }?.values ?? [:]
        for (id, value) in sharper { #expect(SimpleSettings.preset("maxQuality")?.values[id] == value) }
    }

    @Test func matchShippedOptionAndCustom() {
        let row = SimpleSettings.rows.first { $0.key == "quality" }!
        let shipped: (String) -> SettingState = { self.byID[$0]!.shipped }
        let standard = row.options.firstIndex { $0.title == "Standard" }
        let smoother = row.options.firstIndex { $0.title == "Smoother" }
        #expect(standard != nil && smoother != nil)
        #expect(SimpleSettings.match(row, state: shipped, shipped: shipped) == standard)
        var current: [String: SettingState] = [:]
        let state: (String) -> SettingState = { current[$0] ?? shipped($0) }
        current["enc.bitrate1080p60"] = .set(.int(30_000_000))
        #expect(SimpleSettings.match(row, state: state, shipped: shipped) == smoother)
        current["enc.bitrate1080p60"] = .set(.int(12_345))
        #expect(SimpleSettings.match(row, state: state, shipped: shipped) == nil)
    }
}

@Suite struct PersistenceTests {
    @Test func roundTrip() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("camerafy-settings-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let d = SettingDescriptor("t.x", group: "T", title: "x", kind: .json, scope: .live)
        let s = SettingDescriptor("t.s", group: "T", title: "s", kind: .int(min: nil, max: nil, unit: nil), scope: .live, shipped: .set(.int(1)))
        let value = SettingValue.dict(["period": .int(16667), "preemptible": .bool(true), "list": .list([.double(1.5), .string("a")])])
        do {
            let store = SettingsStore(url: url)
            store.set(d, .set(value))
            store.set(s, .notSet)  // explicit not-set must survive the round trip
            store.markFailed("t.g", "hung")
        }
        let reloaded = SettingsStore(url: url)
        #expect(reloaded.state(d) == .set(value))
        #expect(reloaded.state(s) == .notSet)
        #expect(reloaded.isExplicit(s))
        #expect(reloaded.failure("t.g") == "hung")
    }

    @Test func exportImportKeepsLocalFailures() throws {
        let a = SettingsStore(url: nil)
        let d = SettingDescriptor("t.y", group: "T", title: "y", kind: .bool, scope: .live)
        a.set(d, .set(.bool(true)))
        let data = try a.exportData()
        let b = SettingsStore(url: nil)
        b.markFailed("t.g", "hung here")
        try b.importData(data)
        #expect(b.state(d) == .set(.bool(true)))
        #expect(b.failure("t.g") == "hung here")
    }

    @Test func rejectsNewerSchema() {
        let json = #"{"schemaVersion": 999, "values": {}, "failedOnDevice": {}, "lastResults": {}}"#
        #expect(throws: (any Error).self) { try SettingsStore.decode(Data(json.utf8)) }
    }
}

@Suite struct RiskTests {
    let byID = Dictionary(uniqueKeysWithValues: StaticCatalogue.all.map { ($0.id, $0) })

    @Test func defaultsNeverAsk() {
        for d in StaticCatalogue.all { #expect(Risks.warning(for: d, d.shipped) == nil, "\(d.id)") }
        #expect(byID["enc.bitrate1080p60"]?.shipped == .set(.int(50_000_000)))
        #expect(byID["ll.enabled"]?.shipped == .set(.bool(false)))
    }

    @Test func knownCrashesAsk() {
        let bitrate = byID["enc.bitrate1080p60"]!
        #expect(Risks.warning(for: bitrate, .set(.int(50_000_000))) == nil)
        #expect(Risks.warning(for: bitrate, .set(.int(150_000_000)))?.message.contains("2026-11-11") == true)
        #expect(Risks.warning(for: byID["enc.spec.lowLatencyRC"]!, .set(.bool(true)))?.message.contains("-12912") == true)
        #expect(Risks.warning(for: byID["exp.sensor120"]!, .set(.bool(true))) != nil)
        #expect(Risks.frameRate(120)?.message.contains("2026-11-10") == true)
        #expect(Risks.frameRate(60) == nil)
    }

    @Test func everyGatedSettingAsks() {
        for d in StaticCatalogue.all where d.gate != nil {
            let on: SettingValue
            switch d.kind {
            case .bool: on = .bool(d.shipped.value?.boolValue != true)
            case .choice(let c): on = c.first { $0.value != d.shipped.value }!.value
            default: on = .string("x")
            }
            #expect(Risks.warning(for: d, .set(on)) != nil, "\(d.id)")
        }
    }

    @Test func warningTextHasNoDashesOrEmoji() {
        var texts = [Risks.frameRate(120)!, Risks.bitrate(150_000_000)!]
        for d in StaticCatalogue.all where d.gate != nil {
            if let w = Risks.warning(for: d, .set(.bool(true))) { texts.append(w) }
        }
        for w in texts {
            let all = w.title + " " + w.message
            #expect(!all.contains("\u{2014}") && !all.contains("\u{2013}"), "\(all)")
            #expect(all.unicodeScalars.allSatisfy { !$0.properties.isEmojiPresentation }, "\(all)")
        }
    }

    @Test func failureMarkCanBeCleared() {
        let d = byID["enc.spec.lowLatencyRC"]!
        let store = SettingsStore(url: nil)
        store.set(d, .set(.bool(true)))
        store.markFailed(d.id, "hung")
        #expect(store.shouldApply(d) == nil)
        store.clearFailure(d.id)
        #expect(store.failure(d.id) == nil)
        #expect(store.shouldApply(d) == .bool(true))
    }
}
