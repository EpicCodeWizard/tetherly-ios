import SwiftUI
import ClipBridgeKit
import L10n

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
                    Toggle(L("clipboard.settings.debugLog"), isOn: $runtime.debugEnabled)
                    NavigationLink(L("clipboard.settings.openDebugLog")) { DebugLogView() }
                } footer: {
                    Text(L("clipboard.settings.debugFooter"))
                }
            }
            .navigationTitle(L("clipboard.settings.navTitle"))
        }
    }
}
