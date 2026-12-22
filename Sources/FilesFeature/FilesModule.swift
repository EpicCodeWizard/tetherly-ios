import SwiftUI
import Common
import UIKit

/// Tetherly as a portal feature; the server starts once `AppModel.bootstrap()` is done.
@MainActor
public final class FilesModule: FeatureModule {
    public static let shared = FilesModule()

    public let id = "files"
    public private(set) var isRunning = false

    private var model: AppModel?

    private init() {}

    private func ensureModel() -> AppModel {
        if let model { return model }
        let m = AppModel()
        model = m
        return m
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        let m = ensureModel()
        if m.ready {
            m.startFilesServer()
        } else {
            Task { await m.bootstrap() }
        }
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        model?.stopFilesServer()
    }

    public func scenePhaseChanged(_ phase: ScenePhase) {}

    public func accepts(_ url: URL) -> Bool { url.isFileURL }

    public func handle(_ url: URL) -> Bool {
        ensureModel().handleIncoming(url)
        return true
    }

    /// The locations the PC's drive serves (saved folder and drive bookmarks), by name.
    public var grantedLocations: [String] {
        ensureModel().locations.items.map(\.name)
    }

    /// Setup's file access step: the folder picker, its picks saved as locations. `done` gets
    /// every granted location and the names that could not be added.
    public func chooseLocations(_ done: @escaping @MainActor (_ granted: [String], _ failed: [String]) -> Void) {
        let m = ensureModel()
        m.pickLocations { _, failed in
            done(m.locations.items.map(\.name), failed)
        }
    }
}
