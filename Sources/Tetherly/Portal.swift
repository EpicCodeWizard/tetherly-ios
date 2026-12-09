import Combine
import Observation
import SwiftUI
import TetherlyKit

@MainActor @Observable
final class Portal {
    let features: [any FeatureModule]
    private(set) var statuses: [String: FeatureStatus] = [:]
    private(set) var on: Set<String> = []
    /// Lets the PiP hosts re-check their views once a second.
    private(set) var tick = 0
    var presented: String?
    /// A URL for a feature that is switched off; the portal asks before turning it on.
    var pendingURL: (feature: String, url: URL)?

    @ObservationIgnored private var subscriptions: [AnyCancellable] = []
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private var restored = false

    private static func key(_ id: String) -> String { "tetherly.feature.\(id).on" }

    init(features: [any FeatureModule]) {
        self.features = features
        for f in features {
            statuses[f.id] = .stopped
            if UserDefaults.standard.bool(forKey: Self.key(f.id)) { on.insert(f.id) }
            // StatusFeed is main-actor isolated; receive(on:) only added a run loop turn
            f.statusPublisher
                .sink { [weak self] status in
                    MainActor.assumeIsolated { self?.statuses[f.id] = status }
                }
                .store(in: &subscriptions)
        }
    }

    func feature(_ id: String) -> (any FeatureModule)? { features.first { $0.id == id } }

    /// Real-time features start first. The microphone's exclusive audio claim must land before the
    /// keep-alive sets up its engine and category, or both are torn down again in its first second.
    static let startOrder = ["microphone", "camera"]

    /// Real-time features start in this run loop turn, others each in a later turn, so their set-up
    /// never delays a real-time feature's queue start.
    func startSavedFeatures() {
        guard !restored else { return }
        restored = true
        let wanted = features.filter { on.contains($0.id) }
        let realtime = Self.startOrder.compactMap { id in wanted.first { $0.id == id } }
        for f in realtime { f.start() }
        for f in wanted where !Self.startOrder.contains(f.id) {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.on.contains(f.id) else { return }
                    f.start()
                    f.refreshStatus()
                }
            }
        }
        startTicker()
    }

    func isOn(_ id: String) -> Bool { on.contains(id) }

    func setOn(_ id: String, _ value: Bool) {
        guard let f = feature(id) else { return }
        UserDefaults.standard.set(value, forKey: Self.key(id))
        if value {
            on.insert(id)
            f.start()
        } else {
            on.remove(id)
            if presented == id { present(nil) }
            f.stop()
        }
        f.refreshStatus()
    }

    func present(_ id: String?) {
        presented = id
        OrientationLock.set(portraitOnly: id.flatMap { feature($0)?.portraitOnly } ?? false)
    }


    func open(_ url: URL) {
        startSavedFeatures() // a cold launch from a URL can arrive before the first screen appears
        guard let f = features.first(where: { $0.accepts(url) }) else { return }
        guard f.isRunning else {
            pendingURL = (f.id, url)
            present(nil)
            return
        }
        if f.handle(url) { present(f.id) }
    }

    func turnOnAndOpenPending() {
        guard let pending = pendingURL else { return }
        pendingURL = nil
        setOn(pending.feature, true)
        open(pending.url)
    }


    func scenePhaseChanged(_ phase: ScenePhase) {
        for f in features where f.isRunning { f.scenePhaseChanged(phase) }
        if phase == .active {
            if ticker == nil { startTicker() } else { refreshAll() }
        } else {
            stopTicker()
        }
    }

    private func refreshAll() {
        tick &+= 1
        for f in features { f.refreshStatus() }
    }

    private func startTicker() {
        guard ticker == nil else { return }
        refreshAll()
        // the tolerance lets iOS fold it into other wakeups
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAll() }
        }
        t.tolerance = 0.25
        RunLoop.main.add(t, forMode: .default)
        ticker = t
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }
}
