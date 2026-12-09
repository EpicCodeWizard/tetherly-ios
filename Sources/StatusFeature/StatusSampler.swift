import Foundation
import UIKit
import notify

/// Builds and sends the status line on `StatusServer.shared.queue`; `set...` entry points hop onto
/// it. Woken by power, thermal and clock changes, a PC connecting, and a 1 s heartbeat while a PC
/// or the screen is there.
final class StatusSampler: @unchecked Sendable {
    static let shared = StatusSampler()

    struct Values: Equatable {
        var percent = -1
        var exact = false
        var charging = false
        var pluggedIn = false
        var full = false
        var lowPower = false
        var thermal = "nominal"
    }

    private let server = StatusServer.shared
    private var queue: DispatchQueue { server.queue }

    // State below is only touched on `queue`.
    private var running = false
    private var timer: DispatchSourceTimer?
    private var timerOn = false
    private var notifyToken: Int32 = 0
    private var notifyRegistered = false
    private var observers: [NSObjectProtocol] = []
    private var clients = 0
    private var screenVisible = false
    private var uiLevel: Float = -1
    private var uiState: UIDevice.BatteryState = .unknown
    private var hour24 = false
    private var timePattern = "h:mm"
    private var values = Values()
    private var debugRows: [BatteryDebug.Row] = []
    private var debugJSON: [[String: String]] = []
    private var debugAt: UInt64 = 0
    private var publishedValues: Values?

    /// Debug rows are slow: refreshed on power changes, while on screen, else at most this often
    /// ("status.debugEverySecond" restores every line).
    static let debugInterval: UInt64 = 30_000_000_000
    static let debugEverySecondKey = "status.debugEverySecond"

    /// Called on the main queue with new values, and with debug rows while the screen shows.
    var onValues: ((Values, [BatteryDebug.Row]?) -> Void)?

    private init() {}


    func start() {
        queue.async { self.startOnQueue() }
    }

    func stop() {
        queue.async { self.stopOnQueue() }
    }

    @MainActor
    func setMainThreadValues() {
        let device = UIDevice.current
        let level = device.batteryLevel, state = device.batteryState
        let h24 = Self.uses24Hour(), pattern = Self.timePattern()
        queue.async {
            let powerChanged = level != self.uiLevel || state != self.uiState
            self.uiLevel = level
            self.uiState = state
            self.hour24 = h24
            self.timePattern = pattern
            self.sample(debug: powerChanged)
        }
    }

    func setScreenVisible(_ visible: Bool) {
        queue.async {
            self.screenVisible = visible
            self.publishedValues = nil
            self.updateTimer()
            if visible { self.sample(debug: true) }
        }
    }

    func sampleNow() {
        queue.async { self.sample(debug: false) }
    }


    private func startOnQueue() {
        guard !running else { return }
        running = true
        server.freshLine = { [weak self] in
            guard let self else { return nil }
            self.clients = max(self.clients, 1)
            self.updateTimer()
            return self.makeLine(debug: false)
        }
        // kIOPSNotifyAnyPowerSource; if the sandbox refuses it the heartbeat catches changes within 1 s
        notifyRegistered = notify_register_dispatch("com.apple.system.powersources", &notifyToken, queue) { [weak self] _ in
            self?.sample(debug: true)
        } == 0 // NOTIFY_STATUS_OK
        let center = NotificationCenter.default
        for name in [ProcessInfo.thermalStateDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async { self?.sample(debug: false) }
            })
        }
        updateTimer()
    }

    private func stopOnQueue() {
        guard running else { return }
        running = false
        server.freshLine = nil
        if notifyRegistered { notify_cancel(notifyToken) }
        notifyRegistered = false
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        clients = 0
        updateTimer()
    }

    /// Only call on `queue`.
    func clientsChanged(_ n: Int) {
        clients = n
        updateTimer()
    }

    private func updateTimer() {
        let want = running && (clients > 0 || screenVisible)
        guard want != timerOn else { return }
        timerOn = want
        if want {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
            t.setEventHandler { [weak self] in self?.sample(debug: false) }
            t.resume()
            timer = t
        } else {
            timer?.cancel()
            timer = nil
        }
    }

    private func sample(debug: Bool) {
        guard running, clients > 0 || screenVisible else { return }
        let line = makeLine(debug: debug)
        if clients > 0 { server.broadcastOnQueue(line) }
    }

    private func makeLine(debug: Bool) -> Data {
        var v = Values()
        if let ps = PowerSource.read() {
            v.percent = ps.percent
            v.exact = true
            v.charging = ps.charging
            v.full = ps.charged || uiState == .full
            v.pluggedIn = ps.external || uiState == .charging || uiState == .full
        } else {
            v.percent = uiLevel < 0 ? -1 : Int((uiLevel * 100).rounded())
            v.exact = false
            v.charging = uiState == .charging
            v.full = uiState == .full
            v.pluggedIn = uiState == .charging || uiState == .full
            // UIDevice's level can move without a notification
            DispatchQueue.main.async { MainActor.assumeIsolated { StatusSampler.shared.refreshUIDevice() } }
        }
        let info = ProcessInfo.processInfo
        v.lowPower = info.isLowPowerModeEnabled
        v.thermal = Self.thermalName(info.thermalState)

        let now = DispatchTime.now().uptimeNanoseconds
        let everySecond = UserDefaults.standard.bool(forKey: Self.debugEverySecondKey)
        if debug || everySecond || screenVisible || v != values || debugAt == 0 || now - debugAt >= Self.debugInterval {
            debugRows = BatteryDebug.rows(level: uiLevel, state: uiState)
            debugJSON = debugRows.map { ["source": $0.source, "name": $0.name, "value": $0.value] }
            debugAt = now
        }
        values = v

        if v != publishedValues || screenVisible, let onValues {
            publishedValues = v
            let rows = screenVisible ? debugRows : nil
            DispatchQueue.main.async { onValues(v, rows) }
        }

        // the PC keeps unknown keys in `app`
        let d: [String: Any] = [
            "v": 2,
            "percent": v.percent,
            "exact": v.exact,
            "charging": v.charging,
            "pluggedIn": v.pluggedIn,
            "full": v.full,
            "lowPower": v.lowPower,
            "thermal": v.thermal,
            "time": Date().timeIntervalSince1970,
            "tzOffset": TimeZone.current.secondsFromGMT(),
            "hour24": hour24,
            "timePattern": timePattern,
            "note": PowerSource.lastError,
            "debug": debugJSON,
        ]
        var data = (try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys])) ?? Data()
        data.append(0x0A)
        return data
    }

    @MainActor
    private func refreshUIDevice() {
        let device = UIDevice.current
        let level = device.batteryLevel, state = device.batteryState
        queue.async {
            self.uiLevel = level
            self.uiState = state
        }
    }

    static func thermalName(_ s: ProcessInfo.ThermalState) -> String {
        switch s {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    private static func uses24Hour() -> Bool {
        let f = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .current) ?? "h"
        return !f.contains("a")
    }

    /// Without AM/PM, as the status bar shows it ("h:mm", "HH:mm").
    private static func timePattern() -> String {
        let f = DateFormatter.dateFormat(fromTemplate: "jmm", options: 0, locale: .current) ?? "h:mm a"
        return f.replacingOccurrences(of: "a", with: "")
            .replacingOccurrences(of: "\u{202F}", with: "")
            .trimmingCharacters(in: .whitespaces)
    }
}
