import BackgroundTasks
import SwiftUI
import Common
import UIKit
import L10n

/// Tetherly as a portal feature; the server starts from `AppModel.onReady()`.
@MainActor
public final class FilesModule: FeatureModule {
    public static let shared = FilesModule()

    public let id = "files"
    public var title: String { L("files.title") }
    public let systemImage = "folder"
    public let portraitOnly = false
    public let feed = StatusFeed()
    public private(set) var isRunning = false

    private var model: AppModel?

    private init() {}

    /// Must run before launch finishes (BGTaskScheduler rule). Registers only.
    public func registerBackgroundTasks() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: AppModel.scanTaskID, using: .main) { task in
            guard let task = task as? BGProcessingTask else { return task.setTaskCompleted(success: false) }
            MainActor.assumeIsolated {
                guard let model = FilesModule.shared.model, FilesModule.shared.isRunning else {
                    return task.setTaskCompleted(success: false)
                }
                model.runBackgroundScan(task)
            }
        }
    }

    private func ensureModel() -> AppModel {
        if let model { return model }
        UIScrollView.appearance().delaysContentTouches = false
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
            // the phone has no Files screen: a first launch indexes without the onboarding view
            // (no folder picker, so only the app's own and well-known roots are granted)
            Task {
                await m.bootstrap()
                if m.showOnboarding { m.runFullProbe { m.completeOnboarding() } }
            }
        }
        refreshStatus()
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        model?.stopFilesServer()
        refreshStatus()
    }

    public func currentStatus() -> FeatureStatus {
        guard let m = model else { return .starting(L("files.status.starting")) }
        if m.showOnboarding { return .starting(L("files.status.indexing")) }
        if !m.ready { return .starting(m.loadingPhase) }
        if !m.filesServerRunning { return .starting(L("files.status.startingServer")) }
        let link = DriveLink.shared
        if link.channels > 0 { return .connected(link.statusText) }
        return .running(link.statusText)
    }

    public func scenePhaseChanged(_ phase: ScenePhase) {
        guard let m = model else { return }
        if phase == .background { m.enteredBackground() }
        if phase == .active, m.ready { m.runIncrementalProbe(onForeground: true) }
    }

    public func accepts(_ url: URL) -> Bool { url.isFileURL }

    public func handle(_ url: URL) -> Bool {
        ensureModel().handleIncoming(url)
        return true
    }

    public func makeRootView() -> AnyView {
        AnyView(RootView().environment(ensureModel()))
    }
}
