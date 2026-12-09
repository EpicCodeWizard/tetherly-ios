import SwiftUI
import ClipBridgeKit

struct DebugLogView: View {
    @EnvironmentObject private var runtime: AppRuntime
    @State private var expanded: Set<Int> = []

    var body: some View {
        List {
            if !runtime.debugEnabled {
                Section {
                    Toggle("Debug log", isOn: $runtime.debugEnabled)
                } footer: {
                    Text("Turn it on, then run a shortcut. Entries appear here as they happen.")
                }
            } else {
                Section {
                    Button("Open trace files in Files") { openTraceFolder() }
                } footer: {
                    Text("One file per request with the exact bytes received and sent. Files app: On My iPhone > ClipBridge > Request logs.")
                }
                if runtime.debugEntries.isEmpty {
                    Text("Nothing logged yet. Run a shortcut.")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(runtime.debugEntries.reversed()) { entry in
                Section {
                    DisclosureGroup(isExpanded: binding(for: entry.id)) {
                        ForEach(Array(entry.fields.enumerated()), id: \.offset) { _, field in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(field.name).font(.subheadline.weight(.semibold))
                                if !field.info.isEmpty {
                                    Text(field.info).font(.caption).foregroundStyle(.secondary)
                                }
                                Text(field.preview)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.vertical, 2)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.title).font(.body)
                            Text("\(entry.source), \(entry.fields.count) fields, \(entry.at.formatted(date: .omitted, time: .standard))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("Debug log")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !runtime.debugEntries.isEmpty {
                    ShareLink(item: DebugLog.export(runtime.debugEntries)) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    Button("Clear", role: .destructive) { runtime.clearDebugLog() }
                }
            }
        }
        .onChange(of: runtime.debugEntries.last?.id) { _, newest in
            // newest entry opens by itself, so a run shows up expanded
            if let newest { expanded.insert(newest) }
        }
    }

    /// Opens the Files app at Documents/Request logs (shareddocuments:// shows an app's Documents folder).
    private func openTraceFolder() {
        let path = AppRuntime.traceDirectory.path
        guard let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "shareddocuments://" + encoded) else { return }
        UIApplication.shared.open(url)
    }

    private func binding(for id: Int) -> Binding<Bool> {
        Binding(get: { expanded.contains(id) },
                set: { if $0 { expanded.insert(id) } else { expanded.remove(id) } })
    }
}
