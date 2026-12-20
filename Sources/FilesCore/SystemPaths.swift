import Foundation

/// Well-known iOS paths (iOS 16-26). Most probe as denied on a stock device; that is expected.
public enum SystemPaths {
    public static let known: [String] = [
        "/Applications", "/Developer", "/Library", "/Library/Audio", "/Library/Caches",
        "/Library/Keychains", "/Library/Logs", "/Library/Preferences", "/Library/Ringtones", "/Library/Wallpaper",
        "/Library/Updates", "/System", "/System/Cryptexes", "/System/Cryptexes/App", "/System/Cryptexes/OS",
        "/System/Developer", "/System/DriverKit", "/System/Library", "/System/Library/AccessibilityBundles", "/System/Library/Audio",
        "/System/Library/Audio/UISounds", "/System/Library/Caches", "/System/Library/CoreServices", "/System/Library/CoreServices/SystemVersion.plist", "/System/Library/Fonts",
        "/System/Library/Fonts/Core", "/System/Library/Frameworks", "/System/Library/PrivateFrameworks", "/System/Library/LinguisticData", "/System/Library/Lockdown",
        "/System/Library/PreferenceBundles", "/System/Library/TextInput", "/System/Library/KeyboardDictionaries", "/System/Library/Carrier Bundles", "/System/Library/Pearl",
        "/bin", "/cores", "/dev", "/etc", "/etc/hosts",
        "/private", "/private/etc", "/private/etc/hosts", "/private/etc/passwd", "/private/etc/protocols",
        "/private/etc/services", "/private/preboot", "/private/preboot/Cryptexes", "/private/var", "/private/var/containers",
        "/private/var/containers/Bundle", "/private/var/containers/Bundle/Application", "/private/var/containers/Data/System", "/private/var/containers/Shared/SystemGroup", "/private/var/db",
        "/private/var/db/timezone", "/private/var/installd", "/private/var/Keychains", "/private/var/log", "/private/var/logs",
        "/private/var/mobile", "/private/var/mobile/Containers", "/private/var/mobile/Containers/Data/Application", "/private/var/mobile/Containers/Data/PluginKitPlugin", "/private/var/mobile/Containers/Shared/AppGroup",
        "/private/var/mobile/Documents", "/private/var/mobile/Downloads", "/private/var/mobile/Library", "/private/var/mobile/Library/Caches", "/private/var/mobile/Library/Preferences",
        "/private/var/mobile/Library/Mobile Documents", "/private/var/mobile/Library/Logs/CrashReporter", "/private/var/mobile/Library/SMS", "/private/var/mobile/Library/Photos", "/private/var/mobile/Media",
        "/private/var/mobile/Media/DCIM", "/private/var/mobile/Media/PhotoData", "/private/var/mobile/Media/iTunes_Control", "/private/var/mobile/Media/Recordings", "/private/var/mobile/Media/Downloads",
        "/private/var/mobile/Media/Books", "/private/var/MobileAsset", "/private/var/MobileAsset/AssetsV2", "/private/var/MobileSoftwareUpdate", "/private/var/preferences",
        "/private/var/root", "/private/var/tmp", "/private/var/wireless", "/private/var/hardware", "/private/var/run",
        "/sbin", "/tmp", "/usr", "/usr/bin", "/usr/lib",
        "/usr/lib/dyld", "/usr/libexec", "/usr/local", "/usr/sbin", "/usr/share",
        "/usr/share/zoneinfo", "/usr/share/icu", "/usr/standalone", "/var", "/var/mobile",
        "/lib", "/mnt", "/AppleInternal", "/User", "/.file",
        "/.Trashes", "/.ba", "/.mb", "/System/Cryptexes/Incoming", "/System/Volumes",
        "/System/Volumes/Data", "/System/Library/Caches/com.apple.dyld", "/System/Applications", "/private/var/root/Library", "/private/var/preboot",
        "/private/var/db/dslocal", "/private/var/containers/Shared", "/private/var/networkd", "/var/jb", "/private/var/jb",
        "/private/var/mobile/Library/Cookies", "/private/var/mobile/Library/Mail", "/private/var/mobile/Library/Safari", "/private/var/mobile/Library/Calendar", "/private/var/mobile/Library/AddressBook",
        "/private/var/mobile/Library/Voicemail", "/private/var/mobile/Library/CallHistoryDB", "/private/var/mobile/Library/Keyboard", "/private/var/mobile/Library/SpringBoard", "/System/Library/LaunchDaemons",
        "/System/Library/Extensions", "/System/Library/SpringBoardPlugins", "/System/Library/Templates", "/System/Library/ConfigurationProfiles", "/System/Library/Accessibility",
        "/System/Library/AccessoryUpdaterBundles", "/Library/Managed Preferences", "/Library/Application Support", "/Library/MobileContainerManager",
    ]

    /// So a folder shows its known children even when iOS blocks listing it.
    public static func children(of path: String) -> [String] {
        let base = PathUtil.standardize(path)
        var seen = Set<String>()
        var out: [String] = []
        for p in known {
            let s = PathUtil.standardize(p)
            guard PathUtil.parent(s) == base, seen.insert(s).inserted else { continue }
            out.append(s)
        }
        return out
    }
}

/// Keeps a walkable chain to every known or granted descendant, even through blocked ancestors.
public enum Fold {
    public static func children(of path: String, known: [String], cached: [String], granted: Set<String>) -> [String] {
        let base = PathUtil.canonical(path)
        var seen: Set<String> = [base]  // a directory never lists itself
        var out: [String] = []
        func add(_ p: String) {
            let c = PathUtil.canonical(p)
            if seen.insert(c).inserted { out.append(PathUtil.standardize(p)) }
        }
        for p in known { add(p) }
        for p in cached { add(p) }
        let prefix = base == "/" ? "/" : base + "/"
        for g in granted where g.hasPrefix(prefix) {
            if let first = g.dropFirst(prefix.count).split(separator: "/").first {
                add(prefix + first)   // one step toward the granted path
            }
        }
        return out
    }
}
