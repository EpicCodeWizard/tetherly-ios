import BackgroundTasks
import SwiftUI
import UIKit

// not the entry point (the portal in Sources/Tetherly is); kept for reference
struct TetherFilesApp: App {
    @State private var model: AppModel
    @Environment(\.scenePhase) private var phase

    init() {
        UIScrollView.appearance().delaysContentTouches = false
        let model = AppModel()
        _model = State(initialValue: model)
        BGTaskScheduler.shared.register(forTaskWithIdentifier: AppModel.scanTaskID, using: .main) { task in
            guard let task = task as? BGProcessingTask else { return task.setTaskCompleted(success: false) }
            MainActor.assumeIsolated { model.runBackgroundScan(task) }
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .onOpenURL { model.handleIncoming($0) }
        }
        .onChange(of: phase) { _, p in
            if p == .background { model.enteredBackground() }
            if p == .active, model.ready { model.runIncrementalProbe(onForeground: true) }
        }
    }
}
