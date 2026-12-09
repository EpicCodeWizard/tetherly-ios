import SwiftUI
import LinkProbe
import TetherlyKit
import UIKit

struct PortalRoot: View {
    @Bindable var portal: Portal

    var body: some View {
        ZStack {
            if let id = portal.presented, let feature = portal.feature(id) {
                FeatureScreen(portal: portal, feature: feature)
            } else {
                PortalList(portal: portal)
            }
        }
        // PiP sources must be in the visible hierarchy; this small is enough
        .overlay(alignment: .bottomTrailing) { PiPSources(portal: portal) }
        .onAppear { portal.startSavedFeatures() }
        .alert(pendingTitle, isPresented: pendingBinding) {
            Button("Turn on") { portal.turnOnAndOpenPending() }
            Button("Cancel", role: .cancel) { portal.pendingURL = nil }
        } message: {
            Text("Turn it on to open this link.")
        }
    }

    private var pendingTitle: String {
        guard let id = portal.pendingURL?.feature, let f = portal.feature(id) else { return "" }
        return "\(f.title) is off"
    }

    private var pendingBinding: Binding<Bool> {
        Binding(get: { portal.pendingURL != nil }, set: { if !$0 { portal.pendingURL = nil } })
    }
}

private struct PortalList: View {
    @Bindable var portal: Portal

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(portal.features, id: \.id) { feature in
                        FeatureRow(portal: portal, feature: feature)
                    }
                } footer: {
                    Text("Screen mirroring needs no app on the phone. It works over the cable on its own.")
                }
                Section("Background") {
                    LabeledContent("Keep-alive", value: KeepAlive.shared.summary)
                    LabeledContent("Audio session", value: AudioSessionPolicy.shared.description)
                }
                Section("Developer") {
                    NavigationLink("Link probe (developer)") { LinkProbeDevView() }
                }
                Section {
                    LabeledContent("iOS", value: UIDevice.current.systemVersion)
                    ForEach(OSFeatures.missing, id: \.feature) { m in
                        LabeledContent {
                            Text("Needs \(m.needs)")
                        } label: {
                            Text(m.feature)
                            if let f = m.fallback { Text(f) }
                        }
                    }
                } header: {
                    Text("This device")
                } footer: {
                    Text(OSFeatures.missing.isEmpty
                         ? "Every feature is available on this iOS version."
                         : "These need a newer iOS. Where a line says what happens instead, that is used here. Everything else works.")
                }
            }
            .navigationTitle("Tetherly")
        }
    }
}

private struct FeatureRow: View {
    @Bindable var portal: Portal
    let feature: any FeatureModule

    var body: some View {
        let on = portal.isOn(feature.id)
        let status = portal.statuses[feature.id] ?? .stopped
        HStack(spacing: 12) {
            Button { portal.present(feature.id) } label: {
                HStack(spacing: 12) {
                    Image(systemName: feature.systemImage)
                        .font(.title3)
                        .frame(width: 30)
                        .foregroundStyle(on ? Color.accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(feature.title)
                        Text(on ? status.text : "Stopped")
                            .font(.footnote)
                            .foregroundStyle(on ? status.color : .secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Toggle(feature.title, isOn: Binding(get: { on }, set: { portal.setOn(feature.id, $0) }))
                .labelsHidden()
        }
    }
}

private struct FeatureScreen: View {
    @Bindable var portal: Portal
    let feature: any FeatureModule

    var body: some View {
        Group {
            if portal.isOn(feature.id) {
                feature.makeRootView()
            } else {
                OffView(portal: portal, feature: feature)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) { bar }
    }

    private var bar: some View {
        HStack {
            Button { portal.present(nil) } label: {
                Label("Features", systemImage: "chevron.left")
            }
            Spacer()
            Text(feature.title).font(.headline)
            Spacer()
            Label("Features", systemImage: "chevron.left").hidden()
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .background(.bar)
    }
}

private struct OffView: View {
    @Bindable var portal: Portal
    let feature: any FeatureModule

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: feature.systemImage)
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("\(feature.title) is off")
                .font(.title3)
            Button("Turn on") { portal.setOn(feature.id, true) }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemGroupedBackground))
    }
}

private struct PiPSources: View {
    @Bindable var portal: Portal

    var body: some View {
        // re-evaluated each tick, so a source taken by a screen that went away comes back
        let token = portal.tick
        let _ = portal.statuses
        HStack(spacing: 0) {
            HostedView(KeepAlive.shared.cardView, token: token).frame(width: 2, height: 2)
            ForEach(portal.features, id: \.id) { feature in
                if feature.id != portal.presented, let view = feature.pipSourceView {
                    HostedView(view, token: token).frame(width: 2, height: 2)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

extension FeatureStatus {
    var color: Color {
        switch self {
        case .connected: return .green
        case .attention: return .orange
        case .error: return .red
        case .running: return .primary
        case .stopped, .starting: return .secondary
        }
    }
}
