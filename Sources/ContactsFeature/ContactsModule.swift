import Contacts
import SwiftUI
import TetherlyKit
import L10n
import UIKit

/// Contacts as a portal feature: the PC keeps a searchable copy of the phone's contacts (list
/// first, thumbnails after, then live changes) over the data link's "contacts" service. Read only.
@MainActor
public final class ContactsModule: FeatureModule {
    public static let shared = ContactsModule()

    public let id = "contacts"
    public var title: String { L("contacts.title") }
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
                ? .attention(L("contacts.status.waitingAccess")) : .attention(L("contacts.status.allowAccess"))
        }
        return model.pcCount > 0 ? .connected(L("common.pcConnected")) : .running(L("common.waitingForPC"))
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
                        Text(model.pcCount > 0 ? L("common.pcConnected") : L("common.waitingForPC"))
                    }
                    LabeledContent(L("contacts.access"), value: model.authorized ? L("contacts.allowed") : L("contacts.off"))
                    LabeledContent(L("contacts.sent"), value: "\(model.count)")
                }
                Section {
                    Text(L("contacts.about"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if !model.authorized {
                    Button(L("common.openSettings")) { SystemSettings.open() }
                }
            }
            .navigationTitle(L("contacts.title"))
            .onAppear { model.refresh() }
        }
    }
}
