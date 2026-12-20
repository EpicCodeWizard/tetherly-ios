import ClipboardCore
import ClipboardFeature
import DataLink
import L10n
import SwiftUI
import Common
import UIKit

/// Setup (a scanned code, or the bond truly gone), then connected for good: once setup is done
/// the screen is Connected, or Reconnecting while no session is up, never the connect screen.
/// The session count follows link events; a drop shows Reconnecting only after a short grace, so
/// a Bluetooth carrier that reopens never flashes the screen.
struct RootView: View {
    let portal: Portal
    @Environment(\.scenePhase) private var phase

    private var link: DataLink { DataLink.shared }
    private var connected: Bool { link.sessionCount > 0 }
    /// connected, held for the grace after a drop
    @State private var shownConnected = false
    @State private var lastTransport: TransportKind?
    @State private var grace: Task<Void, Never>?
    private static let dropGrace: Duration = .seconds(4)

    var body: some View {
        ZStack {
            Color(uiColor: .systemGroupedBackground).ignoresSafeArea()
            if Setup.shared.active {
                SetupView(setup: Setup.shared)
                    .transition(.opacity)
            } else if shownConnected || Setup.shared.done {
                ConnectedView(transport: link.activeTransport ?? lastTransport, reconnecting: !shownConnected)
                    .transition(.opacity)
            } else {
                ConnectView(askingPermissions: portal.askingPermissions)
                    .transition(.opacity)
            }
        }
        // remote control's pointer needs AssistiveTouch; a swipe down is "Not now"
        .sheet(isPresented: Binding(
            get: { AssistiveTouch.shared.showing && !Setup.shared.active && Setup.shared.grantOff == nil && Setup.shared.repair == nil },
            set: { if !$0 && AssistiveTouch.shared.showing { AssistiveTouch.shared.notNow() } }
        )) { AssistiveTouchSheet() }
        .animation(.smooth, value: shownConnected)
        .animation(.smooth, value: Setup.shared.active)
        .onAppear { follow(connected) }
        .onChange(of: connected) { _, now in follow(now) }
        .onChange(of: link.activeTransport) { _, t in if let t { lastTransport = t } }
        // the Bluetooth link down with nothing else up: iOS's power alert and the card, once
        .onAppear { Setup.shared.linkChanged() }
        .onChange(of: link.sessionCount) { _, _ in Setup.shared.linkChanged() }
        .onChange(of: link.upTransports) { _, _ in Setup.shared.linkChanged() }
        .onChange(of: Setup.shared.done) { _, _ in Setup.shared.linkChanged() }
        .onChange(of: Setup.shared.active) { _, _ in Setup.shared.linkChanged() }
        .onChange(of: phase) { _, p in if p == .active { Setup.shared.linkChanged() } }
        // PiP sources must be in the visible hierarchy; this small is enough
        .overlay(alignment: .bottomTrailing) { PiPSources(portal: portal) }
        // Bluetooth not allowed for Tetherly
        .overlay(alignment: .bottom) {
            if let note = Setup.shared.bluetoothNote {
                BluetoothNoteCard(note: note)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.smooth, value: Setup.shared.bluetoothNote)
        // the PC's Pair Bluetooth runs with no setup screen: its grant sheet (contacts sync,
        // notifications) shows over this one. The setup screen shows its own
        // the PC's Repair Bluetooth: one sheet for the whole run, a grant it needs shows inside it
        // (two sheets taking turns made iOS close and open them in a loop)
        .sheet(isPresented: Binding(get: { !Setup.shared.active && Setup.shared.repair != nil },
                                    set: { _ in })) {
            // full height and opaque: the connected screen never shows through it
            RepairSheet(setup: Setup.shared)
                .presentationDetents([.large])
                .presentationDragIndicator(.hidden)
                .presentationBackground(Color(uiColor: .systemGroupedBackground))
        }
        .sheet(isPresented: Binding(get: { !Setup.shared.active && Setup.shared.repair == nil && Setup.shared.grantOff != nil },
                                    set: { if !$0 { Setup.shared.grantOff = nil } })) {
            let s = Setup.shared
            GrantOffSheet(kind: s.grantOff ?? "contacts", pcName: s.pcName ?? L("setup.yourPC"),
                          skip: { s.skipGrant() })
                .presentationDetents([.medium, .large])
        }
    }

    private func follow(_ now: Bool) {
        grace?.cancel()
        grace = nil
        if now {
            shownConnected = true
            return
        }
        guard shownConnected else { return }
        grace = Task { @MainActor in
            try? await Task.sleep(for: Self.dropGrace)
            guard !Task.isCancelled, !connected else { return }
            shownConnected = false
        }
    }
}

/// Bluetooth is not allowed for Tetherly: what to do, with Open Settings. Bluetooth off has no
/// card (iOS's own alert asks for it).
private struct BluetoothNoteCard: View {
    let note: Setup.BluetoothNote

    private var title: String { L("app.bluetoothNote.title") }
    private var detail: String { L("app.bluetoothNote.detail") }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.headline)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button(L("common.openSettings")) { SystemSettings.open() }
                    .buttonStyle(.borderedProminent)
                Button(L("common.notNow")) { Setup.shared.dismissBluetoothNote() }
                    .buttonStyle(.bordered)
            }
        }
        .padding(18)
        .frame(maxWidth: 560, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }
}

private struct ConnectView: View {
    let askingPermissions: Bool
    @State private var scanning = false

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                VStack(spacing: 12) {
                    Image(systemName: "display")
                        .font(.system(size: 64, weight: .regular))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text(L("connect.title"))
                        .font(.largeTitle.bold())
                        .multilineTextAlignment(.center)
                    Text(L("connect.subtitle"))
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 48)

                VStack(spacing: 0) {
                    WayRow(symbol: "cable.connector", title: L("connect.ways.cable.title"),
                           detail: L("connect.ways.cable.detail"))
                    Divider().padding(.leading, 60)
                    WayRow(symbol: "wifi", title: L("connect.ways.wifi.title"),
                           detail: L("connect.ways.wifi.detail"))
                    Divider().padding(.leading, 60)
                    WayRow(symbol: "antenna.radiowaves.left.and.right", title: L("connect.ways.bluetooth.title"),
                           detail: L("connect.ways.bluetooth.detail"))
                }
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 26, style: .continuous))

                Button(L("connect.scanButton")) { scanning = true }
                    .buttonStyle(.borderedProminent)

                if askingPermissions {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(L("connect.askingAccess"))
                            .foregroundStyle(.secondary)
                    }
                    .font(.footnote)
                } else {
                    Text(L("connect.keepOpen"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 32)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .sheet(isPresented: $scanning) {
            VStack(spacing: 20) {
                Text(L("connect.scanSheet.hint"))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                QRScanner { _ in scanning = false }
                Button(L("common.cancel")) { scanning = false }
                    .buttonStyle(.bordered)
            }
            .padding(24)
            .presentationDetents([.large])
        }
    }
}

private struct WayRow: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.semibold))
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .accessibilityElement(children: .combine)
    }
}

private struct ConnectedView: View {
    let transport: TransportKind?
    /// set up, but no session is up now: the link comes back by itself
    var reconnecting = false
    @State private var confirmRepair = false
    @State private var clipboardSetup = false

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            VStack(spacing: 16) {
                Group {
                    if reconnecting {
                        ProgressView()
                            .controlSize(.large)
                            .frame(width: 96, height: 96)
                    } else {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 96, weight: .regular))
                            .foregroundStyle(.green)
                    }
                }
                .accessibilityHidden(true)
                Text(reconnecting ? L("connected.reconnecting") : L("connected.title"))
                    .font(.largeTitle.bold())
                if reconnecting {
                    Text(L("connected.reconnectingHint"))
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                } else if let via {
                    Text(via)
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            if reconnecting {
                // the PC may have moved on (its setup was reset): start over from this side
                Button(L("connected.repairButton")) { confirmRepair = true }
                    .buttonStyle(.bordered)
                    .padding(.top, 8)
            }
            Button {
                clipboardSetup = true
            } label: {
                Label(ShortcutGuide.setupButton, systemImage: "doc.on.clipboard")
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 8)
            Spacer()
            VStack(spacing: 6) {
                Text(L("connected.keepOpen.title"))
                    .font(.headline)
                Text(L("connected.keepOpen.detail"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .padding(.bottom, 32)
            .accessibilityElement(children: .combine)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity)
        .alert(L("connected.repairAlert.title"), isPresented: $confirmRepair) {
            Button(L("common.cancel"), role: .cancel) {}
            Button(L("connected.repairAlert.confirm"), role: .destructive) { Self.forgetPC() }
        } message: {
            Text(L("connected.repairAlert.message"))
        }
        .sheet(isPresented: $clipboardSetup) { ClipboardSetupSheet() }
        // the link came back while the question was up: nothing to re-pair
        .onChange(of: reconnecting) { _, now in if !now { confirmRepair = false } }
    }

    /// Clears everything kept about the PC on this side only, then shows setup (scan the code).
    @MainActor
    private static func forgetPC() {
        DataLink.shared.forgetPC()
        ClipboardModule.shared.forgetPC()
        Setup.shared.bondLost("forgotten on the iPhone (Re-pair to Windows)")
    }

    private var via: String? {
        switch transport {
        case .wired: return L("connected.via.wired")
        case .wifi: return L("connected.via.wifi")
        case .bluetooth: return L("connected.via.bluetooth")
        case nil: return nil
        }
    }
}

/// Keeps the keep-alive card and each running feature's PiP source on screen. Camera's source
/// appears once its model is running; Observation re-renders this when that changes.
private struct PiPSources: View {
    let portal: Portal

    var body: some View {
        let _ = portal.started
        HStack(spacing: 0) {
            HostedView(KeepAlive.shared.cardView).frame(width: 2, height: 2)
            ForEach(portal.features, id: \.id) { feature in
                if let view = feature.pipSourceView {
                    HostedView(view).frame(width: 2, height: 2)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
