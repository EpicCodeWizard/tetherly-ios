import Contacts
import SwiftUI
import TetherlyKit
import UIKit

/// Contacts as a portal feature: the PC keeps a searchable copy of the phone's contacts (list
/// first, thumbnails after, then live changes) over the data link's "contacts" service. Read only.
@MainActor
public final class ContactsModule: FeatureModule {
    public static let shared = ContactsModule()

    public let id = "contacts"
    public let title = "Contacts"
    public let systemImage = "person.crop.circle"
    public let portraitOnly = false
    public let feed = StatusFeed()
    public private(set) var isRunning = false
    let model = ContactsModel()

    private init() {
        ContactsServer.shared.onSessionsChanged = { [weak self] n in
            MainActor.assumeIsolated {
                self?.model.pcCount = n
                self?.model.refresh()
                self?.refreshStatus()
            }
        }
        // registered while off too: the PC's channel waits for start() instead of failing
        ContactsServer.shared.register()
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        ContactsServer.shared.setEnabled(true)
        if CNContactStore.authorizationStatus(for: .contacts) == .notDetermined {
            Task { @MainActor in
                _ = try? await CNContactStore().requestAccess(for: .contacts)
                ContactsServer.shared.wakeAll()
                self.model.refresh()
                self.refreshStatus()
            }
        }
        model.refresh()
        refreshStatus()
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        ContactsServer.shared.setEnabled(false)
        refreshStatus()
    }

    public func currentStatus() -> FeatureStatus {
        if !ContactsSource.authorized {
            return CNContactStore.authorizationStatus(for: .contacts) == .notDetermined
                ? .attention("Waiting for Contacts access") : .attention("Allow Contacts access in Settings")
        }
        return model.pcCount > 0 ? .connected("PC connected") : .running("Waiting for the PC")
    }

    public func scenePhaseChanged(_ phase: ScenePhase) {
        if phase == .active {
            // access may have changed in Settings
            ContactsServer.shared.wakeAll()
            model.refresh()
            refreshStatus()
        }
    }

    public func makeRootView() -> AnyView {
        AnyView(ContactsView(model: model))
    }
}

@MainActor @Observable
final class ContactsModel {
    var pcCount = 0
    var count = 0
    var authorized = false

    func refresh() {
        authorized = ContactsSource.authorized
        count = ContactsSource.shared.count
    }
}

struct ContactsView: View {
    let model: ContactsModel

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Image(systemName: model.pcCount > 0 ? "checkmark.circle.fill" : "cable.connector")
                            .foregroundStyle(model.pcCount > 0 ? .green : .secondary)
                        Text(model.pcCount > 0 ? "PC connected" : "Waiting for the PC")
                    }
                    LabeledContent("Access", value: model.authorized ? "Allowed" : "Off")
                    LabeledContent("Contacts sent", value: "\(model.count)")
                }
                Section {
                    Text("The PC keeps a searchable copy of your contacts and shows caller names. Names come first, photos after, then every change as you make it. Works over the cable, Wi-Fi and Bluetooth.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if !model.authorized {
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                }
            }
            .navigationTitle("Contacts")
            .onAppear { model.refresh() }
        }
    }
}
