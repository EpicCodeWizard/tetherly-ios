import SwiftUI
import ClipBridgeKit
import L10n

struct DiagnosticsView: View {
    @EnvironmentObject private var runtime: AppRuntime

    private var runs: [RunRecord] { runtime.recentRuns.sorted { $0.id > $1.id } }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if runs.isEmpty {
                        Text(StatusText.lastRun(nil)).foregroundStyle(.secondary)
                    } else {
                        ForEach(runs) { run in
                            RunRow(run: run, showTypes: true)
                        }
                    }
                } header: {
                    Text(L("clipboard.diagnostics.recentRuns"))
                } footer: {
                    Text(L("clipboard.diagnostics.recentRunsFooter"))
                }

                Section(L("clipboard.diagnostics.appSection")) {
                    LabeledContent(L("clipboard.diagnostics.protocol"), value: "\(ClipBridgeProtocol.version)")
                    LabeledContent(L("clipboard.diagnostics.shortcutPort"), value: "\(ClipBridgeProtocol.localControlPort)")
                    LabeledContent(L("clipboard.diagnostics.pcLink"), value: L("clipboard.diagnostics.pcLinkValue", ["service": ClipboardChannel.service]))
                    LabeledContent(L("clipboard.diagnostics.mode"), value: StatusText.mode(runtime.cachedMode))
                }
            }
            .navigationTitle(L("clipboard.diagnostics.navTitle"))
        }
    }
}
