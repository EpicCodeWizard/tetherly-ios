import SwiftUI
import L10n

// not the entry point (the portal in Sources/Tetherly is); kept for reference
struct StatusMirrorApp: App {
    @Environment(\.scenePhase) private var phase

    init() {
        MainActor.assumeIsolated {
            StatusModel.shared.start()
            KeepAlive.shared.start()
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView(model: StatusModel.shared)
        }
        .onChange(of: phase) { _, now in
            if now == .active {
                KeepAlive.shared.start()
                StatusModel.shared.refresh()
            }
        }
    }
}

struct ContentView: View {
    let model: StatusModel
    @AppStorage(StatusSampler.debugEverySecondKey) private var debugEverySecond = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Image(systemName: model.pcCount > 0 ? "checkmark.circle.fill" : "cable.connector")
                            .foregroundStyle(model.pcCount > 0 ? .green : .secondary)
                        Text(model.pcCount > 0 ? L("status.pcConnected") : L("status.waitingForPC"))
                    }
                } footer: {
                    Text(L("status.connectionFooter"))
                }
                Section {
                    Toggle(L("status.debugEverySecond"), isOn: $debugEverySecond)
                } footer: {
                    Text(L("status.debugEverySecondFooter"))
                }
                Section(L("status.batteryDebugSection")) {
                    ForEach(model.debugRows) { row in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.source + "  " + row.name).font(.caption).foregroundStyle(.secondary)
                            Text(row.value).font(.body.monospaced()).textSelection(.enabled)
                        }
                    }
                }
                Section(L("status.battery.section")) {
                    LabeledContent(L("status.battery.level"), value: model.percent < 0 ? L("status.battery.levelUnknown") : L("status.battery.levelPercent", ["percent": String(model.percent)]))
                    LabeledContent(L("status.battery.source"), value: model.exact ? L("status.battery.sourceExact") : L("status.battery.sourceRounded"))
                    LabeledContent(L("status.battery.power"), value: model.full ? L("status.battery.powerFull") : model.charging ? L("status.battery.powerCharging")
                                   : model.pluggedIn ? L("status.battery.powerPluggedNotCharging") : L("status.battery.powerOnBattery"))
                    LabeledContent(L("status.battery.lowPowerMode"), value: model.lowPower ? L("common.on") : L("common.off"))
                    LabeledContent(L("status.battery.thermalState"), value: model.thermal.capitalized)
                }
            }
            .navigationTitle(L("status.navTitle"))
            // debug rows are collected only while on screen
            .onAppear { model.screenVisible(true) }
            .onDisappear { model.screenVisible(false) }
            .onChange(of: scenePhase) { _, now in model.screenVisible(now == .active) }
        }
    }
}
