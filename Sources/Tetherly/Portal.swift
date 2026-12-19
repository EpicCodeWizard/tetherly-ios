import Observation
import Permissions
import SwiftUI
import TetherlyKit

/// Runs every feature. There are no switches on the phone: the PC decides what it uses.
@MainActor @Observable
final class Portal {
    let features: [any FeatureModule]
    /// true while the first-launch permission dialogs are up
    private(set) var askingPermissions = false
    private(set) var started = false

    @ObservationIgnored private var launched = false
    /// URLs that arrive before the features start (a cold launch from a shortcut)
    @ObservationIgnored private var pendingURLs: [URL] = []

    static let askedKey = "tetherly.permissions.asked"

    init(features: [any FeatureModule]) {
        self.features = features
    }

    /// Every feature, once the PC says setup is complete (on this launch, over Bluetooth or the
    /// data link): nothing runs before that, so no feature asks for a permission or serves the PC
    /// while setup is part way. The PC saying it is not complete after all stops them again.
    func launch() async {
        guard !launched else { return }
        launched = true
        Setup.shared.onComplete = { [weak self] in self?.startAll() }
        Setup.shared.onIncomplete = { [weak self] in self?.stopAll() }
        if Setup.shared.confirmed { startAll() }
    }

    private func stopAll() {
        guard started else { return }
        started = false
        for f in features where f.isRunning { f.stop() }
    }

    /// Real-time features start first. The microphone's exclusive audio claim must land before the
    /// keep-alive sets up its engine and category, or both are torn down again in its first second.
    static let startOrder = ["microphone", "camera"]

    /// Real-time features start in this run loop turn, others each in a later turn, so their set-up
    /// never delays a real-time feature's queue start.
    private func startAll() {
        guard !started else { return }
        started = true
        let realtime = Self.startOrder.compactMap { id in features.first { $0.id == id } }
        for f in realtime { f.start() }
        for f in features where !Self.startOrder.contains(f.id) {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { f.start() }
            }
        }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let urls = self.pendingURLs
                self.pendingURLs = []
                for url in urls { self.open(url) }
            }
        }
    }

    func open(_ url: URL) {
        // the PC's setup code works before the features start
        if Setup.shared.open(url) { return }
        guard started else { pendingURLs.append(url); return }
        guard let f = features.first(where: { $0.accepts(url) }) else { return }
        if !f.isRunning { f.start() }
        _ = f.handle(url)
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        for f in features where f.isRunning { f.scenePhaseChanged(phase) }
    }
}
