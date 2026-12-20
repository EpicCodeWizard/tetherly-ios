import SwiftUI
import ClipboardCore
import L10n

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

                Section(L("clipboard.home.appSection")) {
                    LabeledContent(L("clipboard.home.shortcutServer"), value: StatusText.server(runtime.serverRunning))
                    LabeledContent(L("clipboard.home.keepAlive"), value: StatusText.keepAlive(runtime.keepAliveRunning))
                }

                Section(L("clipboard.home.lastRunSection")) {
                    if let run = lastRun {
                        RunRow(run: run)
                    } else {
                        Text(StatusText.lastRun(nil)).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle(L("clipboard.home.navTitle"))
            .sheet(isPresented: $showPairing) { PairingView() }
            .confirmationDialog(L("clipboard.home.forgetTitle"), isPresented: $confirmForget, titleVisibility: .visible) {
                Button(L("clipboard.home.forgetPC"), role: .destructive) {
                    runtime.forgetPairing()
                    testResult = nil
                }
            } message: {
                Text(L("clipboard.home.forgetMessage"))
            }
        }
    }

    @ViewBuilder private var pcSection: some View {
        if let pairing = runtime.pairing {
            Section(L("clipboard.home.pcSection")) {
                LabeledContent(L("clipboard.home.name"), value: pairing.pcName)
                LabeledContent(L("clipboard.home.mode"), value: StatusText.mode(runtime.cachedMode))
                Button {
                    runTest()
                } label: {
                    HStack {
                        Text(L("clipboard.home.testConnection"))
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
                Button(L("clipboard.home.forgetPC"), role: .destructive) { confirmForget = true }
            }
            networksSection
        } else {
            Section {
                Button {
                    showPairing = true
                } label: {
                    Label(L("clipboard.home.pairWithPC"), systemImage: "qrcode.viewfinder")
                }
            } header: {
                Text(L("clipboard.home.pcSection"))
            } footer: {
                Text(L("clipboard.home.pairFooter"))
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
                    Button(L("clipboard.home.remove"), role: .destructive) { runtime.removeProfile(profile.id) }
                }
                .contextMenu {
                    Button(L("clipboard.home.rename")) { beginRename(profile) }
                    Button(L("clipboard.home.remove"), role: .destructive) { runtime.removeProfile(profile.id) }
                }
            }
            Button {
                showPairing = true
            } label: {
                Label(L("clipboard.home.addNetwork"), systemImage: "plus")
            }
        } header: {
            Text(L("clipboard.home.networksHeader"))
        } footer: {
            Text(L("clipboard.home.networksFooter"))
        }
        .alert(L("clipboard.home.renameTitle"), isPresented: $renaming) {
            TextField(L("clipboard.home.renamePlaceholder"), text: $renameText)
            Button(L("common.save")) { if let id = renameID { runtime.renameProfile(id, to: renameText) } }
            Button(L("common.cancel"), role: .cancel) {}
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
                Text(L("clipboard.statusText.run.kindStatus", ["kind": StatusText.kind(run.kind), "status": StatusText.runStatus(run)]))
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
