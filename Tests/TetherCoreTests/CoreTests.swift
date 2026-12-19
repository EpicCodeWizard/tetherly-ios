import Foundation
import Testing
@testable import TetherCore

let book = AddressBook(
    containerPath: "/var/mobile/Containers/Data/Application/ABC",
    bundlePath: "/private/var/containers/Bundle/Application/XYZ/TetherFiles.app",
    libraryTitles: ["libraries": "Libraries", "photos": "Photos", "music": "Music"],
    bookmarkNames: ["b1": "iCloud Drive"],
    componentTitles: ["albums": "Albums"]
)

@Suite struct AddressTests {
    @Test func normalizesContainerPathsWithPrivatePrefix() {
        #expect(book.normalize(path: "/private/var/mobile/Containers/Data/Application/ABC/Documents/x")
                == .app(.container, ["Documents", "x"]))
        #expect(book.normalize(path: "/var/mobile/Containers/Data/Application/ABC") == .app(.container, []))
        #expect(book.normalize(path: "/var/containers/Bundle/Application/XYZ/TetherFiles.app/Info.plist")
                == .app(.bundle, ["Info.plist"]))
        #expect(book.normalize(path: "/System//Library/./Fonts/") == .path("/System/Library/Fonts"))
        #expect(book.normalize(path: "/var/mobile/Containers/Data/Application/ABCD") == .path("/var/mobile/Containers/Data/Application/ABCD"))
    }

    @Test func crumbsForPaths() {
        let c = book.crumbs(.path("/System/Library/Fonts"))
        // The root shows as "/" in every path breadcrumb: This iPhone > / > System > Library > Fonts.
        #expect(c.map(\.title) == ["This iPhone", "/", "System", "Library", "Fonts"])
        #expect(c[1].address == .path("/"))
        #expect(c[3].address == .path("/System/Library"))
        #expect(book.crumbs(.path("/")).map(\.title) == ["This iPhone", "/"])
        #expect(Address.path("/System").parent == .path("/"))
        #expect(Address.path("/").parent == .home)   // up from the root listing goes to Home
        #expect(book.normalize(path: "/") == .path("/"))
    }

    @Test func crumbsForAppAndLibraries() {
        #expect(book.crumbs(.app(.container, ["Documents"])).map(\.title) == ["This iPhone", "Tether Files", "Documents"])
        #expect(book.crumbs(.library("photos", ["albums", "a%2Fb"])).map(\.title) == ["Libraries", "Photos", "Albums", "a/b"])
        #expect(book.crumbs(.bookmark("b1", ["Docs"])).map(\.title) == ["Locations", "iCloud Drive", "Docs"])
        #expect(book.title(.libraries) == "Libraries")
        #expect(book.crumbs(.locations).map(\.title) == ["Locations"])
    }

    @Test func textRoundTrips() {
        let addresses: [Address] = [.home, .gallery, .device, .locations, .path("/usr/lib"), .app(.container, ["Documents"]),
                                    .app(.bundle, []), .library("photos", ["albums"]), .libraries,
                                    .bookmark("b1", ["a", "b"])]
        for a in addresses {
            #expect(book.parse(book.text(a)) == a, "round trip \(a)")
        }
    }

    @Test func parsesTypedText() {
        #expect(book.parse("  /System\\Library ") == .path("/System\\Library"))
        #expect(book.parse("this iphone\\usr\\share") == .path("/usr/share"))
        #expect(book.parse("~/Documents") == .app(.container, ["Documents"]))
        #expect(book.parse("Libraries/Music") == .library("music", []))
        #expect(book.parse("icloud drive") == .bookmark("b1", []))
        #expect(book.parse("Locations") == .locations)
        #expect(book.parse("Locations/iCloud Drive/Docs") == .bookmark("b1", ["Docs"]))
        #expect(book.parse("nowhere") == nil)
        #expect(book.parse("") == nil)
    }

    @Test func parentsFollowExplorer() {
        #expect(Address.path("/System").parent == .path("/"))
        #expect(Address.path("/System/Library").parent == .path("/System"))
        #expect(Address.path("/").parent == .home)   // up from the root listing goes to Home
        #expect(Address.device.parent == .home)
        #expect(Address.locations.parent == .home)
        #expect(Address.app(.container, []).parent == .device)
        #expect(Address.library("photos", []).parent == .libraries)
        #expect(Address.libraries.parent == .home)
        #expect(Address.bookmark("b1", ["x"]).parent == .bookmark("b1", []))
        #expect(Address.bookmark("b1", []).parent == .locations)
        #expect(Address.home.parent == nil)
    }

    @Test func escapesComponents() {
        let id = "ABC-123/L0/001%"
        #expect(!Address.escape(id).contains("/"))
        #expect(Address.unescape(Address.escape(id)) == id)
    }

    @Test func addressCodableRoundTrip() throws {
        let a: [Address] = [.home, .path("/x"), .app(.bundle, ["a"]), .library("photos", ["b"])]
        let data = try JSONEncoder().encode(a)
        #expect(try JSONDecoder().decode([Address].self, from: data) == a)
    }
}

@Suite struct FormatTests {
    @Test func columnSizes() {
        #expect(ByteFormat.column(0) == "0 KB")
        #expect(ByteFormat.column(1) == "1 KB")
        #expect(ByteFormat.column(1024) == "1 KB")
        #expect(ByteFormat.column(1025) == "2 KB")
        #expect(ByteFormat.column(12_345 * 1024) == "12,345 KB")
    }

    @Test func shortSizes() {
        #expect(ByteFormat.short(0) == "0 bytes")
        #expect(ByteFormat.short(1) == "1 byte")
        #expect(ByteFormat.short(999) == "999 bytes")
        #expect(ByteFormat.short(1000) == "0.97 KB")
        #expect(ByteFormat.short(1536) == "1.50 KB")
        #expect(ByteFormat.short(10_752) == "10.5 KB")
        #expect(ByteFormat.short(126_464) == "123 KB")
        #expect(ByteFormat.short(1_228_800) == "1.17 MB")
        #expect(ByteFormat.short(5 * 1024 * 1024 * 1024) == "5.00 GB")
    }

    @Test func fullAndGrouping() {
        #expect(ByteFormat.full(1536) == "1.50 KB (1,536 bytes)")
        #expect(ByteFormat.full(12) == "12 bytes")
        #expect(ByteFormat.grouped(1_234_567) == "1,234,567")
        #expect(ByteFormat.items(1) == "1 item")
        #expect(ByteFormat.items(1200) == "1,200 items")
    }

    @Test func uniqueNames() {
        #expect(UniqueName.make("New folder", existing: []) == "New folder")
        #expect(UniqueName.make("New folder", existing: ["new folder", "New folder (2)"]) == "New folder (3)")
        #expect(UniqueName.make("New text document", ext: "txt", existing: ["New text document.txt"]) == "New text document (2).txt")
        #expect(UniqueName.copy(of: "a.TXT", existing: ["a.TXT"]) == "a - Copy.TXT")
        #expect(UniqueName.copy(of: "a.txt", existing: ["a.txt", "a - Copy.txt"]) == "a - Copy (2).txt")
        #expect(UniqueName.copy(of: "folder", existing: ["folder"]) == "folder - Copy")
        #expect(UniqueName.copy(of: "b.txt", existing: ["a.txt"]) == "b.txt")
    }

    @Test func nameRules() {
        #expect(NameRules.problem(with: "ok.txt") == nil)
        #expect(NameRules.problem(with: " ") != nil)
        #expect(NameRules.problem(with: "a/b") != nil)
        #expect(NameRules.problem(with: "..") != nil)
    }

    @Test func fileTypes() {
        #expect(FileTypes.describe(name: "x.PNG", isFolder: false).name == "PNG file")
        #expect(FileTypes.describe(name: "x.png", isFolder: false).icon == .image)
        #expect(FileTypes.describe(name: "README", isFolder: false).name == "File")
        #expect(FileTypes.describe(name: ".hidden", isFolder: false).name == "File")
        #expect(FileTypes.describe(name: "a.qqq", isFolder: false).name == "QQQ file")
        #expect(FileTypes.describe(name: "x", isFolder: true).name == "File folder")
    }
}

@Suite struct SortTests {
    func e(_ name: String, folder: Bool = false, size: Int64? = nil, date: Double = 0) -> Entry {
        Entry(id: name, name: name, isFolder: folder, size: size, modified: Date(timeIntervalSince1970: date),
              target: .file("/" + name))
    }

    @Test func naturalOrder() {
        #expect(EntrySort.natural("file2", "file10") == .orderedAscending)
        #expect(EntrySort.natural("File10", "file9") == .orderedDescending)
        #expect(EntrySort.natural("a", "B") == .orderedAscending)
        #expect(EntrySort.natural("x007", "x7") != .orderedSame)
    }

    @Test func foldersFirstAscendingLastDescending() {
        let items = [e("b.txt"), e("Zeta", folder: true), e("a10.txt"), e("a2.txt"), e("alpha", folder: true)]
        let asc = EntrySort.sorted(items, by: .name, ascending: true).map(\.name)
        #expect(asc == ["alpha", "Zeta", "a2.txt", "a10.txt", "b.txt"])
        let desc = EntrySort.sorted(items, by: .name, ascending: false).map(\.name)
        #expect(desc == asc.reversed())
    }

    @Test func sizeAndDate() {
        let items = [e("big", size: 100), e("small", size: 1), e("none"), e("dir", folder: true)]
        #expect(EntrySort.sorted(items, by: .size, ascending: true).map(\.name) == ["dir", "none", "small", "big"])
        let dated = [e("old", date: 1), e("new", date: 5), e("mid", date: 3)]
        #expect(EntrySort.sorted(dated, by: .modified, ascending: false).map(\.name) == ["new", "mid", "old"])
    }
}

@Suite struct ProbeTests {
    func tempDir() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("tether-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    // a folder of our own: "/" can hold unreadable files (/swapfile on CI runners)
    func readableDir() throws -> URL {
        let dir = try tempDir()
        try Data("hi".utf8).write(to: dir.appendingPathComponent("a.txt"))
        return dir
    }

    @Test func readableRootAndMissing() throws {
        let dir = try readableDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = PathProbe.probe(dir.path)
        #expect(root.status == .readable)
        #expect(root.isDirectory)
        #expect((root.childCount ?? 0) > 0)
        let missing = PathProbe.probe("/definitely/not/here")
        #expect(missing.status == .missing)
        #expect(missing.errno == ENOENT)
        #expect(missing.reason?.contains("ENOENT") == true)
    }

    @Test func deniedDirectoryAndFile() throws {
        guard getuid() != 0 else { return }
        let dir = try tempDir()
        defer { chmod(dir.path, 0o755); try? FileManager.default.removeItem(at: dir) }
        let locked = dir.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("secret.txt")
        try Data("hi".utf8).write(to: file)
        chmod(file.path, 0)
        chmod(locked.path, 0)
        let d = PathProbe.probe(locked.path)
        #expect(d.status == .visibleOnly)
        #expect(d.errno == EACCES)
        let f = PathProbe.probe(file.path)
        #expect(f.status == .visibleOnly)
        #expect(d.reason?.contains("EACCES") == true)
        let parent = PathProbe.probe(dir.path)
        #expect(parent.status == .listOnly)
        #expect(parent.childCount == 2)
        chmod(file.path, 0o644)
        chmod(locked.path, 0o755)
    }

    @Test func symlinkIsFollowed() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let link = dir.appendingPathComponent("link")
        let target = try readableDir()
        defer { try? FileManager.default.removeItem(at: target) }
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)
        let r = PathProbe.probe(link.path)
        #expect(r.isSymlink)
        #expect(r.linkTarget == target.path)
        #expect(r.isDirectory)
        #expect(r.status == .readable)
    }

    @Test func permissionString() {
        #expect(PathProbe.permissionString(mode: 0o040755) == "drwxr-xr-x")
        #expect(PathProbe.permissionString(mode: 0o100600) == "-rw-------")
    }
}

@Suite struct CrawlerTests {
    @Test func crawlsCountsAndDedupes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tether-crawl-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(at: dir.appendingPathComponent("a/b"), withIntermediateDirectories: true)
        try Data(count: 10).write(to: dir.appendingPathComponent("one.txt"))
        try Data(count: 300).write(to: dir.appendingPathComponent("a/two.png"))
        try Data(count: 5).write(to: dir.appendingPathComponent("a/b/three"))
        try fm.createSymbolicLink(atPath: dir.appendingPathComponent("loop").path, withDestinationPath: dir.path)
        defer { try? fm.removeItem(at: dir) }

        var visited: [String] = []
        let crawler = Crawler(roots: [dir.path, dir.appendingPathComponent("a").path])
        let s = crawler.run(progress: { _ in }, visit: { p, kind, _, _ in if kind == "file" { visited.append(p) } })
        #expect(s.files == 3)
        #expect(s.folders == 3)
        #expect(s.symlinks == 1)
        #expect(s.bytes == 315)
        #expect(s.largest.first?.size == 300)
        #expect(s.byType["png"]?.count == 1)
        #expect(s.byType["(none)"]?.bytes == 5)
        #expect(visited.count == 3)
        #expect(s.typesBySize.first?.ext == "png")
    }

    @Test func recordsMissingRoot() {
        let s = Crawler(roots: ["/nope/never"]).run(progress: { _ in })
        #expect(s.denied.first?.errno == ENOENT)
        #expect(s.files == 0)
    }

    @Test func cancels() {
        let s = Crawler(roots: ["/usr"]).run(progress: { _ in }, cancelled: { true })
        #expect(s.cancelled)
    }

    @Test func csvIndex() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("idx-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: url) }
        let w = try CSVIndexWriter(url: url)
        w.write(path: "/a,b", kind: "file", size: 3, mtime: 0)
        w.close()
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text == "path,kind,size,modified_utc\n\"/a,b\",file,3,1970-01-01T00:00:00Z\n")
        #expect(CSVIndexWriter.field("say \"hi\"") == "\"say \"\"hi\"\"\"")
    }
}

@Suite struct StoreTests {
    @Test func locationsDedupeAndRename() {
        var l = LocationList()
        let a = l.add(name: "Docs", bookmark: Data([1]), path: "/p/1", id: "a")
        let b = l.add(name: "Docs", bookmark: Data([2]), path: "/p/2", id: "b")
        #expect(b.name == "Docs (2)")
        let again = l.add(name: "Other", bookmark: Data([9]), path: "/p/1")
        #expect(again.id == a.id)
        #expect(l.items.count == 2)
        #expect(l.item("a")?.bookmark == Data([9]))
        l.rename(id: "a", to: "Docs (2)")
        #expect(l.item("a")?.name == "Docs (2) (2)")
        l.remove(id: "b")
        #expect(l.items.map(\.id) == ["a"])
    }

    @Test func persistence() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tether-\(UUID().uuidString)/pins.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = JSONStore<PinList>(url: url)
        #expect(store.load() == nil)
        var pins = PinList()
        pins.pin(.app(.container, ["Documents"]))
        pins.pin(.app(.container, ["Documents"]))
        pins.pin(.bookmark("x", []))
        try store.save(pins)
        var loaded = try #require(store.load())
        #expect(loaded.items.count == 2)
        loaded.removeBookmark("x")
        #expect(loaded.items == [.app(.container, ["Documents"])])
        try Data("garbage".utf8).write(to: url)
        #expect(store.load() == nil)
    }

    @Test func recents() {
        var r = RecentList()
        r.limit = 2
        r.add(name: "a", parent: .home)
        r.add(name: "b", parent: .home)
        r.add(name: "a", parent: .home)
        r.add(name: "c", parent: .home)
        #expect(r.items.map(\.name) == ["c", "a"])
    }
}

@Suite struct SystemPathsTests {
    @Test func listIsDedupedAndStandardized() {
        let k = SystemPaths.known
        #expect(k.count == Set(k).count)
        #expect(k.allSatisfy { $0 == PathUtil.standardize($0) })
        #expect(k.contains("/Library"))
        #expect(k.contains("/private/var/mobile/Media"))
    }

    // The regression: browsing /Library must reveal its known children inline.
    @Test func libraryChildrenAreFoldedIn() {
        let kids = Set(SystemPaths.children(of: "/Library"))
        for p in ["/Library/Preferences", "/Library/Caches", "/Library/Ringtones",
                  "/Library/Managed Preferences", "/Library/Logs", "/Library/Application Support"] {
            #expect(kids.contains(p), "missing \(p)")
        }
        #expect(kids.allSatisfy { PathUtil.parent($0) == "/Library" })
        // Only direct children, not grandchildren.
        #expect(!kids.contains("/Library"))
    }

    @Test func rootAndDeepParentsFoldCorrectly() {
        let root = Set(SystemPaths.children(of: "/"))
        for p in ["/Library", "/System", "/usr", "/private", "/var", "/Applications", "/bin"] {
            #expect(root.contains(p), "root missing \(p)")
        }
        let sys = Set(SystemPaths.children(of: "/System/Library"))
        for p in ["/System/Library/Frameworks", "/System/Library/Fonts", "/System/Library/Caches"] {
            #expect(sys.contains(p), "system library missing \(p)")
        }
        let media = Set(SystemPaths.children(of: "/private/var/mobile/Media"))
        for p in ["/private/var/mobile/Media/DCIM", "/private/var/mobile/Media/PhotoData"] {
            #expect(media.contains(p), "media missing \(p)")
        }
        #expect(SystemPaths.children(of: "/no/such/parent").isEmpty)
    }

    @Test func everyKnownPathSurfacesUnderItsParent() {
        // No known path silently disappears: each one is a child of its own parent directory.
        for p in SystemPaths.known where p != "/" {
            #expect(SystemPaths.children(of: PathUtil.parent(p)).contains(p), "orphaned \(p)")
        }
    }

    @Test func canonicalCollapsesPrivateSymlinks() {
        #expect(PathUtil.canonical("/var/mobile") == PathUtil.canonical("/private/var/mobile"))
        #expect(PathUtil.canonical("/var/mobile") == "/private/var/mobile")
        #expect(PathUtil.canonical("/tmp/x") == "/private/tmp/x")
        #expect(PathUtil.canonical("/etc") == "/private/etc")
        #expect(PathUtil.canonical("/System/Library") == "/System/Library")
    }

    // The a/b/c chain: a accessible lists b; b inaccessible lists c (a granted/known descendant).
    @Test func foldWalkableChainToGrantedDescendant() {
        let granted: Set<String> = [PathUtil.canonical("/a/b/c")]
        // b (inaccessible) lists c, the next step toward the granted path.
        #expect(Fold.children(of: "/a/b", known: [], cached: [], granted: granted) == ["/a/b/c"])
        // a lists b, one step toward it.
        #expect(Fold.children(of: "/a", known: [], cached: [], granted: granted) == ["/a/b"])
        // A deeper granted path still exposes only one step at a time.
        let deep: Set<String> = [PathUtil.canonical("/a/b/c/d/e")]
        #expect(Fold.children(of: "/a/b/c", known: [], cached: [], granted: deep) == ["/a/b/c/d"])

        // iCloud example through an inaccessible Library across the /private symlink.
        let icloud: Set<String> = [PathUtil.canonical("/var/mobile/Library/Mobile Documents/iCloud/Documents")]
        #expect(Fold.children(of: "/private/var/mobile/Library", known: [], cached: [], granted: icloud)
                == ["/private/var/mobile/Library/Mobile Documents"])
        #expect(Fold.children(of: "/var/mobile/Library", known: [], cached: [], granted: icloud)
                == ["/private/var/mobile/Library/Mobile Documents"])
    }

    @Test func foldDedupsKnownCachedAndGrantedByCanonical() {
        // A real cached child /var/mobile and a well-known /private/var/mobile collapse into one row.
        let out = Fold.children(of: "/private/var", known: ["/private/var/mobile"],
                                cached: ["/var/mobile"], granted: [PathUtil.canonical("/var/mobile")])
        #expect(out == ["/private/var/mobile"])
    }

    // A directory must never list itself as a child ("/" caches with parent "/").
    @Test func foldNeverListsSelf() {
        let out = Fold.children(of: "/", known: ["/private", "/System"],
                                cached: ["/", "/private", "/usr"], granted: ["/"])
        #expect(!out.contains("/"))
        #expect(Set(out) == ["/private", "/System", "/usr"])
        let nested = Fold.children(of: "/private/var", known: ["/private/var"],
                                   cached: ["/private/var", "/private/var/mobile"], granted: [])
        #expect(!nested.contains("/private/var"))
        #expect(nested == ["/private/var/mobile"])
    }
}

@Suite struct AccessStyleTests {
    @Test func readableOrListableIsAlwaysOpenable() {
        #expect(AccessStyle.directoryOpenable(status: .readable, hasKnownChildren: false, hasReadableDescendant: false))
        #expect(AccessStyle.directoryOpenable(status: .listOnly, hasKnownChildren: false, hasReadableDescendant: false))
        #expect(!AccessStyle.deadEnd(isDirectory: true, status: .readable, hasKnownChildren: false, hasReadableDescendant: false))
    }

    @Test func deniedDirWithKnownChildrenOrReadableDescendantStaysOpenable() {
        #expect(AccessStyle.directoryOpenable(status: .denied, hasKnownChildren: true, hasReadableDescendant: false))
        #expect(!AccessStyle.deadEnd(isDirectory: true, status: .denied, hasKnownChildren: true, hasReadableDescendant: false))
        #expect(AccessStyle.directoryOpenable(status: .visibleOnly, hasKnownChildren: false, hasReadableDescendant: true))
        #expect(!AccessStyle.deadEnd(isDirectory: true, status: .visibleOnly, hasKnownChildren: false, hasReadableDescendant: true))
    }

    @Test func deniedDirWithNothingIsDeadEnd() {
        #expect(!AccessStyle.directoryOpenable(status: .denied, hasKnownChildren: false, hasReadableDescendant: false))
        #expect(AccessStyle.deadEnd(isDirectory: true, status: .denied, hasKnownChildren: false, hasReadableDescendant: false))
    }

    @Test func deniedLeafIsAlwaysDeadEnd() {
        #expect(AccessStyle.deadEnd(isDirectory: false, status: .denied, hasKnownChildren: true, hasReadableDescendant: true))
    }

    // /Library and every list parent are denied on a stock device but must stay openable.
    @Test func blockedRealParentsStayOpenable() {
        for dir in ["/Library", "/private/var", "/private/var/mobile", "/System/Library"] {
            let has = !SystemPaths.children(of: dir).isEmpty
            #expect(has, "\(dir) should have folded children")
            #expect(AccessStyle.directoryOpenable(status: .denied, hasKnownChildren: has, hasReadableDescendant: false))
            #expect(!AccessStyle.deadEnd(isDirectory: true, status: .denied, hasKnownChildren: has, hasReadableDescendant: false))
        }
    }

    // Media is openable (has known children) and opens to children that are themselves dead ends.
    @Test func mediaOpensToGreyedDeadEnds() {
        let media = "/private/var/mobile/Media"
        let kids = SystemPaths.children(of: media)
        #expect(kids.contains("/private/var/mobile/Media/DCIM"))
        #expect(AccessStyle.directoryOpenable(status: .denied, hasKnownChildren: !kids.isEmpty, hasReadableDescendant: false))
        for child in kids {
            // No deeper known children: DCIM, PhotoData, Recordings, ... are true dead ends.
            let deeper = !SystemPaths.children(of: child).isEmpty
            #expect(!deeper, "\(child) should have no known children")
            #expect(AccessStyle.deadEnd(isDirectory: true, status: .denied, hasKnownChildren: deeper, hasReadableDescendant: false))
            #expect(!AccessStyle.directoryOpenable(status: .denied, hasKnownChildren: deeper, hasReadableDescendant: false))
        }
    }
}

@Suite struct AccessCacheTests {
    func rec(_ status: ProbeStatus, dir: Bool = true) -> AccessRecord {
        AccessRecord(status: status, errno: status == .denied ? 1 : 0, isDirectory: dir, childCount: dir ? 3 : nil)
    }

    @Test func readableDescendantDetection() {
        var c = AccessCache()
        c.set("/a/b/c", AccessRecord(status: .readable, isDirectory: true))
        c.set("/x", AccessRecord(status: .denied))
        #expect(c.hasReadableDescendant("/a"))
        #expect(c.hasReadableDescendant("/a/b"))
        #expect(!c.hasReadableDescendant("/x"))
        #expect(!c.hasReadableDescendant("/nope"))
    }

    @Test func readableDescendantIgnoresPrivatePrefix() {
        // The app container caches under /var/mobile/...; /private/var/mobile must still see it so
        // the path down to the container is never hidden as inaccessible.
        var c = AccessCache()
        c.set("/var/mobile/Containers/Data/Application/X", AccessRecord(status: .readable, isDirectory: true))
        #expect(c.hasReadableDescendant("/private/var/mobile"))
        #expect(c.hasReadableDescendant("/private"))
        #expect(c.hasReadableDescendant("/var/mobile/Containers"))
        #expect(!c.hasReadableDescendant("/System"))
    }

    @Test func removeSubtreeDropsPathAndDescendants() {
        var c = AccessCache()
        c.set("/loc", rec(.denied))
        c.set("/loc/sub/file", rec(.readable, dir: false))
        c.set("/loc2", rec(.readable))
        c.removeSubtree("/loc")
        #expect(!c.has("/loc"))
        #expect(!c.has("/loc/sub/file"))
        #expect(c.has("/loc2"))
    }

    @Test func setGetRemoveNormalizePaths() {
        var c = AccessCache(osVersion: "26.0")
        c.set("/private/var/mobile/../mobile/x", rec(.readable))
        #expect(c.has("/private/var/mobile/x"))
        #expect(c.get("/private/var//mobile/x")?.status == .readable)
        c.remove("/private/var/mobile/x")
        #expect(!c.has("/private/var/mobile/x"))
    }

    @Test func childrenAreDirectChildrenOnly() {
        var c = AccessCache()
        c.set("/a/b", rec(.readable))
        c.set("/a/b/c", rec(.readable))
        c.set("/a/d", rec(.denied))
        #expect(Set(c.children(of: "/a")) == ["/a/b", "/a/d"])
        #expect(c.children(of: "/a/b") == ["/a/b/c"])
    }

    @Test func adoptOnlyResetsOnVersionChange() {
        var c = AccessCache(osVersion: "26.0", complete: true)
        c.set("/x", rec(.readable))
        #expect(c.adopt(osVersion: "26.0") == false)
        #expect(c.complete && c.count == 1)
        #expect(c.adopt(osVersion: "27.0") == true)
        #expect(!c.complete && c.count == 0 && c.osVersion == "27.0")
    }

    @Test func recordBlockedAndReason() {
        #expect(rec(.readable).blocked == false)
        #expect(rec(.readable).reason == nil)
        #expect(rec(.listOnly).reason == nil)
        let denied = rec(.denied)
        #expect(denied.blocked)
        #expect(denied.reason?.contains("EPERM") == true)
    }

    @Test func codableRoundTrip() throws {
        var c = AccessCache(osVersion: "26.0", schema: 2, complete: true, builtAt: Date(timeIntervalSince1970: 100))
        c.set("/a", rec(.readable))
        c.set("/b", rec(.visibleOnly, dir: false))
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let back = try dec.decode(AccessCache.self, from: try enc.encode(c))
        #expect(back.count == 2)
        #expect(back.complete)
        #expect(back.schema == 2)
        #expect(back.get("/a")?.childCount == 3)
    }

    @Test func oldCacheWithoutSchemaFailsToDecode() {
        // A pre-schema cache file lacks the "schema" key, so it fails to decode and the store falls
        // back to a fresh (incomplete) cache, which re-runs the blocking first-launch probe.
        let old = #"{"osVersion":"26.0","complete":true,"records":{}}"#
        #expect((try? JSONDecoder().decode(AccessCache.self, from: Data(old.utf8))) == nil)
    }
}

@Suite struct ICSTests {
    @Test func escapesAndFolds() {
        #expect(ICS.escape("a,b;c\\d\ne") == "a\\,b\\;c\\\\d\\ne")
        let long = "SUMMARY:" + String(repeating: "é", count: 60)
        let folded = ICS.fold(long)
        for line in folded.components(separatedBy: "\r\n") {
            #expect(line.utf8.count <= 75)
        }
        #expect(folded.replacingOccurrences(of: "\r\n ", with: "") == long)
    }

    @Test func calendarBody() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let text = ICS.calendar(name: "Work", events: [
            ICSEvent(uid: "1", title: "Lunch, team", start: start, end: start.addingTimeInterval(3600)),
            ICSEvent(uid: "2", title: "Holiday", start: start, end: start, allDay: true),
        ], todos: [ICSTodo(uid: "t", title: "Buy milk", isCompleted: true, priority: 5)],
           now: start, timeZone: TimeZone(identifier: "UTC")!)
        #expect(text.hasPrefix("BEGIN:VCALENDAR\r\n"))
        #expect(text.hasSuffix("END:VCALENDAR\r\n"))
        #expect(text.contains("DTSTART:20231114T221320Z"))
        #expect(text.contains("SUMMARY:Lunch\\, team"))
        #expect(text.contains("DTSTART;VALUE=DATE:20231114\r\nDTEND;VALUE=DATE:20231115"))
        #expect(text.contains("STATUS:COMPLETED"))
        #expect(text.contains("X-WR-CALNAME:Work"))
    }
}
