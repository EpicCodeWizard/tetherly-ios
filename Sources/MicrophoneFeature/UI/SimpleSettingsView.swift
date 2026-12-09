import CMicSettings
import SwiftUI

struct SimpleSettingsView: View {
    let model: AppModel
    @Binding var devMode: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var refresh = 0
    @State private var confirmReset = false
    @State private var lastChanged: String?
    @State private var resetting = false
    @State private var pendingRisk: RiskWarning?
    @State private var pendingChoice: (() -> Void)?

    private var engine: SettingsEngine { .shared }

    private static let sectionFooters = ["Audio": "Lowest sends each hardware buffer as soon as the microphone fills it."]

    var body: some View {
        // store reads aren't observable; the counter re-renders without rebuilding the Form
        let _ = refresh
        NavigationStack {
            Form {
                ForEach(["Audio", "Microphone", "App"], id: \.self) { section in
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
                ExportSection(model: model)
                Section {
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
                    Text("Shows stats, benchmarks and the recorder.").settingsCaption()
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

    private func busy(_ row: SimpleRow) -> Bool {
        guard model.isApplying, let last = lastChanged else { return false }
        return last == row.key
    }

    @ViewBuilder private func rowView(_ row: SimpleRow) -> some View {
        let current = SimpleSettings.match(row, state: state, shipped: shipped)
        if row.key == "gain" {
            SliderRow(title: row.title, value: state("sess.inputGain").value?.doubleValue ?? Double(model.engineState.gain),
                      range: 0...1, step: 0.01, label: { "\(Int(($0 * 100).rounded()))%" }, busy: busy(row)) { commitGain($0) }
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
    }

    private func visibleRows(_ section: String) -> [SimpleRow] {
        SimpleSettings.rows.filter { $0.section == section }.filter { row in
            switch row.key {
            case "gain": return model.engineState.gainSettable
            default: return true
            }
        }
    }

    private func state(_ id: String) -> SettingState {
        guard let d = engine.descriptor(id) else { return .notSet }
        return engine.store.state(d)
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
        var changed: [SettingDescriptor] = []
        for id in row.ids {
            guard let d = engine.descriptor(id) else { continue }
            let target = option.values[id]
            engine.setQuietly(d, to: target == nil || target == d.shipped ? nil : target)
            changed.append(d)
        }
        model.settingsChanged(changed)
        refresh += 1
    }

    private func commitGain(_ value: Double) {
        guard let d = engine.descriptor("sess.inputGain") else { return }
        lastChanged = "gain"
        engine.setQuietly(d, to: .set(.double((value * 100).rounded() / 100)))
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
    let commit: (Double) -> Void
    @State private var draft: Double?

    var body: some View {
        let shown = draft ?? min(max(value, range.lowerBound), range.upperBound)
        let binding = Binding(get: { shown }, set: { draft = $0 })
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
