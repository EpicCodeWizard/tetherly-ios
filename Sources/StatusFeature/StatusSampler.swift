import Foundation
import UIKit

/// Builds and sends the status line on `StatusServer.shared.queue`; `set...` entry points hop onto
/// it. Woken by Low Power Mode, thermal and clock changes, a PC connecting, and a 1 s heartbeat
/// while a PC or the screen is there.
final class StatusSampler: @unchecked Sendable {
    static let shared = StatusSampler()

    struct Values: Equatable {
        var lowPower = false
        var thermal = "nominal"
    }

    private let server = StatusServer.shared
    private var queue: DispatchQueue { server.queue }

    // State below is only touched on `queue`.
    private var running = false
    private var timer: DispatchSourceTimer?
    private var timerOn = false
    private var observers: [NSObjectProtocol] = []
    private var clients = 0
    private var hour24 = false
    private var timePattern = "h:mm"

    private init() {}


    func start() {
        queue.async { self.startOnQueue() }
    }

    func stop() {
        queue.async { self.stopOnQueue() }
    }

    @MainActor
    func setMainThreadValues() {
        let h24 = Self.uses24Hour(), pattern = Self.timePattern()
        queue.async {
            self.hour24 = h24
            self.timePattern = pattern
            self.sample()
        }
    }

    func sampleNow() {
        queue.async { self.sample() }
    }


    private func startOnQueue() {
        guard !running else { return }
        running = true
        server.freshLine = { [weak self] in
            guard let self else { return nil }
            self.clients = max(self.clients, 1)
            self.updateTimer()
            return self.makeLine()
        }
        let center = NotificationCenter.default
        for name in [ProcessInfo.thermalStateDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async { self?.sample() }
            })
        }
        updateTimer()
    }

    private func stopOnQueue() {
        guard running else { return }
        running = false
        server.freshLine = nil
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
        let want = running && clients > 0
        guard want != timerOn else { return }
        timerOn = want
        if want {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
            t.setEventHandler { [weak self] in self?.sample() }
            t.resume()
            timer = t
        } else {
            timer?.cancel()
            timer = nil
        }
    }

    private func sample() {
        guard running, clients > 0 else { return }
        server.broadcastOnQueue(makeLine())
    }

    private func makeLine() -> Data {
        var v = Values()
        let info = ProcessInfo.processInfo
        v.lowPower = info.isLowPowerModeEnabled
        v.thermal = Self.thermalName(info.thermalState)

        // the PC keeps unknown keys in `app`
        let d: [String: Any] = [
            "v": 2,
            "lowPower": v.lowPower,
            "thermal": v.thermal,
            "time": Date().timeIntervalSince1970,
            "tzOffset": TimeZone.current.secondsFromGMT(),
            "hour24": hour24,
            "timePattern": timePattern,
        ]
        var data = (try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys])) ?? Data()
        data.append(0x0A)
        return data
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
