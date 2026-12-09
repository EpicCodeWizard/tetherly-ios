import CamerafySettings
import SwiftUI

struct SimpleSettingsView: View {
    let model: AppModel
    @Binding var devMode: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var refresh = 0
    @State private var confirmReset = false
    @State private var lastChanged: String?
    @State private var exporting = false
    @State private var resetting = false
    @State private var pendingRisk: RiskWarning?
    @State private var pendingChoice: (() -> Void)?

    private var engine: SettingsEngine { .shared }
    private var deviceID: String? { model.applied?.selection.deviceID }
    private var device: DeviceInfo? { deviceID.flatMap { model.device($0) } }
    private var format: FormatInfo? {
        guard let sel = model.applied?.selection, let d = model.device(sel.deviceID), d.formats.indices.contains(sel.formatIndex) else { return nil }
        return d.formats[sel.formatIndex]
    }

    private static let sectionFooters = ["Video": "Sharper adds a little delay. Low latency profile streams 1080p60 at a lower bitrate."]

    var body: some View {
        // store reads aren't observable; the counter re-renders without rebuilding the Form
        let _ = refresh
        NavigationStack {
            Form {
                ForEach(["Video", "Camera", "App"], id: \.self) { section in
                    let rows = visibleRows(section)
                    if !rows.isEmpty {
                        Section {
                            ForEach(rows) { row in
                                rowView(row).settingsRow()
                                failedNote(row)
                            }
                        } header: {
                            Text(section).settingsCaption()
                        } footer: {
                            if let footer = Self.sectionFooters[section] { Text(footer).settingsCaption() }
                        }
                    }
                }
                Section {
                    Button(action: exportStats) {
                        HStack {
                            Text("Export stats").foregroundStyle(.tint)
                            Spacer()
                            if exporting { MiniSpinner() }
                        }
                        .rowButtonLabel()
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(exporting)
                    .settingsRow()
                    Button {
                        resetting = true
                        confirmReset = true
                    } label: {
                        HStack {
                            Text("Reset all settings").foregroundStyle(.red)
                            Spacer()
                            if resetting { MiniSpinner() }
                        }
                        .rowButtonLabel()
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(resetting || model.isApplying)
                    .settingsRow()
                }
                Section {
                    NavigationLink("All settings") {
                        AllSettingsView(model: model, devMode: $devMode, developer: false)
                    }
                    .settingsRow()
                } footer: {
                    Text("Every setting. Options with a warning sign ask before they apply.").settingsCaption()
                }
                Section {
                    Toggle("Developer mode", isOn: $devMode).settingsRow()
                } footer: {
                    Text("Shows stats, benchmarks, diagnostics and private API settings.").settingsCaption()
                }
            }
            .navigationTitle("Settings")
            .onChange(of: model.isApplying) { _, applying in
                if resetting, !confirmReset, !applying { resetting = false }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .alert(pendingRisk?.title ?? "", isPresented: Binding(get: { pendingRisk != nil }, set: { if !$0 { pendingRisk = nil } }),
                   presenting: pendingRisk) { _ in
                Button("Use anyway", role: .destructive) {
                    pendingChoice?()
                    pendingChoice = nil
                }
                Button("Cancel", role: .cancel) { pendingChoice = nil }
            } message: { w in
                Text(w.message)
            }
            .alert(Modals.title(Modals.resetSettings), isPresented: $confirmReset) {
                Button("Reset", role: .destructive) {
                    engine.resetAll()
                    model.settingsBulkChanged()
                    refresh += 1
                }
                Button("Cancel", role: .cancel) { resetting = false }
            } message: {
                Text(Modals.message(Modals.resetSettings))
            }
        }
    }

    // MARK: Rows

    private func exportStats() {
        exporting = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(30))
            let report = model.report
            ShareSheet.present([report]) { exporting = false }
        }
    }

    private func busy(_ row: SimpleRow) -> Bool {
        guard model.isApplying, let last = lastChanged else { return false }
        return last == row.key || row.ids.contains(last)
    }

    private func busy(_ id: String) -> Bool { model.isApplying && lastChanged == id }

    @ViewBuilder private func rowView(_ row: SimpleRow) -> some View {
        let current = SimpleSettings.match(row, state: state, shipped: shipped)
        if row.key == "zoom" {
            let maxZoom = min(max(format?.maxZoom ?? 1, 1.1), 10)
            SliderRow(title: row.title, value: state("dev.zoom").value?.doubleValue ?? 1, range: 1...maxZoom, step: 0.1, label: { String(format: "%.1fx", $0) }, busy: busy("dev.zoom")) { commit("dev.zoom", $0, neutral: 1) }
        } else if row.key == "exposure" {
            let manualIndex = row.options.firstIndex { $0.title == "Manual" }
            picker(row, current)
            if let manualIndex, current == manualIndex, let f = format {
                let minS = max(f.minExposure, 1e-6), maxS = max(f.maxExposure, minS * 2)
                let currentS = state("dev.customExposure").value?.doubleValue ?? min(max(1.0 / 60.0, minS), maxS)
                SliderRow(title: "Shutter speed", value: log(currentS), range: log(minS)...log(maxS), step: nil,
                          label: { shutter(exp($0)) }, busy: busy("dev.customExposure")) { commitRaw("dev.customExposure", exp($0)) }
                let minISO = Double(f.minISO), maxISO = max(Double(f.maxISO), minISO + 1)
                let currentISO = state("dev.customISO").value?.doubleValue ?? min(max(100, minISO), maxISO)
                SliderRow(title: "ISO", value: currentISO, range: minISO...maxISO, step: 1,
                          label: { "\(Int($0.rounded()))" }, busy: busy("dev.customISO")) { commitRaw("dev.customISO", $0.rounded()) }
            }
        } else if row.key == "brightness" {
            SliderRow(title: row.title, value: state("dev.exposureBias").value?.doubleValue ?? 0, range: -8...8, step: 0.1, label: { abs($0) < 0.05 ? "0" : String(format: "%+.1f", $0) }, busy: busy("dev.exposureBias")) { commit("dev.exposureBias", $0, neutral: 0) }
        } else if row.key == "torch" {
            let onIndex = row.options.firstIndex { $0.title == "On" } ?? 1
            picker(row, current)
            if current == onIndex {
                SliderRow(title: "Flashlight level", value: state("dev.torchLevel").value?.doubleValue ?? 1, range: 0.1...1, step: 0.05, label: { "\(Int(($0 * 100).rounded()))%" },
                          busy: busy("dev.torchLevel"), live: { model.previewTorchLevel($0) }) { commit("dev.torchLevel", $0, neutral: 1) }
            }
        } else if row.isToggle {
            let onIndex = row.options.firstIndex { $0.title == "On" } ?? 1
            let offIndex = row.options.firstIndex { $0.title == "Off" } ?? 0
            HStack {
                Toggle(isOn: Binding(
                    get: { current == onIndex },
                    set: { request(row, $0 ? onIndex : offIndex) }
                )) {
                    HStack(spacing: 6) {
                        Text(row.title)
                        if row.options.indices.contains(where: { optionRisk(row, $0) != nil }) { RiskIcon() }
                    }
                }
                if busy(row) { MiniSpinner() }
            }
            .disabled(busy(row))
        } else {
            picker(row, current)
        }
    }

    private func picker(_ row: SimpleRow, _ current: Int?) -> some View {
        HStack {
            Picker(row.title, selection: Binding(get: { current ?? -1 }, set: { if $0 >= 0 { request(row, $0) } })) {
                ForEach(row.options.indices, id: \.self) { i in
                        if optionRisk(row, i) != nil {
                            Label(row.options[i].title, systemImage: "exclamationmark.triangle.fill").tag(i)
                        } else {
                            Text(row.options[i].title).tag(i)
                        }
                    }
                if current == nil { Text("Custom").tag(-1) }
            }
            if busy(row) { MiniSpinner() }
        }
        .disabled(busy(row))
    }

    private func visibleRows(_ section: String) -> [SimpleRow] {
        SimpleSettings.rows.filter { $0.section == section }.compactMap { row in
            var row = row
            switch row.key {
            case "stabilization":
                let modes = format?.stabilizationModes ?? []
                row.options = row.options.filter { o in
                    o.isShipped || o.values.values.contains { s in s.value?.stringValue.map { modes.contains($0) } ?? false }
                }
                if row.options.count < 2 { return nil }
            case "zoom":
                if (format?.maxZoom ?? 1) <= 1 { return nil }
            case "torch":
                if device?.hasTorch != true { return nil }
            case "hdr":
                if format?.isHDRSupported != true { return nil }
            default:
                break
            }
            let unsupported = row.ids.allSatisfy { id in
                guard let d = engine.descriptor(id) else { return true }
                if case .unsupported = SettingStatus.resolve(engine.store.state(d, device: deviceID), engine.store.result(id)) { return true }
                return false
            }
            return unsupported ? nil : row
        }
    }

    private func state(_ id: String) -> SettingState {
        guard let d = engine.descriptor(id) else { return .notSet }
        return engine.store.state(d, device: deviceID)
    }

    private func shipped(_ id: String) -> SettingState { engine.descriptor(id)?.shipped ?? .notSet }

    /// The popup a row option needs, or nil when it applies straight away.
    private func optionRisk(_ row: SimpleRow, _ index: Int) -> RiskWarning? {
        guard row.options.indices.contains(index) else { return nil }
        for (id, target) in row.options[index].values.sorted(by: { $0.key < $1.key }) {
            if let d = engine.descriptor(id), let w = Risks.warning(for: d, target) { return w }
        }
        return nil
    }

    private func request(_ row: SimpleRow, _ index: Int) {
        if let w = optionRisk(row, index) {
            pendingChoice = { choose(row, index) }
            pendingRisk = w
        } else {
            choose(row, index)
        }
    }

    @ViewBuilder private func failedNote(_ row: SimpleRow) -> some View {
        ForEach(row.ids.filter { engine.store.failure($0) != nil }, id: \.self) { id in
            VStack(alignment: .leading, spacing: 6) {
                Text("\(row.title) is marked failed on this phone: \(engine.store.failure(id) ?? ""). It is not applied until you clear the mark.")
                    .font(.footnote).foregroundStyle(.red)
                Button("Clear failed mark") {
                    engine.store.clearFailure(id)
                    refresh += 1
                }
                .font(.footnote)
            }
        }
    }

    private func choose(_ row: SimpleRow, _ index: Int) {
        guard row.options.indices.contains(index) else { return }
        let option = row.options[index]
        lastChanged = row.key
        if row.key == "exposure", option.title != "Manual" {
            for id in ["dev.customExposure", "dev.customISO"] {
                if let d = engine.descriptor(id) { engine.setQuietly(d, to: nil, device: d.perDevice ? deviceID : nil) }
            }
        }
        var changed: [SettingDescriptor] = []
        for id in row.ids {
            guard let d = engine.descriptor(id) else { continue }
            let target = option.values[id]
            let device = d.perDevice ? deviceID : nil
            engine.setQuietly(d, to: target == nil || target == d.shipped ? nil : target, device: device)
            changed.append(d)
        }
        model.settingsChanged(changed)
        refresh += 1
    }

    private func commitRaw(_ id: String, _ value: Double) {
        guard let d = engine.descriptor(id) else { return }
        lastChanged = id
        engine.setQuietly(d, to: .set(.double(value)), device: d.perDevice ? deviceID : nil)
        model.settingsChanged([d])
        refresh += 1
    }

    /// The neutral value clears the stored value.
    private func commit(_ id: String, _ value: Double, neutral: Double) {
        guard let d = engine.descriptor(id) else { return }
        lastChanged = id
        let device = d.perDevice ? deviceID : nil
        let rounded = (value * 100).rounded() / 100
        engine.setQuietly(d, to: abs(rounded - neutral) < 0.001 ? nil : .set(.double(rounded)), device: device)
        model.settingsChanged([d])
        refresh += 1
    }
}

private struct SliderRow: View {
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    let step: Double?
    let label: (Double) -> String
    var busy = false
    var live: ((Double) -> Void)? = nil
    let commit: (Double) -> Void
    @State private var draft: Double?

    var body: some View {
        let shown = draft ?? min(max(value, range.lowerBound), range.upperBound)
        let binding = Binding(get: { shown }, set: { draft = $0; live?($0) })
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text(label(shown)).monospacedDigit().foregroundStyle(.secondary)
                if busy { MiniSpinner() }
            }
            Group {
                if let step {
                    Slider(value: binding, in: range, step: step, onEditingChanged: finished)
                } else {
                    Slider(value: binding, in: range, onEditingChanged: finished)
                }
            }
            .accessibilityLabel(title)
            .accessibilityValue(label(shown))
        }
    }

    private func finished(_ editing: Bool) {
        if !editing, let d = draft {
            commit(d)
            draft = nil
        }
    }
}

private struct RiskIcon: View {
    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
            .accessibilityLabel("Asks before it applies")
    }
}
