import Foundation
import L10n

/// User-facing status strings derived from runtime state. Never includes clipboard content.
public enum StatusText {
    public static func mode(_ mode: BridgeMode?) -> String {
        switch mode {
        case .wired: return L("clipboard.statusText.mode.wired")
        case .wireless: return L("clipboard.statusText.mode.wireless")
        case nil: return L("clipboard.statusText.mode.unknown")
        }
    }

    public static func kind(_ kind: RunRecord.Kind) -> String {
        switch kind {
        case .send: return L("clipboard.statusText.kind.send")
        case .receive: return L("clipboard.statusText.kind.receive")
        case .status: return L("clipboard.statusText.kind.status")
        }
    }

    public static func runStatus(_ run: RunRecord) -> String {
        switch run.status {
        case "sent": return L("clipboard.statusText.run.sent")
        case "sent-full-fidelity": return L("clipboard.statusText.run.sentFullFidelity")
        case "ready": return L("clipboard.statusText.run.ready")
        case "done": return L("clipboard.statusText.run.done")
        case "empty": return L("clipboard.statusText.run.empty")
        case "error": return run.message.flatMap { $0.isEmpty ? nil : $0 } ?? L("clipboard.statusText.run.failed")
        default: return run.status.capitalizedFirst
        }
    }

    public static func isFailure(_ run: RunRecord) -> Bool { run.status == "error" }

    public static func runDetails(_ run: RunRecord) -> String {
        var parts: [String] = []
        if run.items > 0 || run.bytes > 0 {
            parts.append(UIFormat.items(run.items))
            parts.append(UIFormat.bytes(run.bytes))
        }
        parts.append(UIFormat.duration(ms: run.ms))
        if let mode = run.mode { parts.append(StatusText.mode(mode).lowercasedFirst) }
        return parts.joined(separator: ", ")
    }

    public static func lastRun(_ run: RunRecord?) -> String {
        guard let run else { return L("clipboard.statusText.run.none") }
        return L("clipboard.statusText.run.kindStatus", ["kind": kind(run.kind), "status": runStatus(run)])
    }

    public static func server(_ running: Bool) -> String { running ? L("clipboard.statusText.server.running") : L("clipboard.statusText.server.stopped") }

    public static func keepAlive(_ running: Bool) -> String { running ? L("clipboard.statusText.keepAlive.on") : L("clipboard.statusText.keepAlive.off") }

    public static func connectionTest(_ result: BridgeStatusResult) -> String {
        if result.reachable {
            let name = result.pcName.flatMap { $0.isEmpty ? nil : $0 } ?? L("clipboard.statusText.connection.defaultName")
            if let mode = result.mode { return L("clipboard.statusText.connection.connectedMode", ["name": name, "mode": StatusText.mode(mode).lowercasedFirst]) }
            return L("clipboard.statusText.connection.connected", ["name": name])
        }
        return result.message.flatMap { $0.isEmpty ? nil : $0 } ?? L("clipboard.statusText.connection.notReachable")
    }
}

public struct AppHealth: Sendable, Equatable {
    public enum State: Sendable, Equatable { case ready, notPaired, starting, keepAliveOff }

    public var state: State
    public var headline: String
    public var detail: String

    public init(serverRunning: Bool, keepAliveRunning: Bool, paired: Bool) {
        if !serverRunning {
            state = .starting
            headline = L("clipboard.health.starting.headline")
            detail = L("clipboard.health.starting.detail")
        } else if !paired {
            state = .notPaired
            headline = L("clipboard.health.notPaired.headline")
            detail = L("clipboard.health.notPaired.detail")
        } else if !keepAliveRunning {
            state = .keepAliveOff
            headline = L("clipboard.health.keepAliveOff.headline")
            detail = L("clipboard.health.keepAliveOff.detail")
        } else {
            state = .ready
            headline = L("clipboard.health.ready.headline")
            detail = L("clipboard.health.ready.detail")
        }
    }

    public static var howItWorks: String { L("clipboard.health.howItWorks") }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}
