import SwiftUI
import ClipBridgeKit

struct SettingsView: View {
    @EnvironmentObject private var runtime: AppRuntime

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(SettingsText.fullFidelityTitle, selection: $runtime.settings.fullFidelity) {
                        ForEach(AppSettings.FullFidelity.allCases, id: \.self) { value in
                            Text(SettingsText.fullFidelity(value).label).tag(value)
                        }
                    }
                } footer: {
                    Text(SettingsText.fullFidelity(runtime.settings.fullFidelity).detail)
                }

                Section {
                    Picker(SettingsText.keepWindowsFormatsTitle, selection: $runtime.settings.keepWindowsFormats) {
                        ForEach(AppSettings.KeepWindowsFormats.allCases, id: \.self) { value in
                            Text(SettingsText.keepWindowsFormats(value).label).tag(value)
                        }
                    }
                } footer: {
                    Text(SettingsText.keepWindowsFormats(runtime.settings.keepWindowsFormats).detail)
                }

                Section {
                    Toggle("Debug log", isOn: $runtime.debugEnabled)
                    NavigationLink("Open debug log") { DebugLogView() }
                } footer: {
                    Text("Keeps the last 100 requests and clipboard reads, including their content, on this phone only. Turning it off deletes them.")
                }
            }
            .navigationTitle("Settings")
        }
    }
}
