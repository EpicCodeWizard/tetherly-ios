import SwiftUI
import ClipBridgeKit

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
                    Text("Recent runs")
                } footer: {
                    Text("Only counts, sizes, types and timings are kept. Clipboard content is never stored.")
                }

                Section("App") {
                    LabeledContent("Protocol", value: "\(ClipBridgeProtocol.version)")
                    LabeledContent("Shortcut port", value: "\(ClipBridgeProtocol.localControlPort)")
                    LabeledContent("PC link", value: "data link, service \"\(ClipboardChannel.service)\"")
                    LabeledContent("Mode", value: StatusText.mode(runtime.cachedMode))
                }
            }
            .navigationTitle("Diagnostics")
        }
    }
}
