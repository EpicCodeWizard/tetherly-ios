import Foundation
import UIKit

/// Every battery source, unrounded. Each private source is crash-guarded (a crash disables it
/// on the next launch).
enum BatteryDebug {
    struct Row: Identifiable {
        var id: String { source + " | " + name }
        let source: String
        let name: String
        let value: String
    }

    /// `level` and `state` are read on main by the caller; the rest here, off main.
    static func rows(level: Float, state: UIDevice.BatteryState) -> [Row] {
        var out: [Row] = []
        // the Float as stored ("\(level)" prints the shortest form, e.g. 0.95)
        out.append(Row(source: "UIDevice", name: "batteryLevel (Swift description)", value: "\(level)"))
        out.append(Row(source: "UIDevice", name: "batteryLevel (stored float, 17 digits)", value: String(format: "%.17g", Double(level))))
        out.append(Row(source: "UIDevice", name: "batteryLevel (bits)", value: String(format: "0x%08X", level.bitPattern)))
        out.append(Row(source: "UIDevice", name: "batteryLevel x 100 (17 digits)", value: String(format: "%.17g", Double(level) * 100)))
        out.append(Row(source: "UIDevice", name: "batteryState", value: "\(state.rawValue) (1 unplugged, 2 charging, 3 full)"))
        out.append(Row(source: "ProcessInfo", name: "isLowPowerModeEnabled", value: "\(ProcessInfo.processInfo.isLowPowerModeEnabled)"))

        out += guarded("debugIOPS2") { iopsRows() }
        for cls in ["AppleSmartBattery", "IOPMPowerSource", "AppleARMPMUCharger"] {
            out += guarded("debugIOReg2_" + cls) { registryRows(cls) }
        }
        return out
    }

    nonisolated(unsafe) private static var survived: Set<String> = []

    private static func guarded(_ key: String, _ body: () -> [Row]) -> [Row] {
        if survived.contains(key) { return body() }
        let d = UserDefaults.standard
        if d.bool(forKey: key + ".inFlight") { d.set(true, forKey: key + ".off") }
        if d.bool(forKey: key + ".off") { return [Row(source: key, name: "disabled", value: "crashed on an earlier launch")] }
        d.set(true, forKey: key + ".inFlight")
        d.synchronize()
        defer { d.set(false, forKey: key + ".inFlight"); survived.insert(key) }
        return body()
    }

    private static let iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY)

    private static func sym<T>(_ name: String, _ type: T.Type) -> T? {
        guard let iokit, let p = dlsym(iokit, name) else { return nil }
        return unsafeBitCast(p, to: type)
    }


    private typealias CopyInfo = @convention(c) () -> Unmanaged<CFTypeRef>?
    private typealias CopyList = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
    private typealias GetDescription = @convention(c) (CFTypeRef, CFTypeRef) -> Unmanaged<CFDictionary>?

    private static func iopsRows() -> [Row] {
        guard let copyInfo = sym("IOPSCopyPowerSourcesInfo", CopyInfo.self),
              let copyList = sym("IOPSCopyPowerSourcesList", CopyList.self),
              let getDesc = sym("IOPSGetPowerSourceDescription", GetDescription.self) else {
            return [Row(source: "IOPS", name: "error", value: "functions not found")]
        }
        guard let info = copyInfo()?.takeRetainedValue(),
              let list = copyList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return [Row(source: "IOPS", name: "error", value: "no power source info")]
        }
        var out: [Row] = []
        for (i, ps) in list.enumerated() {
            guard let desc = getDesc(info, ps)?.takeUnretainedValue() as? [String: Any] else { continue }
            let src = "IOPS #\(i)"
            for k in desc.keys.sorted() { out.append(Row(source: src, name: k, value: "\(desc[k]!)")) }
            if let c = desc["Current Capacity"] as? Double, let m = desc["Max Capacity"] as? Double, m > 0 {
                out.append(Row(source: src, name: "Current/Max x 100", value: String(format: "%.17g", c / m * 100)))
            }
        }
        if out.isEmpty { out.append(Row(source: "IOPS", name: "error", value: "\(list.count) sources, no descriptions")) }
        return out
    }


    private typealias Matching = @convention(c) (UnsafePointer<CChar>) -> Unmanaged<CFMutableDictionary>?
    private typealias GetService = @convention(c) (UInt32, CFDictionary) -> UInt32
    private typealias CreateProps = @convention(c) (UInt32, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, CFAllocator?, UInt32) -> Int32
    private typealias Release = @convention(c) (UInt32) -> Int32

    private static func registryRows(_ cls: String) -> [Row] {
        let src = "IOReg " + cls
        guard let matching = sym("IOServiceMatching", Matching.self),
              let getService = sym("IOServiceGetMatchingService", GetService.self),
              let createProps = sym("IORegistryEntryCreateCFProperties", CreateProps.self),
              let release = sym("IOObjectRelease", Release.self) else {
            return [Row(source: src, name: "error", value: "functions not found")]
        }
        // +1 from IOServiceMatching; IOServiceGetMatchingService consumes it, so Swift must not release it.
        guard let dict = matching(cls)?.takeUnretainedValue() else { return [Row(source: src, name: "error", value: "no matching dict")] }
        let service = getService(0, dict) // consumes the dictionary
        guard service != 0 else { return [Row(source: src, name: "error", value: "service not found or not allowed")] }
        defer { _ = release(service) }
        var props: Unmanaged<CFMutableDictionary>?
        let kr = createProps(service, &props, kCFAllocatorDefault, 0)
        guard kr == 0, let d = props?.takeRetainedValue() as? [String: Any] else {
            return [Row(source: src, name: "error", value: "properties denied (kern_return \(kr))")]
        }
        var out: [Row] = []
        func add(_ prefix: String, _ dict: [String: Any], depth: Int) {
            for k in dict.keys.sorted() {
                let v = dict[k]!
                if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
                    out.append(Row(source: src, name: prefix + k, value: n.stringValue))
                } else if let b = v as? Bool {
                    if k.lowercased().contains("charg") || k.lowercased().contains("connect") || k.lowercased().contains("full") {
                        out.append(Row(source: src, name: prefix + k, value: "\(b)"))
                    }
                } else if depth == 0, let sub = v as? [String: Any] {
                    add(prefix + k + ".", sub, depth: 1)
                }
            }
        }
        add("", d, depth: 0)
        func num(_ k: String) -> Double? { (d[k] as? NSNumber)?.doubleValue ?? ((d["BatteryData"] as? [String: Any])?[k] as? NSNumber)?.doubleValue }
        let pairs = [("CurrentCapacity", "MaxCapacity"), ("AppleRawCurrentCapacity", "AppleRawMaxCapacity"),
                     ("AppleRawCurrentCapacity", "NominalChargeCapacity"), ("RawCurrentCapacity", "RawMaxCapacity"),
                     ("AppleRawCurrentCapacity", "DesignCapacity")]
        for (a, b) in pairs {
            if let x = num(a), let y = num(b), y > 0 {
                out.insert(Row(source: src, name: "\(a)/\(b) x 100", value: String(format: "%.17g", x / y * 100)), at: 0)
            }
        }
        return out
    }
}
