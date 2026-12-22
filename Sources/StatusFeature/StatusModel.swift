import Foundation
import UIKit

/// Starts and stops the "status" service; sampling and sending are StatusSampler's.
@MainActor
final class StatusModel {
    static let shared = StatusModel()

    private var observing = false

    func start() {
        let sampler = StatusSampler.shared
        // start() can run again after stop(); observers are made once
        if !observing {
            observing = true
            let center = NotificationCenter.default
            // Low Power Mode and thermal changes reach the sampler on its own queue
            for name in [NSLocale.currentLocaleDidChangeNotification,
                         NSNotification.Name.NSSystemTimeZoneDidChange,
                         UIApplication.significantTimeChangeNotification] {
                center.addObserver(forName: name, object: nil, queue: .main) { _ in
                    MainActor.assumeIsolated { StatusSampler.shared.setMainThreadValues() }
                }
            }
            StatusServer.shared.onClientsChanged = { n in
                StatusServer.shared.queue.async { StatusSampler.shared.clientsChanged(n) }
            }
        }
        StatusServer.shared.start()
        sampler.start()
        sampler.setMainThreadValues()
    }

    /// Closes every PC channel (new ones wait until the next start).
    func stop() {
        StatusSampler.shared.stop()
        StatusServer.shared.stop()
    }

    func refresh() {
        StatusSampler.shared.sampleNow()
    }
}
