import MicrophoneRuntime
import MicrophoneSettings
import SwiftUI
import L10n

struct InputBrowserView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("mic.ui.devMode") private var devMode = false

    var body: some View {
        NavigationStack {
            List {
                QuickPickSection(model: model) { dismiss() }
                if devMode {
                    Section(L("microphone.input.requestedAndGranted")) {
                        ForEach(model.engineState.grants) { g in
                            HStack(alignment: .firstTextBaseline) {
                                Text(g.name)
                                Spacer()
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text(g.granted).foregroundStyle(g.differs ? .orange : .secondary)
                                    if g.differs { Text(L("microphone.input.asked", ["value": g.requested])).font(.caption).foregroundStyle(.secondary) }
                                }
                            }
                            .font(.callout)
                        }
                    }
                }
                if devMode {
                    Section(L("microphone.input.allInputs")) {
                        ForEach(model.inputs) { i in
                            NavigationLink { InputDetailView(input: i) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(i.isCurrent ? L("microphone.input.nameInUse", ["name": i.name]) : i.name)
                                    Text(i.dataSources.count == 1 ? L("microphone.input.summaryOne", ["type": i.type, "channels": "\(i.channels)", "count": "\(i.dataSources.count)"]) : L("microphone.input.summaryMany", ["type": i.type, "channels": "\(i.channels)", "count": "\(i.dataSources.count)"]))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    if !model.engineState.warnings.isEmpty {
                        Section(L("microphone.input.warnings")) {
                            ForEach(model.engineState.warnings, id: \.self) { Text($0).font(.footnote) }
                        }
                    }
                }
            }
            .navigationTitle(L("microphone.input.title"))
            .toolbar { Button(L("common.done")) { dismiss() } }
            .onAppear { model.refreshInputs() }
        }
    }
}

private struct QuickPickSection: View {
    let model: AppModel
    let done: () -> Void
    @State private var port = ""
    @State private var source = -1
    @State private var pattern = ""
    @State private var rate = 48000.0
    @State private var channels = 1
    @State private var format = "f32"
    @State private var switching = false
    @State private var confirm = false

    static let rates: [Double] = [48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000]

    private var engine: SettingsEngine { .shared }
    private var input: InputInfo? { port.isEmpty ? model.inputs.first(where: \.isCurrent) : model.inputs.first { $0.id == port } }
    private var dataSource: DataSourceInfo? {
        guard let input else { return nil }
        if source >= 0 { return input.dataSources.first { $0.id == source } }
        return input.dataSources.first { $0.id == input.selectedDataSource } ?? input.dataSources.first
    }
    private var maxChannels: Int { max(1, input?.channels ?? 1, pattern == "stereo" ? 2 : 1) }

    var body: some View {
        Section {
            Picker(L("microphone.input.microphone"), selection: $port) {
                Text(L("microphone.input.automatic")).tag("")
                ForEach(model.inputs) { Text($0.name).tag($0.id) }
            }
            if let input, !input.dataSources.isEmpty {
                Picker(L("microphone.input.position"), selection: $source) {
                    Text(L("microphone.input.automatic")).tag(-1)
                    ForEach(input.dataSources) { Text($0.name).tag($0.id) }
                }
            }
            if let ds = dataSource, !ds.supportedPatterns.isEmpty {
                Picker(L("microphone.input.pattern"), selection: $pattern) {
                    Text(L("microphone.input.automatic")).tag("")
                    ForEach(ds.supportedPatterns, id: \.self) { Text($0.capitalized).tag($0) }
                }
            }
            Picker(L("microphone.input.sampleRate"), selection: $rate) {
                ForEach(Self.rates, id: \.self) { r in Text(L("microphone.format.kHz", ["rate": r == r.rounded() && Int(r) % 1000 == 0 ? "\(Int(r) / 1000)" : String(format: "%.2f", r / 1000)])).tag(r) }
            }
            Picker(L("microphone.input.channels"), selection: $channels) {
                ForEach(1...maxChannels, id: \.self) { Text($0 == 1 ? L("microphone.input.mono") : $0 == 2 ? L("microphone.input.stereo") : "\($0)").tag($0) }
            }
            Picker(L("microphone.input.format"), selection: $format) {
                ForEach(StaticCatalogue.formatChoices, id: \.self) { Text($0.title).tag($0.value.stringValue ?? "") }
            }
            Button {
                if model.telemetry.audioConnected { confirm = true } else { use() }
            } label: {
                HStack {
                    Text(switching ? L("microphone.input.switching") : isCurrent ? L("microphone.input.inUse") : L("microphone.input.useThisInput"))
                    Spacer()
                    if switching { MiniSpinner() }
                }
            }
            .disabled(isCurrent || switching || model.isApplying)
        }
        .alert(Modals.title(Modals.changeWhileStreaming), isPresented: $confirm) {
            Button(L("microphone.input.switch")) { use() }
            Button(L("common.cancel"), role: .cancel) {}
        } message: {
            Text(Modals.message(Modals.changeWhileStreaming))
        }
        .onAppear(perform: loadCurrent)
        .onChange(of: port) {
            if let input, source >= 0, !input.dataSources.contains(where: { $0.id == source }) { source = -1 }
            channels = min(channels, maxChannels)
        }
        .onChange(of: source) { if let ds = dataSource, !pattern.isEmpty, !ds.supportedPatterns.contains(pattern) { pattern = "" } }
        .onChange(of: pattern) { if pattern == "stereo" { channels = 2 } else { channels = min(channels, maxChannels) } }
        .onChange(of: model.isApplying) { _, applying in
            if switching, !applying {
                switching = false
                done()
            }
        }
    }

    private var targets: [(String, SettingState?)] {
        let none: SettingState? = nil
        return [
            ("in.port", port.isEmpty ? none : .set(.string(port))),
            ("in.dataSource", source < 0 ? none : .set(.int(Int64(source)))),
            ("in.polarPattern", pattern.isEmpty ? none : .set(.string(pattern))),
            ("sess.sampleRate", .set(.double(rate))),
            ("fmt.channels", .set(.int(Int64(channels)))),
            ("fmt.sampleFormat", .set(.string(format))),
        ]
    }

    private var isCurrent: Bool {
        targets.allSatisfy { id, target in
            guard let d = engine.descriptor(id) else { return true }
            return engine.store.state(d) == (target ?? d.shipped)
        }
    }

    private func use() {
        var changed: [SettingDescriptor] = []
        for (id, target) in targets {
            guard let d = engine.descriptor(id) else { continue }
            let t = target == d.shipped ? nil : target
            engine.setQuietly(d, to: t)
            changed.append(d)
        }
        switching = true
        model.settingsChanged(changed)
    }

    private func loadCurrent() {
        port = engine.string("in.port") ?? ""
        source = engine.int("in.dataSource") ?? -1
        pattern = engine.string("in.polarPattern") ?? ""
        rate = engine.double("sess.sampleRate") ?? 48000
        if !Self.rates.contains(rate) { rate = 48000 }
        channels = engine.int("fmt.channels") ?? 1
        format = engine.string("fmt.sampleFormat") ?? "f32"
    }
}

private struct InputDetailView: View {
    let input: InputInfo

    var body: some View {
        List {
            Section {
                LabeledContent(L("microphone.input.detail.type"), value: input.type)
                LabeledContent(L("microphone.input.channels"), value: "\(input.channels)")
                LabeledContent(L("microphone.input.detail.uid"), value: input.id)
            }
            ForEach(input.dataSources) { d in
                Section(input.selectedDataSource == d.id ? L("microphone.input.detail.selected", ["name": d.name]) : d.name) {
                    LabeledContent(L("microphone.input.detail.id"), value: "\(d.id)")
                    LabeledContent(L("microphone.input.detail.location"), value: d.location)
                    LabeledContent(L("microphone.input.detail.orientation"), value: d.orientation)
                    LabeledContent(L("microphone.input.detail.patterns"), value: d.supportedPatterns.isEmpty ? L("microphone.input.detail.none") : d.supportedPatterns.joined(separator: ", "))
                    LabeledContent(L("microphone.input.detail.currentPattern"), value: d.selectedPattern ?? L("microphone.input.detail.none"))
                }
            }
        }
        .navigationTitle(input.name)
    }
}
