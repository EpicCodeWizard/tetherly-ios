import CMicRT
import CMicSettings
import SwiftUI

struct InputBrowserView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("mic.ui.devMode") private var devMode = false

    var body: some View {
        NavigationStack {
            List {
                QuickPickSection(model: model) { dismiss() }
                if devMode {
                    Section("Requested and granted") {
                        ForEach(model.engineState.grants) { g in
                            HStack(alignment: .firstTextBaseline) {
                                Text(g.name)
                                Spacer()
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text(g.granted).foregroundStyle(g.differs ? .orange : .secondary)
                                    if g.differs { Text("asked \(g.requested)").font(.caption).foregroundStyle(.secondary) }
                                }
                            }
                            .font(.callout)
                        }
                    }
                }
                if devMode {
                    Section("All inputs") {
                        ForEach(model.inputs) { i in
                            NavigationLink { InputDetailView(input: i) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(i.name + (i.isCurrent ? " (in use)" : ""))
                                    Text("\(i.type) · \(i.channels) ch · \(i.dataSources.count) microphone\(i.dataSources.count == 1 ? "" : "s")")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    if !model.engineState.warnings.isEmpty {
                        Section("Warnings") {
                            ForEach(model.engineState.warnings, id: \.self) { Text($0).font(.footnote) }
                        }
                    }
                }
            }
            .navigationTitle("Input")
            .toolbar { Button("Done") { dismiss() } }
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
            Picker("Microphone", selection: $port) {
                Text("Automatic").tag("")
                ForEach(model.inputs) { Text($0.name).tag($0.id) }
            }
            if let input, !input.dataSources.isEmpty {
                Picker("Position", selection: $source) {
                    Text("Automatic").tag(-1)
                    ForEach(input.dataSources) { Text($0.name).tag($0.id) }
                }
            }
            if let ds = dataSource, !ds.supportedPatterns.isEmpty {
                Picker("Pattern", selection: $pattern) {
                    Text("Automatic").tag("")
                    ForEach(ds.supportedPatterns, id: \.self) { Text($0.capitalized).tag($0) }
                }
            }
            Picker("Sample rate", selection: $rate) {
                ForEach(Self.rates, id: \.self) { r in Text(r == r.rounded() && Int(r) % 1000 == 0 ? "\(Int(r) / 1000) kHz" : String(format: "%.2f kHz", r / 1000)).tag(r) }
            }
            Picker("Channels", selection: $channels) {
                ForEach(1...maxChannels, id: \.self) { Text($0 == 1 ? "Mono" : $0 == 2 ? "Stereo" : "\($0)").tag($0) }
            }
            Picker("Format", selection: $format) {
                ForEach(StaticCatalogue.formatChoices, id: \.self) { Text($0.title).tag($0.value.stringValue ?? "") }
            }
            Button {
                if model.telemetry.audioConnected { confirm = true } else { use() }
            } label: {
                HStack {
                    Text(switching ? "Switching" : isCurrent ? "In use" : "Use this input")
                    Spacer()
                    if switching { MiniSpinner() }
                }
            }
            .disabled(isCurrent || switching || model.isApplying)
        }
        .alert(Modals.title(Modals.changeWhileStreaming), isPresented: $confirm) {
            Button("Switch") { use() }
            Button("Cancel", role: .cancel) {}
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
                LabeledContent("Type", value: input.type)
                LabeledContent("Channels", value: "\(input.channels)")
                LabeledContent("UID", value: input.id)
            }
            ForEach(input.dataSources) { d in
                Section(d.name + (input.selectedDataSource == d.id ? " (selected)" : "")) {
                    LabeledContent("ID", value: "\(d.id)")
                    LabeledContent("Location", value: d.location)
                    LabeledContent("Orientation", value: d.orientation)
                    LabeledContent("Patterns", value: d.supportedPatterns.isEmpty ? "none" : d.supportedPatterns.joined(separator: ", "))
                    LabeledContent("Current pattern", value: d.selectedPattern ?? "none")
                }
            }
        }
        .navigationTitle(input.name)
    }
}
