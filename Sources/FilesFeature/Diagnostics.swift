import Foundation
import MetricKit
import OSLog
import UIKit
import TetherCore

let log = Logger(subsystem: "com.epiccodewizard.tetherexplorer", category: "app")

final class MetricsCollector: NSObject, MXMetricManagerSubscriber {
    static let shared = MetricsCollector()

    func start() {
        MXMetricManager.shared.add(self)
        save(MXMetricManager.shared.pastDiagnosticPayloads.map { ("diagnostic", $0.jsonRepresentation()) })
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        save(payloads.map { ("metrics", $0.jsonRepresentation()) })
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        save(payloads.map { ("diagnostic", $0.jsonRepresentation()) })
    }

    private func save(_ items: [(String, Data)]) {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        for (i, (kind, data)) in items.enumerated() {
            let url = FileSystem.metricKit.appendingPathComponent("\(kind) \(f.string(from: Date())) \(i).json")
            try? data.write(to: url, options: .atomic)
        }
    }
}

enum DiagnosticsFiles {
    static var folder: URL { FileSystem.documents.appendingPathComponent("Diagnostics") }

    @MainActor
    static func writeAll() {
        let dir = folder
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        write(DeviceReport.text(), "Device info.txt", dir)
        write(DeviceReport.process(), "Process info.txt", dir)
        write(fontsText(), "Installed fonts.txt", dir)
        if let logText = try? DeviceReport.appLog() { write(logText, "App log.txt", dir) }
        write(about(), "About these files.txt", dir)
        let out = dir
        Task.detached { write(DeviceReport.probeReport(), "Path probe report.txt", out) }
    }

    static func write(_ text: String, _ name: String, _ dir: URL) {
        try? Data(text.utf8).write(to: dir.appendingPathComponent(name), options: .atomic)
    }

    @MainActor
    static func fontsText() -> String {
        UIFont.familyNames.sorted().map { fam in
            fam + "\n" + UIFont.fontNames(forFamilyName: fam).sorted().map { "  " + $0 }.joined(separator: "\n")
        }.joined(separator: "\n") + "\n"
    }

    static func about() -> String {
        """
        These files are written by Tether Files each launch, into Documents/Diagnostics.
        They are plain files you can open, share and delete like any other.

        MetricKit crash and performance reports: Library/Application Support/MetricKit
        App bundle Info.plist: in the app bundle (read-only).

        Apps can read only their own log and reports. The system log and other apps' crash logs are not available.
        """
    }
}

enum DeviceReport {
    static func machine() -> String {
        var u = utsname()
        uname(&u)
        return withUnsafeBytes(of: u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    @MainActor
    static func text() -> String {
        let d = UIDevice.current
        d.isBatteryMonitoringEnabled = true
        let p = ProcessInfo.processInfo
        let s = UIScreen.main
        var lines: [String] = []
        func add(_ k: String, _ v: Any?) { lines.append("\(k): \(v.map { "\($0)" } ?? "")") }
        lines.append("Device")
        add("Name (generic without a special entitlement)", d.name)
        add("Model", d.model)
        add("Hardware identifier", machine())
        add("System", "\(d.systemName) \(d.systemVersion)")
        add("OS build", p.operatingSystemVersionString)
        add("Identifier for vendor", d.identifierForVendor?.uuidString)
        add("Interface idiom", d.userInterfaceIdiom == .pad ? "iPad" : (d.userInterfaceIdiom == .phone ? "iPhone" : "Other"))
        add("Battery level", d.batteryLevel < 0 ? "Unknown" : "\(Int(d.batteryLevel * 100))%")
        add("Battery state", ["Unknown", "Unplugged", "Charging", "Full"][min(d.batteryState.rawValue, 3)])
        add("Low Power Mode", p.isLowPowerModeEnabled)
        add("Thermal state", ["Nominal", "Fair", "Serious", "Critical"][min(p.thermalState.rawValue, 3)])
        lines.append("")
        lines.append("Hardware")
        add("Processors", "\(p.activeProcessorCount) active of \(p.processorCount)")
        add("Physical memory", ByteFormat.full(Int64(p.physicalMemory)))
        add("Uptime", String(format: "%.0f s", p.systemUptime))
        add("Screen", "\(Int(s.bounds.width)) x \(Int(s.bounds.height)) pt, scale \(s.scale), native \(Int(s.nativeBounds.width)) x \(Int(s.nativeBounds.height)) px")
        add("Max frame rate", s.maximumFramesPerSecond)
        add("Brightness", String(format: "%.2f", s.brightness))
        lines.append("")
        lines.append("Storage")
        for drive in FileSystem.drives() {
            add(drive.name, "\(ByteFormat.short(drive.free)) free of \(ByteFormat.short(drive.total)), \(ByteFormat.short(drive.important)) available for important use, \(drive.fsType)")
        }
        add("File system of /", FileSystem.statfsType("/"))
        add("File system of app container", FileSystem.statfsType(NSHomeDirectory()))
        lines.append("")
        lines.append("Locale")
        add("Locale", Locale.current.identifier)
        add("Preferred languages", Locale.preferredLanguages.joined(separator: ", "))
        add("Region", Locale.current.region?.identifier)
        add("Time zone", TimeZone.current.identifier)
        add("Calendar", "\(Calendar.current.identifier)")
        add("Uses metric", Locale.current.measurementSystem == .metric)
        lines.append("")
        lines.append("Accessibility")
        add("VoiceOver", UIAccessibility.isVoiceOverRunning)
        add("Reduce motion", UIAccessibility.isReduceMotionEnabled)
        add("Bold text", UIAccessibility.isBoldTextEnabled)
        add("Content size", UIApplication.shared.preferredContentSizeCategory.rawValue)
        lines.append("")
        lines.append("App")
        add("Bundle identifier", Bundle.main.bundleIdentifier)
        add("Version", Bundle.main.infoDictionary?["CFBundleShortVersionString"])
        add("Build", Bundle.main.infoDictionary?["CFBundleVersion"])
        add("Container", NSHomeDirectory())
        add("Bundle", Bundle.main.bundlePath)
        add("Temporary folder", NSTemporaryDirectory())
        return lines.joined(separator: "\n") + "\n"
    }

    static func process() -> String {
        let p = ProcessInfo.processInfo
        var lines = ["Process: \(p.processName) (\(p.processIdentifier))",
                     "Globally unique string: \(p.globallyUniqueString)",
                     "Host name: \(p.hostName)",
                     "Mac Catalyst / iOS app on Mac: \(p.isMacCatalystApp) / \(p.isiOSAppOnMac)",
                     "", "Arguments"]
        lines += p.arguments.map { "  " + $0 }
        lines += ["", "Environment"]
        lines += p.environment.sorted { $0.key < $1.key }.map { "  \($0.key)=\($0.value)" }
        var usage = rusage()
        if getrusage(RUSAGE_SELF, &usage) == 0 {
            lines += ["", "Resource usage",
                      "  User CPU: \(usage.ru_utime.tv_sec) s", "  System CPU: \(usage.ru_stime.tv_sec) s",
                      "  Max resident size: \(ByteFormat.short(Int64(usage.ru_maxrss)))"]
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func appLog() throws -> String {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let entries = try store.getEntries(at: store.position(timeIntervalSinceLatestBoot: 0))
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        var lines: [String] = []
        for case let e as OSLogEntryLog in entries {
            let level: String
            switch e.level {
            case .debug: level = "debug"
            case .info: level = "info"
            case .notice: level = "notice"
            case .error: level = "error"
            case .fault: level = "fault"
            default: level = "-"
            }
            lines.append("\(f.string(from: e.date)) [\(level)] \(e.subsystem) \(e.category): \(e.composedMessage)")
        }
        if lines.isEmpty { lines.append("No log entries yet.") }
        return lines.joined(separator: "\n") + "\n"
    }

    static func probeReport() -> String {
        var paths = ["/"] + PathProbe.list("/").names.map { "/" + $0 } + FileSystem.wellKnown
        paths += [NSHomeDirectory(), Bundle.main.bundlePath, NSTemporaryDirectory()]
        var seen = Set<String>()
        var lines = ["Path probe report, \(Date())", ""]
        for p in paths where seen.insert(p).inserted {
            let r = PathProbe.probe(p)
            var line = "\(r.status.label.padding(toLength: 24, withPad: " ", startingAt: 0)) \(p)"
            if let c = r.childCount { line += "  (\(c) items)" }
            if r.errno != 0 { line += "  \(Errno.describe(r.errno))" }
            if let t = r.linkTarget { line += "  -> \(t)" }
            lines.append(line)
        }
        return lines.joined(separator: "\n") + "\n"
    }
}


enum ScanReport {
    static func summaryText(_ s: ScanSummary) -> String {
        var lines = ["Scan of everything Tether Files can read",
                     "Started: \(s.started)", "Finished: \(s.finished.map { "\($0)" } ?? "no")",
                     s.cancelled ? "Stopped early by the user." : "",
                     "Files: \(ByteFormat.grouped(Int64(s.files)))", "Folders: \(ByteFormat.grouped(Int64(s.folders)))",
                     "Symbolic links: \(s.symlinks)", "Other items: \(s.other)",
                     "Total size: \(ByteFormat.full(s.bytes))", "Denied or unreadable paths: \(s.denied.count)", "",
                     "Roots tried:"]
        lines += s.roots.map { "  " + $0 }
        lines += ["", "Largest files:"]
        lines += s.largest.prefix(50).map { "  \(ByteFormat.short($0.size).padding(toLength: 10, withPad: " ", startingAt: 0)) \($0.path)" }
        lines += ["", "File types by size:"]
        lines += s.typesBySize.prefix(60).map { "  \($0.ext.padding(toLength: 12, withPad: " ", startingAt: 0)) \(ByteFormat.items($0.stat.count)), \(ByteFormat.short($0.stat.bytes))" }
        lines += ["", "Denied:"]
        lines += s.denied.prefix(500).map { "  \($0.path): \($0.reason)" }
        return lines.joined(separator: "\n") + "\n"
    }
}
