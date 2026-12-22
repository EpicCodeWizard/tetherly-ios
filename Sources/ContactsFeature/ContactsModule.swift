import Contacts
import SwiftUI
import Common
import UIKit

/// Contacts as a portal feature: the PC keeps a searchable copy of the phone's contacts (list
/// first, thumbnails after, then live changes) over the data link's "contacts" service. Read only.
@MainActor
public final class ContactsModule: FeatureModule {
    public static let shared = ContactsModule()

    public let id = "contacts"
    public private(set) var isRunning = false

    private init() {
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
            }
        }
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        ContactsServer.shared.setEnabled(false)
    }

    public func scenePhaseChanged(_ phase: ScenePhase) {
        // access may have changed in Settings
        if phase == .active { ContactsServer.shared.wakeAll() }
    }
}
