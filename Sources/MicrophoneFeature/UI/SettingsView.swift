import CMicSettings
import SwiftUI
import UniformTypeIdentifiers
import L10n

struct SettingsView: View {
    let model: AppModel
    @AppStorage("mic.ui.devMode") private var devMode = false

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

    private var filtered: [SettingDescriptor] {
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        let all = developer ? engine.allDescriptors : engine.userDescriptors
        return q.isEmpty ? all : all.filter { $0.searchText.contains(q) }
    }

    private var groups: [(String, [SettingDescriptor])] {
        let order = ["Session", "Input", "Format", "Audio unit", "Socket", "Threads", "App", "Build"]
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
                Section { Toggle(L("microphone.settings.developerMode"), isOn: $devMode) }
                ExportSection(model: model)
                systemSection
            }
            ForEach(groups, id: \.0) { group, items in
                Section(L("microphone.settings.all.groupHeader", ["group": group, "count": "\(items.count)"])) {
                    ForEach(items) { d in
                        NavigationLink {
                            SettingDetailView(descriptor: d, model: model) { refresh += 1 }
                        } label: {
                            SettingRow(descriptor: d)
                        }
                    }
                }
            }
        }
        .id(refresh)
        .searchable(text: $query, prompt: L("microphone.settings.all.search", ["count": "\((developer ? engine.allDescriptors : engine.userDescriptors).count)"]))
        .navigationTitle(developer ? L("microphone.settings.title") : L("microphone.settings.simple.allSettings"))
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                if developer { Button(L("common.done")) { dismiss() } }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button(L("microphone.settings.all.presets")) { showPresets = true }
                ShareLink(item: ExportedSettings(data: (try? engine.store.exportData()) ?? Data()),
                          preview: SharePreview("continuitymicrophone-settings.json"))
                Button(L("microphone.settings.all.import")) { importing = true }
                Button(L("microphone.settings.reset"), role: .destructive) { confirmReset = true }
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
            Button(L("microphone.settings.reset"), role: .destructive) {
                engine.resetAll()
                model.settingsBulkChanged()
                refresh += 1
            }
            Button(L("common.cancel"), role: .cancel) {}
        } message: {
            Text(Modals.message(Modals.resetSettings))
        }
        .alert(Modals.title(message ?? ""), isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button(L("common.ok"), role: .cancel) {}
        } message: {
            Text(Modals.message(message ?? ""))
        }
    }

    private var systemSection: some View {
        Section(L("microphone.settings.all.systemState")) {
            ForEach(engine.systemStateLines(), id: \.self) { Text($0).font(.footnote) }
            Text(L("microphone.settings.all.thisBuild", ["summary": BuildFlags.summary])).font(.footnote)
            ForEach(model.engineState.grants) { g in
                Text(L("microphone.settings.all.grant", ["name": g.name, "requested": g.requested, "granted": g.granted])).font(.footnote).foregroundStyle(g.differs ? .orange : .primary)
            }
        }
    }
}

struct ExportSection: View {
    let model: AppModel
    @State private var exporting: String?
    @State private var confirmDelete = false
    @State private var recordings = Recorder.recordings()

    var body: some View {
        Section {
            button(L("microphone.settings.export.stats"), key: "stats") { [model.report] }
            button(L("microphone.settings.export.settings"), key: "settings") {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("continuitymicrophone-settings.json")
                try? SettingsEngine.shared.store.exportData().write(to: url)
                return [url]
            }
            button(L("microphone.settings.export.recordings", ["count": "\(recordings.count)"]), key: "recordings") { Recorder.recordings() }
                .disabled(recordings.isEmpty)
            if !recordings.isEmpty {
                Button {
                    confirmDelete = true
                } label: {
                    Text(L("microphone.settings.export.deleteRecordings")).foregroundStyle(.red).rowButtonLabel()
                }
                .buttonStyle(PressableButtonStyle())
                .settingsRow()
            }
        } header: {
            Text(L("microphone.settings.export.header")).settingsCaption()
        } footer: {
            Text(L("microphone.settings.export.footer")).settingsCaption()
        }
        .onAppear { recordings = Recorder.recordings() }
        .onChange(of: model.isRecording) { recordings = Recorder.recordings() }
        .alert(Modals.title(Modals.deleteRecordings), isPresented: $confirmDelete) {
            Button(L("common.delete"), role: .destructive) {
                for u in Recorder.recordings() { try? FileManager.default.removeItem(at: u) }
                recordings = Recorder.recordings()
            }
            Button(L("common.cancel"), role: .cancel) {}
        } message: {
            Text(Modals.message(Modals.deleteRecordings))
        }
    }

    private func button(_ title: String, key: String, items: @escaping @MainActor () -> [Any]) -> some View {
        Button {
            exporting = key
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(30))
                ShareSheet.present(items()) { exporting = nil }
            }
        } label: {
            HStack {
                Text(title).foregroundStyle(.tint)
                Spacer()
                if exporting == key { MiniSpinner() }
            }
            .rowButtonLabel()
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(exporting != nil)
        .settingsRow()
    }
}

private struct SettingRow: View {
    let descriptor: SettingDescriptor

    var body: some View {
        let engine = SettingsEngine.shared
        let state = engine.store.state(descriptor)
        let status = SettingStatus.resolve(state, engine.store.result(descriptor.id))
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(descriptor.title).font(.callout)
                if Risks.isRisky(descriptor) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel(L("microphone.settings.row.risky"))
                }
                if let gate = descriptor.gate {
                    Text(gate.kind == .privateAPI ? L("microphone.settings.row.private") : gate.kind == .receiverMayMisparse ? L("microphone.settings.row.wire") : L("microphone.settings.row.danger"))
                        .font(.caption2.bold()).padding(.horizontal, 4)
                        .background(.red, in: RoundedRectangle(cornerRadius: 3)).foregroundStyle(.white)
                }
                if engine.store.failure(descriptor.id) != nil {
                    Text(L("microphone.settings.row.failedHere")).font(.caption2.bold()).foregroundStyle(.red)
                }
            }
            HStack(spacing: 6) {
                Text(statusText(status)).foregroundStyle(statusColor(status))
                Text(L("microphone.settings.row.scope", ["scope": descriptor.scope.label])).foregroundStyle(.secondary)
                if engine.store.isExplicit(descriptor) { Text(L("microphone.settings.row.explicit")).foregroundStyle(.secondary) }
                if let rb = engine.readback(descriptor.id) { Text(L("microphone.settings.row.readback", ["value": rb])).foregroundStyle(.secondary) }
            }
            .font(.caption)
        }
    }

    private func statusText(_ s: SettingStatus) -> String {
        switch s {
        case .notSet: return L("microphone.settings.row.notSet")
        case .set(let v): return v.description
        case .unsupported(let why): return L("microphone.settings.row.unsupported", ["reason": why])
        case .failedOnDevice(let why): return L("microphone.settings.row.failedOnDevice", ["reason": why])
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
    let model: AppModel
    let changed: () -> Void

    @State private var draftBool = false
    @State private var draftText = ""
    @State private var draftChoice = 0
    @State private var pending: SettingState?
    @State private var confirmStep = 0
    @State private var risk: RiskWarning?

    private var engine: SettingsEngine { .shared }
    private var editable: Bool { ![.readOnly, .unavailable].contains(descriptor.scope) }

    var body: some View {
        Form {
            Section {
                Text(descriptor.id).font(.footnote.monospaced())
                if !descriptor.info.isEmpty { Text(descriptor.info).font(.footnote) }
                LabeledContent(L("microphone.settings.detail.applies"), value: descriptor.scope.label)
                LabeledContent(L("microphone.settings.detail.default"), value: descriptor.shipped.description)
                LabeledContent(L("microphone.settings.detail.currentChoice"), value: engine.store.state(descriptor).description)
                if let rb = engine.readback(descriptor.id) { LabeledContent(L("microphone.settings.detail.readBack"), value: rb) }
                if case .unsupported(let why) = engine.store.result(descriptor.id) { Text(L("microphone.settings.detail.unsupported", ["reason": why])).foregroundStyle(.orange) }
                if let f = engine.store.failure(descriptor.id) {
                    Text(L("microphone.settings.detail.markedFailed", ["reason": f])).foregroundStyle(.red)
                    Button(L("microphone.settings.clearFailedMark")) {
                        engine.store.clearFailure(descriptor.id)
                        changed()
                    }
                }
            }
            if let gate = descriptor.gate {
                Section(L("microphone.settings.detail.warning")) {
                    Label(gate.label, systemImage: "exclamationmark.octagon.fill").foregroundStyle(.red)
                    Text(gate.evidence).font(.footnote)
                }
            }
            if descriptor.scope == .buildTime {
                Section { Text(L("microphone.settings.detail.buildTime", ["summary": BuildFlags.summary])).font(.footnote) }
            } else if descriptor.scope == .unavailable {
                Section { Text(L("microphone.settings.detail.unavailable")).font(.footnote) }
            } else if editable {
                Section(L("microphone.settings.detail.value")) {
                    editor
                    Button(L("microphone.settings.detail.applyValue")) { request(.set(currentDraft)) }
                        .disabled(currentDraftInvalid)
                    Button(L("microphone.settings.detail.notSet")) { request(.notSet) }
                    Button(L("microphone.settings.detail.backToDefault", ["value": descriptor.shipped.description])) {
                        engine.clear(descriptor)
                        changed()
                    }
                }
            }
        }
        .navigationTitle(descriptor.title)
        .onAppear(perform: loadDraft)
        .alert(risk?.title ?? "", isPresented: Binding(get: { risk != nil }, set: { if !$0 { risk = nil } }), presenting: risk) { _ in
            Button(L("microphone.settings.useAnyway"), role: .destructive) {
                if descriptor.gate != nil, model.telemetry.audioConnected { confirmStep = 2 } else { commit() }
            }
            Button(L("common.cancel"), role: .cancel) { pending = nil }
        } message: { w in
            Text(w.message)
        }
        .alert(Modals.title(Modals.applyWhileStreaming), isPresented: Binding(get: { confirmStep == 2 }, set: { if !$0 && confirmStep == 2 { confirmStep = 0 } })) {
            Button(L("microphone.settings.detail.applyNow"), role: .destructive) { commit() }
            Button(L("common.cancel"), role: .cancel) { pending = nil; confirmStep = 0 }
        } message: {
            Text(Modals.message(Modals.applyWhileStreaming))
        }
    }

    @ViewBuilder private var editor: some View {
        switch descriptor.kind {
        case .bool:
            Toggle(L("microphone.settings.detail.value"), isOn: $draftBool)
        case .choice(let choices):
            Picker(L("microphone.settings.detail.value"), selection: $draftChoice) {
                ForEach(choices.indices, id: \.self) { Text(choices[$0].title).tag($0) }
            }
        case .int(let mn, let mx, let unit):
            TextField(L("microphone.settings.detail.integer", ["range": range(mn.map(Double.init), mx.map(Double.init), unit)]), text: $draftText).keyboardType(.numbersAndPunctuation)
        case .double(let mn, let mx, let unit):
            TextField(L("microphone.settings.detail.number", ["range": range(mn, mx, unit)]), text: $draftText).keyboardType(.numbersAndPunctuation)
        case .string:
            TextField(L("microphone.settings.detail.text"), text: $draftText).autocorrectionDisabled().textInputAutocapitalization(.never)
        case .json:
            TextField(L("microphone.settings.detail.json"), text: $draftText, axis: .vertical).font(.footnote.monospaced()).autocorrectionDisabled().textInputAutocapitalization(.never)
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
        case .json: return (try? JSONDecoder().decode(SettingValue.self, from: Data(draftText.utf8))) ?? .string(draftText)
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

    private func loadDraft() {
        let v = engine.store.state(descriptor).value ?? descriptor.shipped.value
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
        engine.change(descriptor, to: pending)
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
                        Section(L("microphone.settings.presets.changes", ["count": "\(diff.count)"])) {
                            ForEach(diff, id: \.id) { d in
                                VStack(alignment: .leading) {
                                    Text(d.id).font(.footnote.monospaced())
                                    Text(L("microphone.settings.presets.change", ["from": d.from.description, "to": d.to.description])).font(.caption)
                                }
                            }
                        }
                        Button(L("microphone.settings.presets.apply")) {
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
            .navigationTitle(L("microphone.settings.all.presets"))
            .toolbar { Button(L("common.done")) { dismiss() } }
        }
    }
}

struct ExportedSettings: Transferable {
    let data: Data
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { $0.data }
            .suggestedFileName("continuitymicrophone-settings.json")
    }
}
