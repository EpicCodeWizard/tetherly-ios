import AVFoundation
import CamerafySettings
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    let model: AppModel
    @AppStorage("camera.ui.devMode") private var devMode = false

    var body: some View {
        if devMode {
            AllSettingsView(model: model, devMode: $devMode)
        } else {
            SimpleSettingsView(model: model, devMode: $devMode)
        }
    }
}

struct AllSettingsView: View {
    let model: AppModel
    @Binding var devMode: Bool
    /// false: the list any user reaches from the simple screen (no private API, no diagnostics).
    var developer = true
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var refresh = 0
    @State private var showPresets = false
    @State private var importing = false
    @State private var confirmReset = false
    @State private var message: String?

    private var engine: SettingsEngine { .shared }
    private var deviceID: String? { model.applied?.selection.deviceID }

    private var filtered: [SettingDescriptor] {
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        let all = developer ? engine.allDescriptors : engine.userDescriptors
        return q.isEmpty ? all : all.filter { $0.searchText.contains(q) }
    }

    private var groups: [(String, [SettingDescriptor])] {
        let order = ["Low latency profile", "Encoder", "VideoToolbox (live session)", "Session", "Video output", "Connection", "Camera",
                     "Threads", "Socket", "Protocol", "App", "Build", "Experimental", "Private API"]
        let byGroup = Dictionary(grouping: filtered, by: \.group)
        return byGroup.keys.sorted { (order.firstIndex(of: $0) ?? 99, $0) < (order.firstIndex(of: $1) ?? 99, $1) }
            .map { ($0, byGroup[$0]!) }
    }

    var body: some View {
        if developer {
            NavigationStack { list }
        } else {
            list
        }
    }

    private var list: some View {
        List {
            if query.isEmpty && developer {
                Section { Toggle("Developer mode", isOn: $devMode) }
                systemSection
            }
            ForEach(groups, id: \.0) { group, items in
                Section("\(group) (\(items.count))") {
                    ForEach(items) { d in
                        NavigationLink {
                            SettingDetailView(descriptor: d, deviceID: d.perDevice ? deviceID : nil, model: model) { refresh += 1 }
                        } label: {
                            SettingRow(descriptor: d, deviceID: d.perDevice ? deviceID : nil)
                        }
                    }
                }
            }
            if query.isEmpty && developer { catalogueSection }
        }
        .id(refresh)
        .searchable(text: $query, prompt: "Search \((developer ? engine.allDescriptors : engine.userDescriptors).count) settings")
        .navigationTitle(developer ? "Settings" : "All settings")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                if developer { Button("Done") { dismiss() } }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Presets") { showPresets = true }
                ShareLink(item: ExportedSettings(data: (try? engine.store.exportData()) ?? Data()),
                          preview: SharePreview("camerafy-settings.json"))
                Button("Import") { importing = true }
                Button("Reset", role: .destructive) { confirmReset = true }
            }
        }
        .sheet(isPresented: $showPresets) { PresetsView { refresh += 1; model.settingsBulkChanged() } }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                let ok = url.startAccessingSecurityScopedResource()
                defer { if ok { url.stopAccessingSecurityScopedResource() } }
                try engine.store.importData(Data(contentsOf: url))
                bootCheckpoint("settings: imported \(url.lastPathComponent)")
                message = Modals.settingsImported
                model.settingsBulkChanged()
            } catch {
                bootCheckpoint("settings: import failed: \(error.localizedDescription)")
                message = Modals.settingsImportFailed
            }
            refresh += 1
        }
        .alert(Modals.title(Modals.resetSettings), isPresented: $confirmReset) {
            Button("Reset", role: .destructive) {
                engine.resetAll()
                model.settingsBulkChanged()
                refresh += 1
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(Modals.message(Modals.resetSettings))
        }
        .alert(Modals.title(message ?? ""), isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(Modals.message(message ?? ""))
        }
    }

    private var systemSection: some View {
        Section("System state (read-only)") {
            let device = deviceID.flatMap { AVCaptureDevice(uniqueID: $0) }
            ForEach(engine.systemStateLines(device: device), id: \.self) { Text($0).font(.footnote) }
            Text("Thread policy results: \(model.engine.threadPolicyResults)").font(.footnote)
            Text("This build: \(BuildFlags.summary)").font(.footnote)
            Text("Live VideoToolbox keys: \(engine.vtKeys.count) (\(engine.vtKeys.filter { !$0.isPublic }.count) not in the public headers)").font(.footnote)
        }
    }

    private var catalogueSection: some View {
        Section("Private key catalogue (\(PrivateCatalogue.entries.count) entries, never removed)") {
            NavigationLink("Browse catalogue") {
                List(PrivateCatalogue.entries, id: \.name) { e in
                    VStack(alignment: .leading) {
                        Text(e.name).font(.footnote.monospaced())
                        Text("\(e.kind) · \(e.foundIn) · test: \(e.testResult)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .navigationTitle("Private catalogue")
            }
        }
    }
}

private struct SettingRow: View {
    let descriptor: SettingDescriptor
    let deviceID: String?

    var body: some View {
        let engine = SettingsEngine.shared
        let state = engine.store.state(descriptor, device: deviceID)
        let status = SettingStatus.resolve(state, engine.store.result(descriptor.id))
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(descriptor.title).font(.callout)
                if Risks.isRisky(descriptor) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel("Risky")
                }
                if let gate = descriptor.gate {
                    Text(gate.kind == .privateAPI ? "PRIVATE" : gate.kind == .receiverMayMisparse ? "WIRE" : "DANGER")
                        .font(.caption2.bold()).padding(.horizontal, 4)
                        .background(.red, in: RoundedRectangle(cornerRadius: 3)).foregroundStyle(.white)
                }
                if engine.store.failure(descriptor.id) != nil {
                    Text("FAILED HERE").font(.caption2.bold()).foregroundStyle(.red)
                }
            }
            HStack(spacing: 6) {
                Text(statusText(status)).foregroundStyle(statusColor(status))
                Text("· \(descriptor.scope.label)").foregroundStyle(.secondary)
                if engine.store.isExplicit(descriptor, device: deviceID) { Text("· explicit").foregroundStyle(.secondary) }
                if let rb = engine.readback(descriptor.id) { Text("· \(rb)").foregroundStyle(.secondary) }
            }
            .font(.caption)
        }
    }

    private func statusText(_ s: SettingStatus) -> String {
        switch s {
        case .notSet: return "not set (iOS default)"
        case .set(let v): return v.description
        case .unsupported(let why): return "unsupported here: \(why)"
        case .failedOnDevice(let why): return "failed on this device: \(why)"
        }
    }

    private func statusColor(_ s: SettingStatus) -> Color {
        switch s {
        case .notSet: return .secondary
        case .set: return .primary
        case .unsupported: return .orange
        case .failedOnDevice: return .red
        }
    }
}

private struct SettingDetailView: View {
    let descriptor: SettingDescriptor
    let deviceID: String?
    let model: AppModel
    let changed: () -> Void

    @State private var draftBool = false
    @State private var draftText = ""
    @State private var draftChoice = 0
    @State private var pending: SettingState?
    @State private var confirmStep = 0
    @State private var risk: RiskWarning?
    @State private var error: String?

    private var engine: SettingsEngine { .shared }
    private var editable: Bool { ![.readOnly, .unavailable].contains(descriptor.scope) }

    var body: some View {
        Form {
            Section {
                Text(descriptor.id).font(.footnote.monospaced())
                if !descriptor.info.isEmpty { Text(descriptor.info).font(.footnote) }
                LabeledContent("Applies", value: descriptor.scope.label)
                LabeledContent("Default", value: descriptor.shipped.description)
                LabeledContent("Current choice", value: engine.store.state(descriptor, device: deviceID).description)
                if let rb = engine.readback(descriptor.id) { LabeledContent("Read back", value: rb) }
                if case .unsupported(let why) = engine.store.result(descriptor.id) { Text("Unsupported here: \(why)").foregroundStyle(.orange) }
                if let f = engine.store.failure(descriptor.id) {
                    Text("Marked failed on this phone: \(f). It is not applied until you clear the mark or choose it again.").foregroundStyle(.red)
                    Button("Clear failed mark") {
                        engine.store.clearFailure(descriptor.id)
                        changed()
                    }
                }
                if descriptor.perDevice { Text("Stored per camera (\(deviceID ?? "no camera")).").font(.footnote) }
            }
            if let gate = descriptor.gate {
                Section("Warning") {
                    Label(gate.label, systemImage: "exclamationmark.octagon.fill").foregroundStyle(.red)
                    Text(gate.evidence).font(.footnote)
                }
            }
            if descriptor.scope == .buildTime {
                Section { Text("Info.plist key: change with tools/build-switch.sh in the project and rebuild. This build: \(BuildFlags.summary)").font(.footnote) }
            } else if descriptor.scope == .unavailable {
                Section { Text("Unavailable: needs an entitlement a free Apple ID cannot sign.").font(.footnote) }
            } else if editable {
                Section("Value") {
                    editor
                    Button("Apply this value") { request(.set(currentDraft)) }
                        .disabled(currentDraftInvalid)
                    Button("Not set (leave the iOS default)") { request(.notSet) }
                    Button("Back to default (\(descriptor.shipped.description))") {
                        engine.clear(descriptor, device: deviceID)
                        changed()
                    }
                }
            }
            if let error { Section { Text(error).foregroundStyle(.red) } }
        }
        .navigationTitle(descriptor.title)
        .onAppear(perform: loadDraft)
        .alert(risk?.title ?? "", isPresented: Binding(get: { risk != nil }, set: { if !$0 { risk = nil } }), presenting: risk) { _ in
            Button("Use anyway", role: .destructive) {
                if descriptor.gate != nil, model.telemetry.videoConnected { confirmStep = 2 } else { commit() }
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: { w in
            Text(w.message)
        }
        .alert(Modals.title(Modals.applyWhileStreaming), isPresented: Binding(get: { confirmStep == 2 }, set: { if !$0 && confirmStep == 2 { confirmStep = 0 } })) {
            Button("Apply now", role: .destructive) { commit() }
            Button("Cancel", role: .cancel) { pending = nil; confirmStep = 0 }
        } message: {
            Text(Modals.message(Modals.applyWhileStreaming))
        }
    }

    @ViewBuilder private var editor: some View {
        switch descriptor.kind {
        case .bool:
            Toggle("Value", isOn: $draftBool)
        case .choice(let choices):
            Picker("Value", selection: $draftChoice) {
                ForEach(choices.indices, id: \.self) { Text(choices[$0].title).tag($0) }
            }
        case .int(let mn, let mx, let unit):
            TextField("integer\(range(mn.map(Double.init), mx.map(Double.init), unit))", text: $draftText).keyboardType(.numbersAndPunctuation)
        case .double(let mn, let mx, let unit):
            TextField("number\(range(mn, mx, unit))", text: $draftText).keyboardType(.numbersAndPunctuation)
        case .string:
            TextField("text", text: $draftText).autocorrectionDisabled().textInputAutocapitalization(.never)
        case .json:
            TextField("JSON", text: $draftText, axis: .vertical).font(.footnote.monospaced()).autocorrectionDisabled().textInputAutocapitalization(.never)
        }
    }

    private func range(_ mn: Double?, _ mx: Double?, _ unit: String?) -> String {
        var s = ""
        if let mn, let mx { s = " \(mn)…\(mx)" }
        if let unit { s += " \(unit)" }
        return s
    }

    private var currentDraft: SettingValue {
        switch descriptor.kind {
        case .bool: return .bool(draftBool)
        case .choice(let c): return c.indices.contains(draftChoice) ? c[draftChoice].value : .string("")
        case .int: return .int(Int64(draftText.trimmingCharacters(in: .whitespaces)) ?? 0)
        case .double: return .double(Double(draftText.trimmingCharacters(in: .whitespaces)) ?? 0)
        case .string: return .string(draftText)
        case .json: return (try? JSONDecoder().decode(SettingValue.self, from: Data(Self.wrapJSON(draftText).utf8))) ?? .string(draftText)
        }
    }

    private var currentDraftInvalid: Bool {
        switch descriptor.kind {
        case .int(let mn, let mx, _):
            guard let v = Int64(draftText.trimmingCharacters(in: .whitespaces)) else { return true }
            return (mn.map { v < $0 } ?? false) || (mx.map { v > $0 } ?? false)
        case .double(let mn, let mx, _):
            guard let v = Double(draftText.trimmingCharacters(in: .whitespaces)) else { return true }
            return (mn.map { v < $0 } ?? false) || (mx.map { v > $0 } ?? false)
        default: return false
        }
    }

    static func wrapJSON(_ text: String) -> String {
        guard let data = text.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return text }
        func enc(_ o: Any) -> Any {
            switch o {
            case let n as NSNumber:
                if CFGetTypeID(n) == CFBooleanGetTypeID() { return ["bool": ["_0": n.boolValue]] }
                if n.doubleValue == n.doubleValue.rounded() { return ["int": ["_0": n.int64Value]] }
                return ["double": ["_0": n.doubleValue]]
            case let s as String: return ["string": ["_0": s]]
            case let a as [Any]: return ["list": ["_0": a.map(enc)]]
            case let d as [String: Any]: return ["dict": ["_0": d.mapValues(enc)]]
            default: return ["string": ["_0": "\(o)"]]
            }
        }
        let wrapped = enc(obj)
        return (try? JSONSerialization.data(withJSONObject: wrapped)).flatMap { String(data: $0, encoding: .utf8) } ?? text
    }

    private func loadDraft() {
        let v = engine.store.state(descriptor, device: deviceID).value ?? descriptor.shipped.value
        switch descriptor.kind {
        case .bool: draftBool = v?.boolValue ?? false
        case .choice(let c): draftChoice = c.firstIndex { $0.value == v } ?? 0
        case .int, .double: draftText = v?.description ?? ""
        case .string: draftText = v?.stringValue ?? ""
        case .json: draftText = v?.description ?? ""
        }
    }

    /// Risky choices ask first; gated ones ask again while streaming.
    private func request(_ state: SettingState) {
        pending = state
        if let w = Risks.warning(for: descriptor, state) {
            risk = w
        } else {
            commit()
        }
    }

    private func commit() {
        guard let pending else { return }
        engine.change(descriptor, to: pending, device: deviceID)
        self.pending = nil
        confirmStep = 0
        changed()
    }
}

private struct PresetsView: View {
    let applied: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(StaticCatalogue.presets) { p in
                NavigationLink {
                    let engine = SettingsEngine.shared
                    let diff = engine.store.diff(preset: p, descriptors: engine.descriptorsByID)
                    List {
                        Section { Text(p.info).font(.footnote) }
                        Section("Changes (\(diff.count))") {
                            ForEach(diff, id: \.id) { d in
                                VStack(alignment: .leading) {
                                    Text(d.id).font(.footnote.monospaced())
                                    Text("\(d.from.description) to \(d.to.description)").font(.caption)
                                }
                            }
                        }
                        Button("Apply preset") {
                            let refused = engine.store.apply(preset: p, descriptors: engine.descriptorsByID)
                            bootCheckpoint("settings: preset \(p.id) applied (\(diff.count) changes, refused gated: \(refused))")
                            applied()
                            dismiss()
                        }
                        .disabled(diff.isEmpty)
                    }
                    .navigationTitle(p.title)
                } label: {
                    VStack(alignment: .leading) {
                        Text(p.title)
                        Text(p.info).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Presets")
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

struct ExportedSettings: Transferable {
    let data: Data
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { $0.data }
            .suggestedFileName("camerafy-settings.json")
    }
}

enum BuildFlags {
    static var summary: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let modes = (info["UIBackgroundModes"] as? [String]) ?? []
        let game = (info["GCSupportsGameMode"] as? Bool) == true || (info["LSSupportsGameMode"] as? Bool) == true
        let promotion = (info["CADisableMinimumFrameDurationOnPhone"] as? Bool) == true
        return "background modes [\(modes.joined(separator: ", "))], Game Mode \(game ? "on" : "off"), ProMotion key \(promotion ? "on" : "off"), category \(info["LSApplicationCategoryType"] as? String ?? "none")"
    }
}

enum PrivateCatalogue {
    struct Entry: Decodable {
        let name: String
        let kind: String
        let foundIn: String
        let testResult: String
    }

    static let entries: [Entry] = {
        struct File: Decodable { let entries: [Entry] }
        guard let url = Bundle.module.url(forResource: "PrivateCatalogue", withExtension: "json"),
              let data = try? Data(contentsOf: url), let f = try? JSONDecoder().decode(File.self, from: data) else { return [] }
        return f.entries
    }()
}
