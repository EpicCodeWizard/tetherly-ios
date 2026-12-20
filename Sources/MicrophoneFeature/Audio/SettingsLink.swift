import AVFoundation
import MicrophoneSettings
import CoreFoundation
import DataLink
import Foundation

/// Serves "microphone-settings": the PC's microphone window reads and changes this app's settings.
/// One JSON request line, one JSON answer line, per channel. Registered at launch, so settings can
/// change while the microphone is off; they apply when it runs. Risky choices come back as `confirm`
/// until the request says `confirmed`, so the PC asks first, as this app's own screen does.
///
/// Requests: `{op: "get", dev}`, `{op: "row", key, option, confirmed?, dev}`,
/// `{op: "set", id, value (null: default), confirmed?, dev}`, `{op: "clearFailure", id, dev}`,
/// `{op: "reset", dev}`. Answer: `{ok, running, rows, settings?, inputs?, values?}` or `{ok: false, error}`
/// or `{ok: false, confirm: {title, message}}`. With `catalog: true` the answer carries `inputs {ports,
/// granted?}` and `values` (in.port, in.dataSource, in.polarPattern, fmt.channels, fmt.sampleFormat,
/// sess.sampleRate; choices as their index, null when not set). Those keys change through `set`.
enum MicSettingsLink {
    static let service = "microphone-settings"

    static func register() {
        DataLink.shared.register(service, highBandwidth: false) { ch in
            await serve(ch)
        }
    }

    private static func serve(_ ch: DataChannel) async {
        var buf = Data()
        do {
            while let d = try await ch.receive() {
                buf.append(d)
                if let nl = buf.firstIndex(of: 0x0A) {
                    let line = Data(buf[buf.startIndex..<nl])
                    // encoded on the main actor: the dictionary is not Sendable, Data is
                    var out = await MainActor.run {
                        (try? JSONSerialization.data(withJSONObject: handle(line))) ?? Data(#"{"ok":false,"error":"encode"}"#.utf8)
                    }
                    out.append(0x0A)
                    try await ch.send(out)
                    // the PC closes once it has the line
                    while try await ch.receive() != nil {}
                    break
                }
                if buf.count > 1 << 20 { break }
            }
        } catch {}
        ch.close()
    }

    // MARK: Requests

    @MainActor static func handle(_ line: Data) -> [String: Any] {
        guard let req = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let op = req["op"] as? String else { return fail("bad request") }
        let engine = SettingsEngine.shared
        let module = MicrophoneModule.shared
        let model: AppModel? = module.isRunning ? module.model : nil
        let confirmed = req["confirmed"] as? Bool ?? false
        switch op {
        case "get":
            break
        case "row":
            guard let key = req["key"] as? String, let i = (req["option"] as? NSNumber)?.intValue,
                  let row = SimpleSettings.rows.first(where: { $0.key == key }), row.options.indices.contains(i)
            else { return fail("unknown option") }
            if !confirmed, let w = optionRisk(row, i) { return confirm(w) }
            let option = row.options[i]
            var changed: [SettingDescriptor] = []
            for id in row.ids {
                guard let d = engine.descriptor(id) else { continue }
                let target = option.values[id]
                engine.setQuietly(d, to: target == nil || target == d.shipped ? nil : target)
                changed.append(d)
            }
            model?.settingsChanged(changed)
        case "set":
            guard let id = req["id"] as? String, let d = engine.descriptor(id) else { return fail("unknown setting") }
            if d.scope == .readOnly || d.scope == .unavailable { return fail("\(d.title) cannot be changed") }
            var target: SettingState?
            if let raw = req["value"], !(raw is NSNull) {
                guard let v = settingValue(raw, for: d) else { return fail("not a valid value for \(d.title)") }
                target = .set(v)
            }
            if !confirmed, let t = target, let w = Risks.warning(for: d, t) { return confirm(w) }
            engine.setQuietly(d, to: target == d.shipped ? nil : target)
            model?.settingsChanged([d])
        case "clearFailure":
            guard let id = req["id"] as? String else { return fail("unknown setting") }
            engine.store.clearFailure(id)
        case "reset":
            engine.resetAll()
            model?.settingsBulkChanged()
        default:
            return fail("unknown request")
        }
        var out = snapshot(dev: req["dev"] as? Bool ?? false, model: model)
        if req["catalog"] as? Bool == true {
            out["inputs"] = inputs(model: model)
            out["values"] = values()
        }
        return out
    }

    static let valueIDs = ["in.port", "in.dataSource", "in.polarPattern", "fmt.channels", "fmt.sampleFormat", "sess.sampleRate"]

    @MainActor private static func values() -> [String: Any] {
        let engine = SettingsEngine.shared
        var out: [String: Any] = [:]
        for id in valueIDs {
            guard let d = engine.descriptor(id) else { continue }
            out[id] = jsonValue(engine.store.state(d).value, d.kind)
        }
        return out
    }

    /// The session's inputs as iOS lists them. Read only: the session is configured by AudioEngine
    /// alone, so nothing here changes its category or activation.
    @MainActor private static func inputs(model: AppModel?) -> [String: Any] {
        let ports = InputCatalog.probe().map { i -> [String: Any] in
            let sources = i.dataSources.map { d -> [String: Any] in
                ["id": d.id, "name": d.name, "location": d.location, "orientation": d.orientation,
                 "patterns": d.supportedPatterns, "selected": i.selectedDataSource == d.id]
            }
            return ["id": i.id, "name": i.name, "type": i.type, "channels": i.channels, "current": i.isCurrent, "dataSources": sources]
        }
        var out: [String: Any] = ["ports": ports]
        if let st = model?.engineState, st.running, st.sampleRate > 0 {
            out["granted"] = ["sampleRate": st.sampleRate, "channels": st.channels] as [String: Any]
        }
        return out
    }

    private static func fail(_ why: String) -> [String: Any] { ["ok": false, "error": why] }

    private static func confirm(_ w: RiskWarning) -> [String: Any] {
        ["ok": false, "confirm": ["title": w.title, "message": w.message]]
    }

    @MainActor private static func optionRisk(_ row: SimpleRow, _ index: Int) -> RiskWarning? {
        let engine = SettingsEngine.shared
        for (id, target) in row.options[index].values.sorted(by: { $0.key < $1.key }) {
            if let d = engine.descriptor(id), let w = Risks.warning(for: d, target) { return w }
        }
        return nil
    }

    // MARK: Answer

    @MainActor private static func snapshot(dev: Bool, model: AppModel?) -> [String: Any] {
        let engine = SettingsEngine.shared
        func state(_ id: String) -> SettingState {
            guard let d = engine.descriptor(id) else { return .notSet }
            return engine.store.state(d)
        }
        var rows: [[String: Any]] = []
        for row in SimpleSettings.rows {
            if row.key == "gain", let m = model, !m.engineState.gainSettable { continue }
            let unsupported = row.ids.allSatisfy { id in
                guard let d = engine.descriptor(id) else { return true }
                if case .unsupported = SettingStatus.resolve(state(id), engine.store.result(id)) { return true }
                return d.scope == .unavailable
            }
            if unsupported { continue }
            let current = SimpleSettings.match(row, state: state, shipped: { engine.descriptor($0)?.shipped ?? .notSet })
            var r: [String: Any] = [
                "key": row.key, "section": row.section, "title": row.title, "toggle": row.isToggle,
                "current": current ?? -1,
                "options": row.options.indices.map { i -> [String: Any] in
                    var o: [String: Any] = ["title": row.options[i].title]
                    if let w = optionRisk(row, i) { o["risk"] = ["title": w.title, "message": w.message] }
                    return o
                },
                "failed": row.ids.compactMap { id in engine.store.failure(id).map { "\(id): \($0)" } },
            ]
            if row.key == "gain" {
                // no neutral: "Auto" is the cleared value, any slider position sets one
                let live = model.map { Double($0.engineState.gain) }
                var sl = slider("sess.inputGain", min: 0, max: 1, step: 0.01, neutral: -1, state("sess.inputGain"))
                if state("sess.inputGain").value == nil { sl["value"] = live ?? NSNull() }
                r["slider"] = sl
            }
            rows.append(r)
        }
        var out: [String: Any] = ["ok": true, "running": model != nil, "rows": rows]
        if dev {
            out["settings"] = engine.allDescriptors.map { describe($0, state($0.id)) }
        }
        return out
    }

    private static func slider(_ id: String, min: Double, max: Double, step: Double, neutral: Double, _ s: SettingState) -> [String: Any] {
        ["id": id, "min": min, "max": max, "step": step, "neutral": neutral, "value": s.value?.doubleValue ?? neutral]
    }

    @MainActor private static func describe(_ d: SettingDescriptor, _ st: SettingState) -> [String: Any] {
        let engine = SettingsEngine.shared
        var o: [String: Any] = [
            "id": d.id, "group": d.group, "title": d.title, "info": d.info, "scope": d.scope.label,
            "readOnly": d.scope == .readOnly || d.scope == .unavailable,
            "explicit": st != d.shipped,
            "risky": Risks.isRisky(d), "private": false,
            "value": jsonValue(st.value, d.kind), "shipped": jsonValue(d.shipped.value, d.kind),
        ]
        switch d.kind {
        case .bool: o["kind"] = "bool"
        case .int(let mn, let mx, let unit):
            o["kind"] = "int"
            if let mn { o["min"] = NSNumber(value: mn) }
            if let mx { o["max"] = NSNumber(value: mx) }
            if let unit { o["unit"] = unit }
        case .double(let mn, let mx, let unit):
            o["kind"] = "double"
            if let mn { o["min"] = mn }
            if let mx { o["max"] = mx }
            if let unit { o["unit"] = unit }
        case .choice(let cs):
            o["kind"] = "choice"
            o["choices"] = cs.map(\.title)
        case .string: o["kind"] = "string"
        case .json: o["kind"] = "json"
        }
        switch SettingStatus.resolve(st, engine.store.result(d.id)) {
        case .unsupported(let why): o["status"] = "Not supported: \(why)"
        case .failedOnDevice(let why): o["status"] = "Failed on this phone: \(why)"
        default: break
        }
        return o
    }

    // MARK: Values

    /// Choices travel as their index, JSON settings as text, the rest as plain JSON.
    static func jsonValue(_ v: SettingValue?, _ kind: ValueKind) -> Any {
        guard let v else { return NSNull() }
        switch kind {
        case .choice(let cs): return cs.firstIndex { $0.value == v } ?? -1
        case .json:
            let p = plain(v)
            guard let d = try? JSONSerialization.data(withJSONObject: p, options: [.fragmentsAllowed, .sortedKeys]) else { return v.description }
            return String(decoding: d, as: UTF8.self)
        default: return plain(v)
        }
    }

    static func plain(_ v: SettingValue) -> Any {
        switch v {
        case .bool(let b): return b
        case .int(let i): return NSNumber(value: i)
        case .double(let d): return d
        case .string(let s): return s
        case .list(let l): return l.map(plain)
        case .dict(let d): return d.mapValues(plain)
        }
    }

    static func settingValue(_ raw: Any, for d: SettingDescriptor) -> SettingValue? {
        switch d.kind {
        case .bool:
            return (raw as? NSNumber).map { .bool($0.boolValue) }
        case .int(let mn, let mx, _):
            guard let n = raw as? NSNumber else { return nil }
            let i = Int64(n.doubleValue.rounded())
            if let mn, i < mn { return nil }
            if let mx, i > mx { return nil }
            return .int(i)
        case .double(let mn, let mx, _):
            guard let n = raw as? NSNumber else { return nil }
            let x = n.doubleValue
            if let mn, x < mn { return nil }
            if let mx, x > mx { return nil }
            return .double(x)
        case .choice(let cs):
            guard let i = (raw as? NSNumber)?.intValue, cs.indices.contains(i) else { return nil }
            return cs[i].value
        case .string:
            return (raw as? String).map { .string($0) }
        case .json:
            guard let s = raw as? String,
                  let any = try? JSONSerialization.jsonObject(with: Data(s.utf8), options: [.fragmentsAllowed]) else { return nil }
            return fromJSON(any)
        }
    }

    static func fromJSON(_ any: Any) -> SettingValue? {
        if let n = any as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
            return CFNumberIsFloatType(n) ? .double(n.doubleValue) : .int(n.int64Value)
        }
        if let s = any as? String { return .string(s) }
        if let l = any as? [Any] {
            let m = l.compactMap(fromJSON)
            return m.count == l.count ? .list(m) : nil
        }
        if let d = any as? [String: Any] {
            var out: [String: SettingValue] = [:]
            for (k, v) in d {
                guard let x = fromJSON(v) else { return nil }
                out[k] = x
            }
            return .dict(out)
        }
        return nil
    }
}
