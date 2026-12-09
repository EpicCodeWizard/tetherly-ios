import Foundation

/// Exact battery percent from IOKit (UIDevice rounds to 5%). Loaded at run time and crash-guarded;
/// falls back to UIDevice if iOS blocks it.
enum PowerSource {
    struct Reading {
        var percent: Int        // 0...100
        var charging: Bool
        var external: Bool  // on power
        var charged: Bool
    }

    private typealias CopyInfo = @convention(c) () -> Unmanaged<CFTypeRef>?
    private typealias CopyList = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
    private typealias GetDescription = @convention(c) (CFTypeRef, CFTypeRef) -> Unmanaged<CFDictionary>?

    private static let fns: (CopyInfo, CopyList, GetDescription)? = {
        guard let h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
              let a = dlsym(h, "IOPSCopyPowerSourcesInfo"),
              let b = dlsym(h, "IOPSCopyPowerSourcesList"),
              let c = dlsym(h, "IOPSGetPowerSourceDescription") else { return nil }
        return (unsafeBitCast(a, to: CopyInfo.self), unsafeBitCast(b, to: CopyList.self),
                unsafeBitCast(c, to: GetDescription.self))
    }()

    /// Only touched on StatusServer.queue.
    nonisolated(unsafe) static var lastError = ""
    /// A crash here is per OS version, so after one read comes back the guard's preference writes
    /// and synchronize() are skipped (they were five flushes a second).
    nonisolated(unsafe) private static var survivedOnce = false
    nonisolated(unsafe) private static var disabledByCrash = false

    static func read() -> Reading? {
        if disabledByCrash { lastError = "disabled after a crash"; return nil }
        if survivedOnce { return readUnguarded() }
        let defaults = UserDefaults.standard
        let inFlight = "iopsInFlight1", disabled = "iopsDisabled1"
        if defaults.bool(forKey: inFlight) {
            defaults.set(true, forKey: disabled)
            defaults.set(false, forKey: inFlight)
        }
        if defaults.bool(forKey: disabled) { disabledByCrash = true; lastError = "disabled after a crash"; return nil }
        defaults.set(true, forKey: inFlight)
        defaults.synchronize()
        defer { defaults.set(false, forKey: inFlight); survivedOnce = true }
        return readUnguarded()
    }

    private static func readUnguarded() -> Reading? {

        guard let (copyInfo, copyList, getDescription) = fns else { lastError = "IOKit functions not found"; return nil }
        guard let info = copyInfo()?.takeRetainedValue() else { lastError = "no power source info"; return nil }
        guard let list = copyList(info)?.takeRetainedValue() as? [CFTypeRef] else { lastError = "no power source list"; return nil }
        for ps in list {
            guard let desc = getDescription(info, ps)?.takeUnretainedValue() as? [String: Any] else { continue }
            if let type = desc["Type"] as? String, type != "InternalBattery" { continue }
            guard let current = desc["Current Capacity"] as? Int else { continue }
            let max = (desc["Max Capacity"] as? Int) ?? 100
            let percent = max == 100 ? current : Int((Double(current) / Double(Swift.max(max, 1)) * 100).rounded())
            lastError = ""
            return Reading(percent: Swift.min(Swift.max(percent, 0), 100),
                           charging: (desc["Is Charging"] as? Bool) ?? false,
                           external: (desc["Power Source State"] as? String) == "AC Power",
                           charged: (desc["Is Charged"] as? Bool) ?? false)
        }
        lastError = "no internal battery in \(list.count) sources"
        return nil
    }
}
