import Foundation

/// Sandbox roots are stored by role; their absolute paths change between installs.
public enum AppRoot: String, Codable, Sendable, Hashable {
    case container
    case bundle
}

public enum Address: Hashable, Codable, Sendable {
    case home
    case gallery
    case device
    case locations
    case path(String)
    case app(AppRoot, [String])
    case bookmark(String, [String])
    case library(String, [String])

    public static let librariesID = "libraries"
    public static let libraries = Address.library(librariesID, [])

    public func appending(_ component: String) -> Address? {
        switch self {
        case .path(let p): return .path(PathUtil.join(p, component))
        case .app(let r, let c): return .app(r, c + [component])
        case .bookmark(let id, let c): return .bookmark(id, c + [component])
        case .library(let id, let c) where id != Address.librariesID: return .library(id, c + [component])
        default: return nil
        }
    }

    /// Explorer's Up: a drive goes to This PC, This PC to Home.
    public var parent: Address? {
        switch self {
        case .home, .gallery: return nil
        case .device: return .home
        case .locations: return .home
        case .path(let p):
            let s = PathUtil.standardize(p)
            if s == "/" { return .home }
            return .path(PathUtil.parent(s))
        case .app(let r, let c):
            return c.isEmpty ? .device : .app(r, Array(c.dropLast()))
        case .bookmark(let id, let c):
            return c.isEmpty ? .locations : .bookmark(id, Array(c.dropLast()))
        case .library(let id, let c):
            if id == Address.librariesID { return .home }
            return c.isEmpty ? .libraries : .library(id, Array(c.dropLast()))
        }
    }

    public var isFileSystem: Bool {
        switch self {
        case .path, .app, .bookmark: return true
        default: return false
        }
    }

    /// PhotoKit identifiers contain slashes, so components are escaped.
    public static func escape(_ component: String) -> String {
        component
            .replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "/", with: "%2F")
            .replacingOccurrences(of: "\\", with: "%5C")
    }

    public static func unescape(_ component: String) -> String {
        component
            .replacingOccurrences(of: "%5C", with: "\\")
            .replacingOccurrences(of: "%2F", with: "/")
            .replacingOccurrences(of: "%25", with: "%")
    }
}

public struct Crumb: Hashable, Sendable {
    public let title: String
    public let address: Address
    public init(title: String, address: Address) {
        self.title = title
        self.address = address
    }
}

public struct AddressBook: Sendable {
    public var containerPath: String
    public var bundlePath: String
    public var appName: String
    public var bundleTitle: String
    public var deviceTitle: String
    public var locationsTitle: String
    public var libraryTitles: [String: String]
    public var bookmarkNames: [String: String]
    public var componentTitles: [String: String]

    public init(containerPath: String, bundlePath: String, appName: String = "Tether Files",
                bundleTitle: String = "App bundle", deviceTitle: String = "This iPhone",
                locationsTitle: String = "Locations",
                libraryTitles: [String: String] = [:], bookmarkNames: [String: String] = [:],
                componentTitles: [String: String] = [:]) {
        self.containerPath = PathUtil.standardize(containerPath)
        self.bundlePath = PathUtil.standardize(bundlePath)
        self.appName = appName
        self.bundleTitle = bundleTitle
        self.deviceTitle = deviceTitle
        self.locationsTitle = locationsTitle
        self.libraryTitles = libraryTitles
        self.bookmarkNames = bookmarkNames
        self.componentTitles = componentTitles
    }

    /// `/var` and `/private/var` name the same place on iOS.
    public func normalize(path: String) -> Address {
        let p = PathUtil.standardize(path)
        let bare = PathUtil.stripPrivate(p)
        for (root, rootPath) in [(AppRoot.container, containerPath), (AppRoot.bundle, bundlePath)] {
            let r = PathUtil.stripPrivate(rootPath)
            if bare == r { return .app(root, []) }
            if bare.hasPrefix(r + "/") {
                let rest = String(bare.dropFirst(r.count + 1))
                return .app(root, rest.split(separator: "/").map(String.init))
            }
        }
        return .path(p)
    }

    public func filePath(_ address: Address) -> String? {
        switch address {
        case .path(let p): return PathUtil.standardize(p)
        case .app(.container, let c): return PathUtil.join(containerPath, c)
        case .app(.bundle, let c): return PathUtil.join(bundlePath, c)
        default: return nil
        }
    }

    private func libraryTitle(_ id: String) -> String {
        libraryTitles[id] ?? (id == Address.librariesID ? "Libraries" : id.capitalized)
    }

    private func componentTitle(_ c: String) -> String {
        componentTitles[c] ?? Address.unescape(c)
    }

    public func crumbs(_ address: Address) -> [Crumb] {
        switch address {
        case .home: return [Crumb(title: "Home", address: .home)]
        case .gallery: return [Crumb(title: "Gallery", address: .gallery)]
        case .device: return [Crumb(title: deviceTitle, address: .device)]
        case .locations: return [Crumb(title: locationsTitle, address: .locations)]
        case .path(let p):
            // the root always renders as "/" in the breadcrumb
            let s = PathUtil.standardize(p)
            var out = [Crumb(title: deviceTitle, address: .device), Crumb(title: "/", address: .path("/"))]
            if s == "/" { return out }
            var acc = ""
            for comp in PathUtil.components(s) {
                acc += "/" + comp
                out.append(Crumb(title: comp, address: .path(acc)))
            }
            return out
        case .app(let root, let comps):
            var out = [Crumb(title: deviceTitle, address: .device),
                       Crumb(title: root == .container ? appName : bundleTitle, address: .app(root, []))]
            for i in comps.indices {
                out.append(Crumb(title: comps[i], address: .app(root, Array(comps[...i]))))
            }
            return out
        case .bookmark(let id, let comps):
            var out = [Crumb(title: locationsTitle, address: .locations),
                       Crumb(title: bookmarkNames[id] ?? "Location", address: .bookmark(id, []))]
            for i in comps.indices {
                out.append(Crumb(title: comps[i], address: .bookmark(id, Array(comps[...i]))))
            }
            return out
        case .library(let id, let comps):
            var out = [Crumb(title: libraryTitle(Address.librariesID), address: .libraries)]
            if id == Address.librariesID { return out }
            out.append(Crumb(title: libraryTitle(id), address: .library(id, [])))
            for i in comps.indices {
                out.append(Crumb(title: componentTitle(comps[i]), address: .library(id, Array(comps[...i]))))
            }
            return out
        }
    }

    public func title(_ address: Address) -> String {
        crumbs(address).last?.title ?? ""
    }

    public func text(_ address: Address) -> String {
        switch address {
        case .home: return "Home"
        case .gallery: return "Gallery"
        case .device: return deviceTitle
        case .locations: return locationsTitle
        case .path, .app: return filePath(address) ?? ""
        case .bookmark(let id, let comps):
            return ([locationsTitle, bookmarkNames[id] ?? "Location"] + comps).joined(separator: "/")
        case .library(let id, let comps):
            if id == Address.librariesID { return libraryTitle(id) }
            return ([libraryTitle(id)] + comps).joined(separator: "/")
        }
    }

    public func parse(_ raw: String) -> Address? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        if text == "~" || text.hasPrefix("~/") {
            return normalize(path: containerPath + String(text.dropFirst()))
        }
        if text.hasPrefix("/") { return normalize(path: text) }
        let parts = text.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
        guard let first = parts.first?.lowercased() else { return nil }
        let rest = Array(parts.dropFirst())
        switch first {
        case "home" where rest.isEmpty: return .home
        case "gallery" where rest.isEmpty: return .gallery
        case deviceTitle.lowercased():
            return rest.isEmpty ? .device : normalize(path: "/" + rest.joined(separator: "/"))
        case appName.lowercased(): return .app(.container, rest)
        case bundleTitle.lowercased(): return .app(.bundle, rest)
        case locationsTitle.lowercased():
            if rest.isEmpty { return .locations }
            for (id, name) in bookmarkNames where name.lowercased() == rest[0].lowercased() {
                return .bookmark(id, Array(rest.dropFirst()))
            }
            return .locations
        default: break
        }
        if first == libraryTitle(Address.librariesID).lowercased() || first == Address.librariesID {
            if rest.isEmpty { return .libraries }
            return parse(rest.joined(separator: "/"))
        }
        for (id, title) in libraryTitles where id != Address.librariesID {
            if title.lowercased() == first || id.lowercased() == first { return .library(id, rest) }
        }
        for (id, name) in bookmarkNames where name.lowercased() == first {
            return .bookmark(id, rest)
        }
        return nil
    }
}

public enum PathUtil {
    public static func components(_ path: String) -> [String] {
        path.split(separator: "/").map(String.init)
    }

    /// Lexical only: never touches the file system.
    public static func standardize(_ path: String) -> String {
        if isStandard(path) { return path }  // fast path: no allocation
        var out: [String] = []
        for c in components(path) {
            if c == "." { continue }
            if c == ".." { if !out.isEmpty { out.removeLast() }; continue }
            out.append(c)
        }
        return "/" + out.joined(separator: "/")
    }

    static func isStandard(_ path: String) -> Bool {
        var path = path
        return path.withUTF8 { u -> Bool in
            let n = u.count
            guard n > 0, u[0] == 0x2F else { return false }
            if n == 1 { return true }
            if u[n - 1] == 0x2F { return false }
            var i = 1
            while i <= n {
                var j = i
                while j < n && u[j] != 0x2F { j += 1 }
                let len = j - i
                if len == 0 { return false }
                if u[i] == 0x2E && (len == 1 || (len == 2 && u[i + 1] == 0x2E)) { return false }
                i = j + 1
            }
            return true
        }
    }

    public static func join(_ base: String, _ comp: String) -> String {
        standardize(base + "/" + comp)
    }

    public static func join(_ base: String, _ comps: [String]) -> String {
        standardize(([base] + comps).joined(separator: "/"))
    }

    public static func parent(_ path: String) -> String {
        var c = components(standardize(path))
        if !c.isEmpty { c.removeLast() }
        return "/" + c.joined(separator: "/")
    }

    public static func stripPrivate(_ path: String) -> String {
        for p in ["/private/var", "/private/tmp", "/private/etc"] where path == p || path.hasPrefix(p + "/") {
            return String(path.dropFirst("/private".count))
        }
        return path
    }

    /// Maps `/var`, `/tmp`, `/etc` to their `/private` form so ancestor checks see one prefix.
    public static func canonical(_ path: String) -> String {
        let p = standardize(path)
        for seg in ["/var", "/tmp", "/etc"] where p == seg || p.hasPrefix(seg + "/") {
            return "/private" + p
        }
        return p
    }
}
