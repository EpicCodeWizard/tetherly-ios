import Foundation
import Observation
import UIKit

/// Main-thread state for the Status screen and the portal; sampling and sending are StatusSampler's.
@MainActor
@Observable
final class StatusModel {
    static let shared = StatusModel()

    var percent = -1                 // exact 0...100, -1 when unknown
    var exact = false  // from IOKit, not UIDevice's 5% steps
    var charging = false
    var pluggedIn = false  // charging, full or paused
    var full = false
    var lowPower = false
    var thermal = "nominal"
    var pcCount = 0
    var debugRows: [BatteryDebug.Row] = []

    private var observing = false

    func start() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let sampler = StatusSampler.shared
        // start() can run again after stop(); observers are made once
        if !observing {
            observing = true
            let center = NotificationCenter.default
            // power, Low Power Mode and thermal changes reach the sampler on its own queue
            for name in [UIDevice.batteryLevelDidChangeNotification,
                         UIDevice.batteryStateDidChangeNotification,
                         NSLocale.currentLocaleDidChangeNotification,
                         NSNotification.Name.NSSystemTimeZoneDidChange,
                         UIApplication.significantTimeChangeNotification] {
                center.addObserver(forName: name, object: nil, queue: .main) { _ in
                    MainActor.assumeIsolated { StatusSampler.shared.setMainThreadValues() }
                }
            }
            sampler.onValues = { values, rows in
                MainActor.assumeIsolated { StatusModel.shared.apply(values, rows) }
            }
            StatusServer.shared.onClientsChanged = { n in
                StatusServer.shared.queue.async { StatusSampler.shared.clientsChanged(n) }
                Task { @MainActor in StatusModel.shared.pcCount = n }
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
        pcCount = 0
    }

    func refresh() {
        StatusSampler.shared.sampleNow()
    }

    func screenVisible(_ visible: Bool) {
        StatusSampler.shared.setScreenVisible(visible)
    }

    private func apply(_ v: StatusSampler.Values, _ rows: [BatteryDebug.Row]?) {
        // @Observable notifies on every set, equal or not
        if percent != v.percent { percent = v.percent }
        if exact != v.exact { exact = v.exact }
        if charging != v.charging { charging = v.charging }
        if pluggedIn != v.pluggedIn { pluggedIn = v.pluggedIn }
        if full != v.full { full = v.full }
        if lowPower != v.lowPower { lowPower = v.lowPower }
        if thermal != v.thermal { thermal = v.thermal }
        if let rows { debugRows = rows }
    }
}
