import SwiftUI
import ClipBridgeKit

struct HomeView: View {
    @EnvironmentObject private var runtime: AppRuntime
    @State private var showPairing = false
    @State private var confirmForget = false
    @State private var testing = false
    @State private var testResult: BridgeStatusResult?
    @State private var renaming = false
    @State private var renameID: UUID?
    @State private var renameText = ""

    private var health: AppHealth {
        AppHealth(serverRunning: runtime.serverRunning, keepAliveRunning: runtime.keepAliveRunning,
                  paired: runtime.pairing != nil)
    }

    private var lastRun: RunRecord? { runtime.recentRuns.max(by: { $0.id < $1.id }) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        healthIcon
                        VStack(alignment: .leading, spacing: 2) {
                            Text(health.headline).font(.headline)
                            Text(health.detail).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                } footer: {
                    Text(AppHealth.howItWorks)
                }

                pcSection

                Section("App") {
                    LabeledContent("Shortcut server", value: StatusText.server(runtime.serverRunning))
                    LabeledContent("Keep-alive", value: StatusText.keepAlive(runtime.keepAliveRunning))
                }

                Section("Last run") {
                    if let run = lastRun {
                        RunRow(run: run)
                    } else {
                        Text(StatusText.lastRun(nil)).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("ClipBridge")
            .sheet(isPresented: $showPairing) { PairingView() }
            .confirmationDialog("Forget this PC?", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Forget PC", role: .destructive) {
                    runtime.forgetPairing()
                    testResult = nil
                }
            } message: {
                Text("This removes every saved network. You will need to pair again to sync.")
            }
        }
    }

    @ViewBuilder private var pcSection: some View {
        if let pairing = runtime.pairing {
            Section("PC") {
                LabeledContent("Name", value: pairing.pcName)
                LabeledContent("Mode", value: StatusText.mode(runtime.cachedMode))
                Button {
                    runTest()
                } label: {
                    HStack {
                        Text("Test connection")
                        Spacer()
                        if testing { ProgressView() }
                    }
                }
                .disabled(testing)
                if let testResult {
                    Label(StatusText.connectionTest(testResult),
                          systemImage: testResult.reachable ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(testResult.reachable ? .green : .red)
                }
                Button("Forget PC", role: .destructive) { confirmForget = true }
            }
            networksSection
        } else {
            Section {
                Button {
                    showPairing = true
                } label: {
                    Label("Pair with PC", systemImage: "qrcode.viewfinder")
                }
            } header: {
                Text("PC")
            } footer: {
                Text("Open ClipBridge for Windows and scan its pairing code.")
            }
        }
    }

    /// One row per saved network. Tap to use it, swipe to remove, hold to rename.
    private var networksSection: some View {
        Section {
            ForEach(runtime.profiles) { profile in
                Button {
                    runtime.selectProfile(profile.id)
                    testResult = nil
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(profile.name).foregroundStyle(.primary)
                            Text("\(profile.record.host):\(profile.record.port)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if profile.id == runtime.activeProfileID {
                            Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                        }
                    }
                }
                .swipeActions {
                    Button("Remove", role: .destructive) { runtime.removeProfile(profile.id) }
                }
                .contextMenu {
                    Button("Rename") { beginRename(profile) }
                    Button("Remove", role: .destructive) { runtime.removeProfile(profile.id) }
                }
            }
            Button {
                showPairing = true
            } label: {
                Label("Add network", systemImage: "plus")
            }
        } header: {
            Text("Wi-Fi networks")
        } footer: {
            Text("The clipboard reaches the PC over Tetherly's connection (cable, Wi-Fi or Bluetooth); the pairing code only proves this phone to the PC. Hold an entry to rename it.")
        }
        .alert("Rename network", isPresented: $renaming) {
            TextField("Name", text: $renameText)
            Button("Save") { if let id = renameID { runtime.renameProfile(id, to: renameText) } }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func beginRename(_ profile: PairingProfile) {
        renameID = profile.id
        renameText = profile.name
        renaming = true
    }

    @ViewBuilder private var healthIcon: some View {
        switch health.state {
        case .ready:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.title)
        case .notPaired:
            Image(systemName: "link.circle.fill").foregroundStyle(.orange).font(.title)
        case .keepAliveOff:
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).font(.title)
        case .starting:
            ProgressView().frame(width: 30)
        }
    }

    private func runTest() {
        testing = true
        testResult = nil
        Task { @MainActor in
            let result = await runtime.testConnection()
            testResult = result
            testing = false
        }
    }
}

struct RunRow: View {
    let run: RunRecord
    var showTypes = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: symbol)
                    .foregroundStyle(StatusText.isFailure(run) ? .red : .accentColor)
                Text("\(StatusText.kind(run.kind)): \(StatusText.runStatus(run))")
                    .font(.body.weight(.medium))
                Spacer()
                TimelineView(.periodic(from: .now, by: 30)) { timeline in
                    Text(UIFormat.relative(run.at, now: timeline.date))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Text(StatusText.runDetails(run))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if showTypes, !run.utis.isEmpty {
                Text(UIFormat.utiList(run.utis))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private var symbol: String {
        switch run.kind {
        case .send: return "square.and.arrow.up"
        case .receive: return "square.and.arrow.down"
        case .status: return "antenna.radiowaves.left.and.right"
        }
    }
}
