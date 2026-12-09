import Foundation

/// User-facing status strings derived from runtime state. Never includes clipboard content.
public enum StatusText {
    public static func mode(_ mode: BridgeMode?) -> String {
        switch mode {
        case .wired: return "Wired (USB)"
        case .wireless: return "Wireless (Wi-Fi)"
        case nil: return "Not known yet"
        }
    }

    public static func kind(_ kind: RunRecord.Kind) -> String {
        switch kind {
        case .send: return "Send"
        case .receive: return "Receive"
        case .status: return "Status"
        }
    }

    public static func runStatus(_ run: RunRecord) -> String {
        switch run.status {
        case "sent": return "Sent"
        case "sent-full-fidelity": return "Sent with full fidelity"
        case "ready": return "Ready to paste"
        case "done": return "Copied to clipboard"
        case "empty": return "PC clipboard is empty"
        case "error": return run.message.flatMap { $0.isEmpty ? nil : $0 } ?? "Failed"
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
        guard let run else { return "No runs yet" }
        return "\(kind(run.kind)): \(runStatus(run))"
    }

    public static func server(_ running: Bool) -> String { running ? "Running" : "Stopped" }

    public static func keepAlive(_ running: Bool) -> String { running ? "On" : "Off" }

    public static func connectionTest(_ result: BridgeStatusResult) -> String {
        if result.reachable {
            let name = result.pcName.flatMap { $0.isEmpty ? nil : $0 } ?? "PC"
            if let mode = result.mode { return "Connected to \(name), \(StatusText.mode(mode).lowercasedFirst)" }
            return "Connected to \(name)"
        }
        return result.message.flatMap { $0.isEmpty ? nil : $0 } ?? "PC not reachable"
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
            headline = "Starting"
            detail = "The shortcut server is not running yet."
        } else if !paired {
            state = .notPaired
            headline = "Not paired"
            detail = "Pair with ClipBridge for Windows to start syncing."
        } else if !keepAliveRunning {
            state = .keepAliveOff
            headline = "Keep-alive is off"
            detail = "Shortcuts may open the app first. Another app may be using audio."
        } else {
            state = .ready
            headline = "Ready for shortcuts"
            detail = "Leave ClipBridge running in the background."
        }
    }

    public static let howItWorks = "Your shortcuts talk to this app on the phone, so keep it running in the background. If it was closed, the shortcut opens it once and you swipe back."
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}
