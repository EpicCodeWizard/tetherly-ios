import AVFoundation
import CameraSettings
import CoreFoundation
import DataLink
import Foundation

/// Serves "camera-settings": the PC's camera window reads and changes this app's camera settings.
/// One JSON request line, one JSON answer line, per channel. Registered at launch, so settings can
/// change while the camera is off; they apply when it runs. Risky choices come back as `confirm`
/// until the request says `confirmed`, so the PC asks first, as this app's own screen does.
///
/// Requests: `{op: "get", dev}`, `{op: "row", key, option, confirmed?, dev}`,
/// `{op: "set", id, value (null: default), confirmed?, dev}`, `{op: "clearFailure", id, dev}`,
/// `{op: "reset", dev}`, `{op: "capture", device, width, height, fps, confirmed?}`,
/// `{op: "torch", level (0 off, up to 1), dev}`, sent many times a second while the PC's slider
/// moves: kept in memory only (never saved, so the flashlight starts off) and answered once lit. Answer:
/// `{ok, running, rows, settings?, capture?}` or `{ok: false, error}` or `{ok: false, confirm: {title, message}}`.
/// `capture {current, devices}` comes with every request that carries `catalog: true`. The
/// "torch" row carries `torch {has, available, active, chosen, level, error?}` for the lens in use.
enum CameraSettingsLink {
    static let service = "camera-settings"
    /// Never offered to the PC: EnableLowLatencyRateControl made this phone restart.
    static let hidden: Set<String> = ["enc.spec.lowLatencyRC"]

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
                    var out = await answer(line)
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

    @MainActor private static func encode(_ answer: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: answer)) ?? Data(#"{"ok":false,"error":"encode"}"#.utf8)
    }

    /// Encoded on the main actor: the dictionary is not Sendable, Data is. A torch change answers
    /// once the session queue has applied it, so a refusal shows; one answer, built after that.
    @MainActor private static func answer(_ line: Data) async -> Data {
        guard var req = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], req["op"] as? String == "torch" else {
            return encode(handle(line))
        }
        let module = CameraModule.shared
        let streaming = module.isRunning ? module.model.applied?.selection.deviceID : nil
        if let refused = setTorch(req, device: streaming) { return encode(refused) }
        await applyTorchNow()
        req["op"] = "get"
        return encode(handle(request: req))
    }

    @MainActor private static func applyTorchNow() async {
        let module = CameraModule.shared
        guard module.isRunning else { return }
        await module.model.applyTorchNow()
    }

    // MARK: Requests

    @MainActor static func handle(_ line: Data) -> [String: Any] {
        guard let req = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return fail("bad request") }
        return handle(request: req)
    }

    @MainActor static func handle(request req: [String: Any]) -> [String: Any] {
        guard let op = req["op"] as? String else { return fail("bad request") }
        let engine = SettingsEngine.shared
        let module = CameraModule.shared
        let model: AppModel? = module.isRunning ? module.model : nil
        let device = model?.applied?.selection.deviceID
        let confirmed = req["confirmed"] as? Bool ?? false
        var captureCurrent: [String: Any]?
        func dev(_ d: SettingDescriptor) -> String? { d.perDevice ? device : nil }
        switch op {
        case "get":
            break
        case "row":
            guard let key = req["key"] as? String, let i = (req["option"] as? NSNumber)?.intValue,
                  let row = SimpleSettings.rows.first(where: { $0.key == key }), row.options.indices.contains(i),
                  hidden.isDisjoint(with: row.ids)
            else { return fail("unknown option") }
            if !confirmed, let w = optionRisk(row, i) { return confirm(w) }
            let option = row.options[i]
            if row.key == "exposure", option.title != "Manual" {
                for id in ["dev.customExposure", "dev.customISO"] {
                    if let d = engine.descriptor(id) { engine.setQuietly(d, to: nil, device: dev(d)) }
                }
            }
            var changed: [SettingDescriptor] = []
            for id in row.ids {
                guard let d = engine.descriptor(id) else { continue }
                let target = option.values[id]
                engine.setQuietly(d, to: target == nil || target == d.shipped ? nil : target, device: dev(d))
                changed.append(d)
            }
            model?.settingsChanged(changed)
        case "set":
            guard let id = req["id"] as? String, !hidden.contains(id), let d = engine.descriptor(id) else { return fail("unknown setting") }
            if d.scope == .readOnly || d.scope == .unavailable { return fail("\(d.title) cannot be changed") }
            var target: SettingState?
            if let raw = req["value"], !(raw is NSNull) {
                guard let v = settingValue(raw, for: d) else { return fail("not a valid value for \(d.title)") }
                target = .set(v)
            }
            if !confirmed, let t = target, let w = Risks.warning(for: d, t) { return confirm(w) }
            engine.setQuietly(d, to: target == d.shipped ? nil : target, device: dev(d))
            model?.settingsChanged([d])
        case "torch":
            // serve sets and applies it before answering; this path only sets it
            if let refused = setTorch(req, device: device) { return refused }
        case "clearFailure":
            guard let id = req["id"] as? String else { return fail("unknown setting") }
            engine.store.clearFailure(id)
        case "reset":
            engine.resetAll()
            model?.settingsBulkChanged()
        case "capture":
            switch capture(req, confirmed: confirmed, model: model) {
            case .failure(let answer): return answer.body
            case .success(let current): captureCurrent = current
            }
        default:
            return fail("unknown request")
        }
        var out = snapshot(dev: req["dev"] as? Bool ?? false, device: device, model: model)
        if req["catalog"] as? Bool == true || op == "capture" {
            out["capture"] = catalog(model: model, current: captureCurrent)
        }
        return out
    }

    // MARK: Camera and format

    /// A refusal or a question as the answer to send; built and read on the main actor only.
    struct Refusal: Error, @unchecked Sendable { let body: [String: Any] }

    /// The catalogue the PC picks from: the model's full probe once it has one, else one probe here.
    @MainActor private static var probed: [DeviceInfo]?

    @MainActor private static func devices(_ model: AppModel?) -> [DeviceInfo] {
        if let m = model, m.devices.count > 1 { return m.devices }
        if let p = probed { return p }
        let p = DeviceCatalog.probe().devices
        probed = p
        return p
    }

    /// Switches camera and format now (camera on) or for the next start, and keeps it for the next
    /// launch. Above 60 fps, a format that can wedge the encoder, or above 50 Mbit/s asks first.
    @MainActor private static func capture(_ req: [String: Any], confirmed: Bool, model: AppModel?) -> Result<[String: Any], Refusal> {
        guard let id = req["device"] as? String, !id.isEmpty else { return .failure(Refusal(body: fail("No camera chosen."))) }
        guard let w = (req["width"] as? NSNumber)?.int32Value, let h = (req["height"] as? NSNumber)?.int32Value,
              let fps = (req["fps"] as? NSNumber)?.doubleValue, w > 0, h > 0, fps > 0
        else { return .failure(Refusal(body: fail("Not a format the iPhone offers."))) }
        guard let d = devices(model).first(where: { $0.id == id }) else {
            return .failure(Refusal(body: fail("That camera is not on this iPhone.")))
        }
        guard let pick = DeviceCatalog.format(d, width: w, height: h, fps: fps) else {
            return .failure(Refusal(body: fail("\(d.name) does not offer \(w)×\(h) at \(fmt(fps)) fps.")))
        }
        let rate = pick.rate
        // a failed mark asks first; confirming clears it and allows one more attempt
        let failedWhy = StreamLimits.failedMark(width: w, height: h, fps: rate.fps)
        if !confirmed, let why = failedWhy {
            let risk = DeviceCatalog.rateRisk(width: w, height: h, fps: rate.fps, base: DeviceCatalog.baseBitRate())
            let message = [why, risk?.message, "Try it once more?"].compactMap { $0 }.joined(separator: "\n\n")
            return .failure(Refusal(body: confirm(RiskWarning(title: "Failed before", message: message))))
        }
        if !confirmed, let warn = DeviceCatalog.rateRisk(width: w, height: h, fps: rate.fps, base: DeviceCatalog.baseBitRate()) {
            return .failure(Refusal(body: confirm(warn)))
        }
        if failedWhy != nil { FormatHealth.clearFailure(FormatHealth.key(w, h, rate.fps)) }
        let pref = CapturePreference(deviceID: d.id, width: w, height: h, fps: rate.fps)
        pref.save()
        // a model that has loaded its catalogue has booted; before that catalogLoaded reads the preference
        if let model, !model.devices.isEmpty {
            var sel = CaptureSelection(deviceID: d.id, formatIndex: pick.format.index, frameRate: rate, pixelFormat: pick.format.subtype)
            sel.allowRefused = confirmed && pick.format.streamRisk(rate) != nil
            model.apply(sel)
        }
        return .success(pref.json)
    }

    @MainActor private static func catalog(model: AppModel?, current: [String: Any]?) -> [String: Any] {
        let base = DeviceCatalog.baseBitRate()
        let list = devices(model).map { d -> [String: Any] in
            var order: [String] = []
            var sizes: [String: (w: Int32, h: Int32, rates: Set<FrameRate>)] = [:]
            for f in d.formats {
                let k = "\(f.width)x\(f.height)"
                if sizes[k] == nil {
                    order.append(k)
                    sizes[k] = (f.width, f.height, [])
                }
                sizes[k]?.rates.formUnion(f.frameRates)
            }
            let formats = order.compactMap { k -> [String: Any]? in
                guard let s = sizes[k], !s.rates.isEmpty else { return nil }
                let rates = s.rates.sorted { $0.fps < $1.fps }.map { r -> [String: Any] in
                    var o: [String: Any] = ["fps": r.fps, "label": r.label]
                    if let warn = DeviceCatalog.rateRisk(width: s.w, height: s.h, fps: r.fps, base: base) {
                        o["risk"] = ["title": warn.title, "message": warn.message]
                    }
                    if let why = StreamLimits.failedMark(width: s.w, height: s.h, fps: r.fps) { o["failed"] = why }
                    return o
                }
                return ["width": Int(s.w), "height": Int(s.h), "rates": rates]
            }
            return ["id": d.id, "name": d.name, "type": d.typeName, "position": d.position, "formats": formats]
        }
        let now: Any
        if let current { now = current } else { now = currentCapture(model) }
        return ["current": now, "devices": list]
    }

    /// What streams now; with the camera off, what the next start uses.
    @MainActor private static func currentCapture(_ model: AppModel?) -> Any {
        if let a = model?.applied, let d = model?.device(a.selection.deviceID), d.formats.indices.contains(a.selection.formatIndex) {
            let f = d.formats[a.selection.formatIndex]
            let o: [String: Any] = ["device": d.id, "width": Int(f.width), "height": Int(f.height), "fps": a.selection.frameRate.fps]
            return o
        }
        if let p = CapturePreference.load() { return p.json }
        return NSNull()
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

    @MainActor private static func snapshot(dev: Bool, device: String?, model: AppModel?) -> [String: Any] {
        let engine = SettingsEngine.shared
        func state(_ id: String) -> SettingState {
            guard let d = engine.descriptor(id) else { return .notSet }
            return engine.store.state(d, device: d.perDevice ? device : nil)
        }
        let format: FormatInfo? = {
            guard let sel = model?.applied?.selection, let d = model?.device(sel.deviceID),
                  d.formats.indices.contains(sel.formatIndex) else { return nil }
            return d.formats[sel.formatIndex]
        }()
        var rows: [[String: Any]] = []
        for row in SimpleSettings.rows where hidden.isDisjoint(with: row.ids) {
            // the torch row stays: the PC disables it per lens and shows why
            let unsupported = row.key != "torch" && row.ids.allSatisfy { id in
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
            switch row.key {
            case "brightness":
                r["slider"] = slider("dev.exposureBias", min: -8, max: 8, step: 0.1, neutral: 0, state("dev.exposureBias"))
            case "zoom":
                let maxZoom = min(max(format?.maxZoom ?? 1, 1.1), 10)
                if format == nil || maxZoom > 1.1 {
                    r["slider"] = slider("dev.zoom", min: 1, max: format == nil ? 2 : maxZoom, step: 0.1, neutral: 1, state("dev.zoom"))
                }
            case "torch":
                r["torch"] = torch(device: device, model: model)
            default:
                break
            }
            rows.append(r)
        }
        var out: [String: Any] = ["ok": true, "running": model != nil, "rows": rows]
        if dev {
            out["settings"] = engine.allDescriptors.filter { !hidden.contains($0.id) }.map { describe($0, state($0.id)) }
        }
        return out
    }

    /// Stores a torch request's level for its lens, in memory only: no file write per slider step,
    /// and nothing saved for the next launch. Returns the refusal to answer with, or nil.
    @MainActor private static func setTorch(_ req: [String: Any], device: String?) -> [String: Any]? {
        let engine = SettingsEngine.shared
        guard let n = req["level"] as? NSNumber, n.doubleValue.isFinite else { return fail("bad request") }
        guard let modeD = engine.descriptor("dev.torchMode"), let levelD = engine.descriptor("dev.torchLevel") else {
            return fail("unknown setting")
        }
        // per lens: the one streaming, or the one the next start uses
        guard let lens = torchLens(device) else { return fail("Choose a camera first.") }
        let level = min(max(n.doubleValue, 0), 1)
        engine.torchFailure = nil
        if level < 0.01 {
            engine.store.clear(modeD, device: lens, persist: false)
        } else {
            let model: AppModel? = CameraModule.shared.isRunning ? CameraModule.shared.model : nil
            if devices(model).first(where: { $0.id == lens })?.hasTorch == false { return fail("This lens has no flashlight.") }
            engine.store.set(modeD, .set(.int(1)), device: lens, persist: false)
            engine.store.set(levelD, .set(.double(level)), device: lens, persist: false)
        }
        return nil
    }

    /// The lens the torch settings belong to: the one streaming, else the one the next start uses.
    private static func torchLens(_ running: String?) -> String? {
        running ?? CapturePreference.load()?.deviceID
    }

    @MainActor private static func torch(device: String?, model: AppModel?) -> [String: Any] {
        let engine = SettingsEngine.shared
        guard let lens = torchLens(device) else {
            return ["has": false, "available": false, "active": false, "chosen": false, "level": 0]
        }
        // live state only while streaming: the device object is shared with the session
        let live = model != nil ? AVCaptureDevice(uniqueID: lens) : nil
        let has = live?.hasTorch ?? devices(model).first(where: { $0.id == lens })?.hasTorch ?? false
        var level = 0.0
        if has, let m = engine.descriptor("dev.torchMode"), engine.store.state(m, device: lens).value?.intValue == 1 {
            level = engine.descriptor("dev.torchLevel").flatMap { engine.store.state($0, device: lens).value?.doubleValue } ?? 1
        }
        var o: [String: Any] = [
            "has": has, "available": has && (live?.isTorchAvailable ?? true), "active": live?.isTorchActive ?? false,
            "chosen": true, "level": level,
        ]
        if has, let why = engine.torchFailure { o["error"] = why }
        return o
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
            "risky": Risks.isRisky(d),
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
