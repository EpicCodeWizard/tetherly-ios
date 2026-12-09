import SwiftUI

// No longer the entry point (the portal is); kept for reference.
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
                        Text(model.pcCount > 0 ? "PC connected" : "Waiting for the PC")
                    }
                } footer: {
                    Text("Open Status Mirror on the PC with this iPhone plugged in. This app keeps running in the background.")
                }
                Section {
                    Toggle("Send debug rows every second", isOn: $debugEverySecond)
                } footer: {
                    Text("Off: the PC gets them on every battery change and at least every 30 seconds.")
                }
                Section("Battery debug: every source, unrounded") {
                    ForEach(model.debugRows) { row in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.source + "  " + row.name).font(.caption).foregroundStyle(.secondary)
                            Text(row.value).font(.body.monospaced()).textSelection(.enabled)
                        }
                    }
                }
                Section("Battery") {
                    LabeledContent("Level", value: model.percent < 0 ? "Unknown" : "\(model.percent)%")
                    LabeledContent("Source", value: model.exact ? "Exact" : "Rounded to 5%")
                    LabeledContent("Power", value: model.full ? "Full" : model.charging ? "Charging"
                                   : model.pluggedIn ? "Plugged in, not charging" : "On battery")
                    LabeledContent("Low Power Mode", value: model.lowPower ? "On" : "Off")
                    LabeledContent("Thermal state", value: model.thermal.capitalized)
                }
            }
            .navigationTitle("Status Mirror")
            // debug rows are collected only while on screen
            .onAppear { model.screenVisible(true) }
            .onDisappear { model.screenVisible(false) }
            .onChange(of: scenePhase) { _, now in model.screenVisible(now == .active) }
        }
    }
}
