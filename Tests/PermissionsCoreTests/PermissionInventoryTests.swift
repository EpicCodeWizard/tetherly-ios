import Foundation
import Testing
@testable import PermissionsCore

/// Checks the inventory against Info.plist, Share-Info.plist and the sources (a grep, not a parse).
private enum Pkg {
    /// the package root, found from this file: Tests/PermissionsCoreTests/<file>
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func plist(_ name: String) throws -> [String: Any] {
        let data = try Data(contentsOf: root.appendingPathComponent(name))
        return try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    /// (relative path, text) of every source file in Sources/.
    static func sources(extensions: Set<String> = ["swift", "m", "c", "h"]) -> [(String, String)] {
        let dir = root.appendingPathComponent("Sources")
        guard let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { return [] }
        var out: [(String, String)] = []
        for case let url as URL in walker where extensions.contains(url.pathExtension) {
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                out.append((String(url.path.dropFirst(dir.path.count + 1)), text))
            }
        }
        return out
    }

    static func matches(_ pattern: String, in text: String, options: NSRegularExpression.Options = []) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern, options: options) else { return [] }
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }
}

@Suite struct PermissionInventoryTests {
    @Test func oneEntryPerID() {
        let ids = PermissionInventory.items.map(\.id)
        #expect(Set(ids).count == ids.count, "duplicate inventory ids")
        #expect(Set(ids) == Set(PermissionID.allCases), "every PermissionID needs an entry")
    }

    @Test func entriesAreComplete() {
        for item in PermissionInventory.items {
            #expect(!item.title.isEmpty && !item.api.isEmpty && !item.minIOS.isEmpty && !item.feature.isEmpty
                    && !item.fallback.isEmpty, "\(item.id) has an empty field")
            #expect(!item.api.contains("\u{2014}") && !item.notes.contains("\u{2014}") && !item.feature.contains("\u{2014}"))
        }
    }

    @Test func noDuplicatePlistKeysAcrossItems() {
        // UIBackgroundModes and CFBundle keys belong to one item each; usage keys never repeat
        var seen: [String: PermissionID] = [:]
        for item in PermissionInventory.items {
            for k in item.plistKeys {
                #expect(seen[k] == nil, "\(k) is listed by \(seen[k]!.rawValue) and \(item.id.rawValue)")
                seen[k] = item.id
            }
        }
    }

    @Test func entitlementsAreRestricted() {
        for item in PermissionInventory.items {
            if item.mechanism == .entitlement {
                #expect(!item.freeTeam && item.entitlement != nil, "\(item.id)")
            } else {
                #expect(item.freeTeam && item.entitlement == nil, "\(item.id) is not an entitlement")
            }
        }
    }

    @Test func unusedItemsAddNoPlistKeys() throws {
        // a usage string with no feature behind it is a review risk; keep unused ones out of Info.plist
        let info = try Pkg.plist("Info.plist")
        for item in PermissionInventory.items where item.necessity == .notNeeded {
            #expect(item.plistKeys.isEmpty, "\(item.id)")
        }
        for key in ["NSLocationWhenInUseUsageDescription", "NSLocationAlwaysAndWhenInUseUsageDescription",
                    "NSMotionUsageDescription", "NSSpeechRecognitionUsageDescription", "NSFaceIDUsageDescription",
                    "NSUserTrackingUsageDescription", "NSSupportsLiveActivities"] {
            #expect(info[key] == nil, "\(key) is in Info.plist but nothing needs it")
        }
    }

    @Test func requestOrderCoversEveryRequestableItem() {
        let order = PermissionInventory.requestOrder
        #expect(Set(order).count == order.count)
        let requestable = Set(PermissionInventory.items.filter(\.isRequestable).map(\.id))
        #expect(Set(order) == requestable)
        // read and write first, so add only is already satisfied
        #expect(order.firstIndex(of: .photos)! < order.firstIndex(of: .photosAddOnly)!)
    }
}

@Suite struct InfoPlistTests {
    @Test func everyInventoryKeyIsInInfoPlist() throws {
        let info = try Pkg.plist("Info.plist")
        for item in PermissionInventory.items where item.necessity != .notNeeded {
            for key in item.plistKeys { #expect(info[key] != nil, "\(item.id): Info.plist lacks \(key)") }
        }
    }

    @Test func bonjourServicesMatchExactly() throws {
        let info = try Pkg.plist("Info.plist")
        let listed = try #require(info["NSBonjourServices"] as? [String])
        #expect(Set(listed) == Set(PermissionInventory.bonjourServices))
        #expect(listed.count == Set(listed).count, "duplicate Bonjour service")
        #expect(PermissionInventory.item(.localNetwork).bonjourServices == PermissionInventory.bonjourServices)
    }

    @Test func bonjourListCoversEverySourceType() throws {
        let info = try Pkg.plist("Info.plist")
        let listed = Set(try #require(info["NSBonjourServices"] as? [String]))
        var found: [String: String] = [:]
        for (path, text) in Pkg.sources() {
            for m in Pkg.matches("_[a-z][a-z0-9-]*\\._(?:tcp|udp)\\b", in: text) { found[m] = path }
        }
        #expect(found.keys.contains("_tetherly-link._tcp"), "the grep did not see the link probe type")
        for (type, path) in found { #expect(listed.contains(type), "\(path) uses \(type) but NSBonjourServices lacks it") }
    }

    @Test func backgroundModesMatch() throws {
        let info = try Pkg.plist("Info.plist")
        let modes = try #require(info["UIBackgroundModes"] as? [String])
        #expect(Set(modes) == Set(PermissionInventory.backgroundModes))
        #expect(modes.count == Set(modes).count)
        #expect(Set(PermissionInventory.item(.bluetooth).backgroundModes).isSubset(of: Set(modes)))
    }

    @Test func usageStringsAreShortSentenceCase() throws {
        for name in ["Info.plist", "Share-Info.plist"] {
            let plist = try Pkg.plist(name)
            for (key, value) in plist where key.hasSuffix("UsageDescription") {
                let s = try #require(value as? String, "\(key)")
                #expect(!s.isEmpty && s.count <= 200, "\(name) \(key): \(s.count) characters")
                #expect(s.first?.isUppercase == true && s.hasSuffix("."), "\(name) \(key) is not a sentence")
                #expect(!s.contains("\u{2013}") && !s.contains("\u{2014}"), "\(name) \(key) has a dash")
                #expect(!s.unicodeScalars.contains { $0.value > 0x2100 && $0.properties.isEmoji }, "\(name) \(key) has an emoji")
            }
        }
    }

    /// An import of a protected framework needs its usage string, whoever adds the code.
    @Test func protectedFrameworkImportsHaveTheirKeys() throws {
        let info = try Pkg.plist("Info.plist")
        let map: [(framework: String, keys: [String])] = [
            ("Contacts", ["NSContactsUsageDescription"]),
            ("EventKit", ["NSCalendarsFullAccessUsageDescription", "NSRemindersFullAccessUsageDescription"]),
            ("MediaPlayer", ["NSAppleMusicUsageDescription"]),
            ("Photos", ["NSPhotoLibraryUsageDescription"]),
            ("PhotosUI", ["NSPhotoLibraryUsageDescription"]),
            ("CoreBluetooth", ["NSBluetoothAlwaysUsageDescription"]),
            ("CoreLocation", ["NSLocationWhenInUseUsageDescription"]),
            ("CoreMotion", ["NSMotionUsageDescription"]),
            ("Speech", ["NSSpeechRecognitionUsageDescription"]),
            ("LocalAuthentication", ["NSFaceIDUsageDescription"]),
            ("AppTrackingTransparency", ["NSUserTrackingUsageDescription"]),
            ("ActivityKit", ["NSSupportsLiveActivities"]),
        ]
        for (path, text) in Pkg.sources(extensions: ["swift"]) {
            for entry in map where !Pkg.matches("^\\s*import \(entry.framework)\\s*$", in: text, options: .anchorsMatchLines).isEmpty {
                for key in entry.keys { #expect(info[key] != nil, "\(path) imports \(entry.framework) but Info.plist lacks \(key)") }
            }
        }
    }

    @Test func shareExtensionNeedsNoPermissionStrings() throws {
        // it only talks to 127.0.0.1 and the pasteboard it writes; no protected framework
        for (path, text) in Pkg.sources(extensions: ["swift"]) where path.hasPrefix("ClipBridgeShare/") {
            for fw in ["Contacts", "EventKit", "MediaPlayer", "Photos", "CoreBluetooth", "CoreLocation", "AVFoundation"] {
                #expect(Pkg.matches("^\\s*import \(fw)\\s*$", in: text, options: .anchorsMatchLines).isEmpty, "\(path) imports \(fw)")
            }
            #expect(!text.contains("NWBrowser") && !text.contains("NWListener"), "\(path) uses the LAN")
        }
        let share = try Pkg.plist("Share-Info.plist")
        #expect(share["NSAppTransportSecurity"] != nil)
    }
}

@Suite struct ReportTests {
    @Test func reportSeparatesRequiredFromOptional() {
        let report = PermissionsReport(results: [
            PermissionResult(id: .camera, outcome: .granted, status: .granted),
            PermissionResult(id: .microphone, outcome: .denied, status: .denied),
            PermissionResult(id: .localNetwork, outcome: .triggered, status: .unknown),
            PermissionResult(id: .contacts, outcome: .alreadyDenied, status: .denied),
            PermissionResult(id: .photos, outcome: .limited, status: .limited),
        ])
        #expect(report.requiredMissing == [.microphone])
        #expect(report.optionalMissing == [.contacts])
        #expect(Set(report.needsSettings) == [.microphone, .contacts])
        #expect(!report.allRequiredGranted)
        #expect(report.result(.photos)?.status.isUsable == true)
    }
}
