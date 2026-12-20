import Photos
import Common
import PhotosUI
import SwiftUI
import UIKit
import BackgroundTasks
import Contacts
import EventKit
import MediaPlayer
import Network
import UniformTypeIdentifiers
import FilesCore
import L10n

struct ProbeProgress {
    var running = false
    var processed = 0
    var discovered = 0
    var phase = ""

    var fraction: Double {
        discovered > 0 ? min(1, Double(processed) / Double(discovered)) : 0
    }
}

struct ScanState {
    var running = false
    var progress: ScanProgress?
    var started = Date()
}

@MainActor @Observable
final class AppModel {
    var tabs: [ExplorerTab] = []
    var activeID: UUID
    var pins: PinList
    var locations: LocationList
    var recents: RecentList
    var clipboard: ClipItems?
    var book: AddressBook
    var resolved: [String: URL] = [:]
    var alert: AlertInfo?
    var rename: RenameRequest?
    var properties: PropertiesTarget?
    var speedTestOpen = false
    var confirmDelete: [Entry]?
    var quickLook: URL?
    var quickLookItems: [URL] = []
    var busy: String?
    var scan = ScanState()
    var probe = ProbeProgress()
    var incrementalProbing = false
    var showOnboarding = false
    var ready = false
    var loadingPhase = L("files.status.starting")
    var canProceed = false
    @ObservationIgnored private var booting = false
    @ObservationIgnored private var didReady = false
    @ObservationIgnored private var filesServer: FilesService?
    let access: AccessStore
    @ObservationIgnored private var probeCancel = CancelFlag()
    @ObservationIgnored var grantedRootPaths: Set<String> = []
    @ObservationIgnored var locationRealPaths: [String: String] = [:]
    @ObservationIgnored var cachedDrives: [DriveInfo] = []
    @ObservationIgnored private var listingCache: [Address: (listing: Listing, at: Date)] = [:]
    @ObservationIgnored private var listingOrder: [Address] = []
    @ObservationIgnored private let listingTTL: TimeInterval = 20
    // "/" and system listings precomputed during Indexing; invalidated only by a full rescan
    @ObservationIgnored var warmCache: [Address: Listing] = [:]
    var navPaneOpen = true
    var showHidden: Bool { didSet { save("showHidden", showHidden); refilterAll() } }
    var showInaccessible: Bool { didSet { save("showInaccessible", showInaccessible); refilterAll() } }
    var singleTapOpens: Bool { didSet { save("singleTapOpens", singleTapOpens) } }
    var showCheckboxes: Bool { didSet { save("showCheckboxes", showCheckboxes) } }
    var showDetailsPane: Bool { didSet { save("showDetailsPane", showDetailsPane) } }
    var showPreviewPane: Bool { didSet { save("showPreviewPane", showPreviewPane) } }

    let photos = PhotosProvider()
    let music = MusicProvider()
    let contacts = ContactsProvider()
    let calendars = CalendarProvider(reminders: false)
    let reminders = CalendarProvider(reminders: true)
    let clipboardProvider = ClipboardProvider()
    @ObservationIgnored private var scanCancel = CancelFlag()
    @ObservationIgnored private let picker = PickerDelegate()

    private let pinStore = JSONStore<PinList>(url: FileSystem.support.appendingPathComponent("pins.json"))
    private let locationStore = JSONStore<LocationList>(url: FileSystem.support.appendingPathComponent("locations.json"))
    private let recentStore = JSONStore<RecentList>(url: FileSystem.support.appendingPathComponent("recents.json"))

    var providers: [LibraryProvider] {
        [photos, music, contacts, calendars, reminders, clipboardProvider]
    }

    init() {
        // cheap only: the heavy loading runs in bootstrap(), off the main thread
        FileSystem.prepareFolders()
        access = AccessStore(url: FileSystem.support.appendingPathComponent("access-cache.json"))
        let d = UserDefaults.standard
        d.register(defaults: ["singleTapOpens": true, "showDetailsPane": false, "showPreviewPane": false])
        showHidden = d.bool(forKey: "showHidden")
        showInaccessible = d.bool(forKey: "showInaccessible")
        singleTapOpens = d.bool(forKey: "singleTapOpens")
        showCheckboxes = d.bool(forKey: "showCheckboxes")
        showDetailsPane = d.bool(forKey: "showDetailsPane")
        showPreviewPane = d.bool(forKey: "showPreviewPane")
        pins = PinList(items: [.app(.container, ["Documents"]), .app(.container, ["Documents", "Received"]),
                               .library("photos", []), .device])
        locations = LocationList()
        recents = RecentList()
        book = AddressBook(containerPath: NSHomeDirectory(), bundlePath: Bundle.main.bundlePath)
        let first = ExplorerTab(address: .home)
        tabs = [first]
        activeID = first.id
        if let p = pinStore.load() { pins = p }
        if let l = locationStore.load() { locations = l }
        if let r = recentStore.load() { recents = r }
        rebuildBook()
    }

    /// Runs once after the first frame, off the main thread: loads the cache and warms listings so
    /// everything opens instantly when `ready` flips. First launch hands off to Indexing.
    func bootstrap() async {
        guard !booting, !ready else { return }
        booting = true
        let clock = Date()
        func tick(_ phase: String) { log.info("bootstrap \(phase, privacy: .public): \(Int(Date().timeIntervalSince(clock) * 1000))ms") }
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let store = access

        loadingPhase = L("files.app.phase.loadingIndex")
        await Task.detached { store.load(osVersion: os) }.value
        tick("cache loaded (\(store.recordCount) records)")

        loadingPhase = L("files.app.phase.resolvingLocations")
        let items = locations.items
        let resolvedData = await Task.detached { AppModel.resolveLocations(items) }.value
        for (id, url) in resolvedData.pairs { resolved[id] = url }
        grantedRootPaths = resolvedData.roots
        locationRealPaths = resolvedData.reals
        for (id, data, path) in resolvedData.stale { locations.update(id: id, bookmark: data, path: path) }
        if !resolvedData.stale.isEmpty { persist() }
        rebuildBook()
        tick("locations resolved (\(resolvedData.pairs.count))")

        if !store.isComplete {
            showOnboarding = true
            booting = false
            tick("needs onboarding")
            return
        }

        // the server needs only the cache and granted roots: answer the PC before the warm-up
        if FilesModule.shared.isRunning {
            startFilesServer()
            tick("server started")
        }

        loadingPhase = L("files.app.phase.warmingUp")
        await warm()
        tick("warmed")

        // optional phase: Proceed opens the app on the current cache
        loadingPhase = L("files.app.phase.updatingAccess")
        canProceed = true
        let before = store.recordCount
        await incrementalProbeAwait()
        canProceed = false
        let found = store.recordCount != before
        tick("access updated (\(store.recordCount) records, \(found ? "new items" : "no change"))")

        if found { await warm() }
        if incrementalProbing {
            incrementalProbing = false
            if found { refreshAll() }
        }
        markReady()   // no-op if Proceed already opened the app
        booting = false
    }

    private func markReady() {
        guard !didReady else { return }
        didReady = true
        ready = true
        load(active)
        onReady()
    }

    func proceed() {
        guard canProceed, !ready else { return }
        canProceed = false
        incrementalProbing = true
        markReady()
    }

    func onReady() {
        MetricsCollector.shared.start()
        DiagnosticsFiles.writeAll()
        startFilesServer()
    }

    /// Serves the drive on the data link's "files" service. Idempotent.
    func startFilesServer() {
        guard filesServer == nil else { return }
        let service = FilesService(access: access, grantedRoots: grantedRootPaths, model: self)
        filesServer = service
        service.start()
        KeepAlivePiP.shared.start() // keeps the server alive in the background
    }

    func mirrorListing(_ address: Address) async -> Listing {
        await listing(for: address)
    }

    /// "lib"/"loc" are the roots; "F:<text>" is a serialized folder address. Leaf handles go to the bridge.
    func mirrorAddress(forHandle handle: String) -> Address? {
        switch handle {
        case "lib": return .libraries
        case "loc": return .locations
        default:
            guard handle.hasPrefix("F:") else { return nil }
            return book.parse(String(handle.dropFirst(2)))
        }
    }

    /// nil for a streamed asset. Must be deterministic: the size measured from it is what a read returns.
    func mirrorVirtualData(_ key: String) async -> Data? {
        let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2, let p = provider(parts[0]) else { return nil }
        return await p.leafData(parts[1])
    }

    func mirrorVirtualStream(_ key: String) -> TFSGrowingLeaf? {
        let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2, let p = provider(parts[0]) else { return nil }
        return p.streamContent(parts[1])
    }

    func mirrorVirtualExport(_ key: String) async -> URL? {
        let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2, let p = provider(parts[0]) else { return nil }
        return try? await p.materialize(parts[1])
    }

    func mirrorFileExport(_ path: String) async -> URL? {
        let url = URL(fileURLWithPath: path)
        if needsCoordination(url) { try? await AppModel.coordinatedRead(url) }
        return url
    }

    func incrementalProbeAwait() async {
        guard access.isComplete else { return }
        let store = access
        let roots = probeRoots()
        await Task.detached { store.incrementalProbe(roots: roots, progress: { _, _ in }, cancelled: { false }) }.value
    }

    private func warm() async {
        let store = access
        let book = self.book
        let granted = grantedRootPaths
        let result = await Task.detached { () -> (drives: [DriveInfo], listings: [Address: Listing]) in
            let drv = FileSystem.drives()
            let sys = FileSystem.prewarmSystem(store: store, book: book, grantedRoots: granted)
            return (drv, sys)
        }.value
        cachedDrives = result.drives
        warmCache = result.listings
        warmCache[.libraries] = librariesRoot()
        warmCache[.locations] = locationsListing()
    }

    /// Off main: bookmark and symlink resolution can be slow for network providers.
    nonisolated static func resolveLocations(_ items: [SavedLocation])
        -> (pairs: [(String, URL)], roots: Set<String>, reals: [String: String], stale: [(String, Data, String)]) {
        var pairs: [(String, URL)] = []
        var roots = Set<String>()
        var reals = [String: String]()
        var stale: [(String, Data, String)] = []
        for item in items {
            var isStale = false
            guard let url = try? URL(resolvingBookmarkData: item.bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale) else { continue }
            _ = url.startAccessingSecurityScopedResource()
            pairs.append((item.id, url))
            let real = PathUtil.standardize(url.resolvingSymlinksInPath().path)
            reals[item.id] = real
            roots.insert(PathUtil.canonical(real))
            if isStale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                stale.append((item.id, fresh, url.path))
            }
        }
        return (pairs, roots, reals, stale)
    }

    private func save(_ key: String, _ v: Bool) { UserDefaults.standard.set(v, forKey: key) }

    var active: ExplorerTab { tabs.first { $0.id == activeID } ?? tabs[0] }

    func provider(_ id: String) -> LibraryProvider? { providers.first { $0.id == id } }

    func rebuildBook() {
        var titles: [String: String] = [Address.librariesID: L("files.nav.tetherLibraries")]
        for p in providers { titles[p.id] = p.title }
        book.libraryTitles = titles
        book.locationsTitle = L("files.nav.tetherLocations")
        book.bookmarkNames = Dictionary(uniqueKeysWithValues: locations.items.map { ($0.id, $0.name) })
    }

    func rootVirtualEntries() -> [Entry] {
        [Entry(id: "libraries", name: L("files.nav.tetherLibraries"), isFolder: true, typeName: L("files.app.type.libraries"), icon: .libraries,
               target: .address(.libraries),
               details: [Detail(L("files.details.type"), L("files.app.librariesDescription"))]),
         Entry(id: "locations", name: L("files.nav.tetherLocations"), isFolder: true, typeName: L("files.app.type.locations"), icon: .drive,
               target: .address(.locations),
               details: [Detail(L("files.details.type"), L("files.app.locationsDescription"))])]
    }

    func persist() {
        try? pinStore.save(pins)
        try? locationStore.save(locations)
        try? recentStore.save(recents)
    }


    func resolveBookmarks() {
        for item in locations.items where resolved[item.id] == nil {
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: item.bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { continue }
            _ = url.startAccessingSecurityScopedResource()
            resolved[item.id] = url
            if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                locations.update(id: item.id, bookmark: fresh, path: url.path)
            }
        }
    }

    func addLocation() {
        picker.present(types: [.folder], asCopy: false, multiple: true) { [weak self] urls in
            guard let self else { return }
            var last: String?
            for url in urls {
                _ = url.startAccessingSecurityScopedResource()
                guard let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else {
                    self.alert = AlertInfo(title: L("files.app.addLocationFailed.title"), message: L("files.app.addLocationFailed.message", ["name": url.lastPathComponent]))
                    continue
                }
                let item = self.locations.add(name: url.lastPathComponent.ifEmpty(L("files.app.defaultLocationName")), bookmark: data, path: url.path)
                self.resolved[item.id] = url
                // the bookmark now grants this subtree: drop stale denied records so it re-probes
                self.access.dropSubtree(PathUtil.standardize(url.resolvingSymlinksInPath().path))
                last = item.id
            }
            self.refreshGrantedRoots()
            self.rebuildBook()
            self.persist()
            self.invalidateListingCache()
            self.warmCache.removeAll()
            self.warmUp()
            for t in self.tabs where t.address == .locations { self.load(t) }
            if let id = last, let loc = self.locations.item(id), let addr = self.realAddress(loc) {
                self.navigate(self.active, to: addr)
            }
        }
    }

    func removeLocation(_ id: String) {
        let base = resolved[id].map { PathUtil.standardize($0.resolvingSymlinksInPath().path) }
        resolved[id]?.stopAccessingSecurityScopedResource()
        resolved[id] = nil
        locations.remove(id: id)
        pins.removeBookmark(id)
        refreshGrantedRoots()
        rebuildBook()
        persist()
        invalidateListingCache()
        warmCache.removeAll()
        if let base { access.dropSubtree(base) }
        warmUp()
        for t in tabs {
            let p = book.filePath(t.address).map(PathUtil.standardize)
            if let base, let p, p == base || p.hasPrefix(base + "/") { navigate(t, to: .locations) }
            else if case .bookmark(let b, _) = t.address, b == id { navigate(t, to: .locations) }
            else if t.address == .locations { load(t) }
        }
    }

    func renameLocation(_ id: String, to name: String) {
        locations.rename(id: id, to: name)
        rebuildBook()
        persist()
    }


    func newTab(_ address: Address = .home) {
        let t = ExplorerTab(address: address)
        tabs.append(t)
        activeID = t.id
        load(t)
    }

    func closeTab(_ t: ExplorerTab) {
        guard tabs.count > 1, let i = tabs.firstIndex(where: { $0.id == t.id }) else { return }
        tabs.remove(at: i)
        if activeID == t.id { activeID = tabs[min(i, tabs.count - 1)].id }
    }

    private func resolve(_ address: Address) -> Address {
        address == .device ? .path("/") : address
    }

    func navigate(_ tab: ExplorerTab, to address: Address) {
        let target = resolve(address)
        if target != tab.address {
            tab.back.append(tab.address)
            tab.forward.removeAll()
            tab.address = target
        }
        resetView(tab)
        load(tab)
    }

    func goBack(_ tab: ExplorerTab) {
        guard let a = tab.back.popLast() else { return }
        tab.forward.append(tab.address)
        tab.address = resolve(a)
        resetView(tab)
        load(tab)
    }

    func goForward(_ tab: ExplorerTab) {
        guard let a = tab.forward.popLast() else { return }
        tab.back.append(tab.address)
        tab.address = resolve(a)
        resetView(tab)
        load(tab)
    }

    func goUp(_ tab: ExplorerTab) {
        if let p = tab.address.parent { navigate(tab, to: p) }
    }

    private func resetView(_ tab: ExplorerTab) {
        tab.selection.removeAll()
        tab.filter = ""
        tab.searchTask?.cancel()
        tab.searchResults = nil
        tab.searching = false
    }

    func refresh(_ tab: ExplorerTab) { listingCache[tab.address] = nil; load(tab) }

    func refilterAll() {
        for t in tabs { t.recompute(showHidden: showHidden, showInaccessible: showInaccessible) }
    }

    func load(_ tab: ExplorerTab) {
        if tab.address == .device { tab.address = .path("/") }
        let token = UUID()
        tab.loadToken = token
        let address = tab.address
        // precomputed during Indexing
        if let warm = warmCache[address] {
            applyListing(warm, to: tab)
            tab.loading = false
            return
        }
        // virtual roots and folded system folders: no file I/O
        if let instant = instantListing(for: address) {
            applyListing(instant, to: tab)
            cacheListing(instant, for: address)
            tab.loading = false
            return
        }
        // recently opened: paint from the short cache, then refresh
        if let hit = listingCache[address], Date().timeIntervalSince(hit.at) < listingTTL {
            applyListing(hit.listing, to: tab)
            tab.loading = false
        } else {
            tab.loading = true
        }
        // live folders enumerate off the main thread
        Task {
            let listing = await self.listing(for: address)
            guard tab.loadToken == token else { return }
            self.cacheListing(listing, for: address)
            self.applyListing(listing, to: tab)
            tab.loading = false
        }
    }

    private func applyListing(_ listing: Listing, to tab: ExplorerTab) {
        var listing = listing
        if tab.address == .path("/") {
            let have = Set(listing.entries.map(\.id))
            for e in rootVirtualEntries() where !have.contains(e.id) { listing.entries.append(e) }
            listing.drives = []  // drives live on Home
            listing.banner = Banner(text: L("files.app.rootBanner"))
        }
        for (k, v) in listing.titles { book.componentTitles[k] = v }
        tab.listing = listing
        tab.recompute(showHidden: showHidden, showInaccessible: showInaccessible)
    }

    private func cacheListing(_ listing: Listing, for address: Address) {
        switch address {
        case .home, .gallery: return
        default: break
        }
        if listingCache[address] == nil { listingOrder.append(address) }
        listingCache[address] = (listing, Date())
        while listingOrder.count > 24 {
            let old = listingOrder.removeFirst()
            listingCache[old] = nil
        }
    }

    func invalidateListingCache() {
        listingCache.removeAll()
        listingOrder.removeAll()
    }

    func url(for address: Address) -> URL? {
        if let p = book.filePath(address) { return URL(fileURLWithPath: p) }
        if case .bookmark(let id, let comps) = address, let base = resolved[id] {
            return comps.reduce(base) { $0.appendingPathComponent($1) }
        }
        return nil
    }

    func instantListing(for address: Address) -> Listing? {
        switch address {
        case .home, .gallery:
            return Listing()
        case .device:
            return Listing()   // This iPhone redirects to "/"; never shown as its own page
        case .locations:
            return locationsListing()
        case .library(let id, _) where id == Address.librariesID:
            return librariesRoot()
        case .path, .app, .bookmark:
            guard let url = url(for: address) else { return nil }
            let path = PathUtil.standardize(url.path)
            guard let rec = access.cached(path), rec.blocked else { return nil }
            return FileSystem.foldedListing(path: path, store: access, grantedRoots: grantedRootPaths) {
                address.appending($0) ?? .home
            }
        default:
            return nil
        }
    }

    private func librariesRoot() -> Listing {
        var l = Listing()
        l.entries = providers.map { p in
            Entry(id: p.id, name: p.title, isFolder: true, typeName: L("files.app.type.library"), icon: p.icon,
                  target: .address(.library(p.id, [])), group: L("files.app.group.available"))
        }
        l.entries += AppModel.outOfReach.map { name, reason in
            Entry(id: "blocked-" + name, name: name, isFolder: true, typeName: L("files.app.type.notAvailable"), icon: .folder,
                  target: .address(.libraries), denied: reason, group: L("files.app.group.notAvailable"), inaccessible: true)
        }
        return l
    }

    private func locationsListing() -> Listing {
        var l = Listing()
        l.entries = locations.items.map { loc in
            // a location is a shortcut to its real path; access stays bookmark-scoped
            if let real = realPath(loc), let addr = realAddress(loc) {
                return Entry(id: loc.id, name: loc.name, isFolder: true, typeName: L("files.app.type.location"), icon: .drive,
                             target: .address(addr), note: real,
                             details: [Detail(L("files.app.detail.shortcutTo"), real), Detail(L("files.app.detail.added"), explorerDate(loc.added))])
            }
            return Entry(id: loc.id, name: loc.name, isFolder: true, typeName: L("files.app.type.location"), icon: .drive,
                         target: .address(.locations),
                         denied: L("files.app.locationUnavailable"),
                         note: loc.path,
                         details: [Detail(L("files.app.detail.bookmarkedPath"), loc.path), Detail(L("files.app.detail.added"), explorerDate(loc.added))])
        }
        l.banner = Banner(text: L("files.app.locationsBanner"), action: .addLocation)
        return l
    }

    private func listing(for address: Address) async -> Listing {
        if let instant = instantListing(for: address) { return instant }
        let store = access
        let granted = grantedRootPaths
        switch address {
        case .path, .app:
            guard let url = url(for: address) else { return Listing() }
            return await Task.detached {
                FileSystem.list(url: url, store: store, grantedRoots: granted) { address.appending($0) ?? .home }
            }.value
        case .bookmark(let id, _):
            guard let url = url(for: address) else {
                var l = Listing()
                l.banner = Banner(text: locations.item(id) == nil
                    ? L("files.app.locationRemoved")
                    : L("files.app.locationUnavailable"))
                return l
            }
            var l = await Task.detached {
                FileSystem.list(url: url, store: store, grantedRoots: granted) { address.appending($0) ?? .home }
            }.value
            if l.banner?.text == L("files.fs.readOnly") { l.banner = nil }
            return l
        case .library(let id, let comps):
            guard let p = provider(id) else { return Listing() }
            return await Task.detached { await p.list(comps) }.value
        default:
            return Listing()
        }
    }

    /// User data iOS gives no public read API for. Listed so the gap is visible.
    static let outOfReach: [(String, String)] = [
        (L("files.app.outOfReach.voiceMemos.name"), L("files.app.outOfReach.voiceMemos.reason")),
        (L("files.app.outOfReach.messages.name"), L("files.app.outOfReach.messages.reason")),
        (L("files.app.outOfReach.mail.name"), L("files.app.outOfReach.mail.reason")),
        (L("files.app.outOfReach.callHistory.name"), L("files.app.outOfReach.callHistory.reason")),
        (L("files.app.outOfReach.safariHistoryAndBookmarks.name"), L("files.app.outOfReach.safariHistoryAndBookmarks.reason")),
        (L("files.app.outOfReach.notes.name"), L("files.app.outOfReach.notes.reason")),
        (L("files.app.outOfReach.health.name"), L("files.app.outOfReach.health.reason")),
        (L("files.app.outOfReach.otherAppsFiles.name"), L("files.app.outOfReach.otherAppsFiles.reason")),
        (L("files.app.outOfReach.systemLogsAndCrashReports.name"), L("files.app.outOfReach.systemLogsAndCrashReports.reason")),
        (L("files.app.outOfReach.cameraRollFolderDCIM.name"), L("files.app.outOfReach.cameraRollFolderDCIM.reason")),
    ]


    func open(_ entry: Entry, in tab: ExplorerTab) {
        if entry.denied != nil { return }
        switch entry.target {
        case .address(let a):
            navigate(tab, to: a)
        case .file(let p):
            let url = URL(fileURLWithPath: p)
            if needsCoordination(url) {
                Task {
                    busy = L("files.app.busy.opening", ["name": entry.name])
                    defer { busy = nil }
                    do { preview(try await materialize(entry), among: nil) } catch { show(error, title: L("files.app.error.cantOpen", ["name": entry.name])) }
                    recents.add(name: entry.name, parent: tab.address)
                    persist()
                }
                return
            }
            let siblings = tab.visible.compactMap { $0.filePath }.map { URL(fileURLWithPath: $0) }
            preview(url, among: siblings.contains(url) ? siblings : [url])
            recents.add(name: entry.name, parent: tab.address)
            persist()
        case .virtual:
            Task {
                busy = L("files.app.busy.opening", ["name": entry.name])
                defer { busy = nil }
                do { preview(try await materialize(entry), among: nil) } catch { show(error, title: L("files.app.error.cantOpen", ["name": entry.name])) }
            }
        }
    }

    /// Provider files are read through NSFileCoordinator so the provider can download them first.
    func needsCoordination(_ url: URL) -> Bool {
        let p = PathUtil.canonical(url.standardizedFileURL.path)
        return grantedRootPaths.contains { p == $0 || p.hasPrefix($0 + "/") }
    }

    /// Cached: resolvingSymlinksInPath can touch the network and must stay off the main thread.
    func realPath(_ loc: SavedLocation) -> String? {
        locationRealPaths[loc.id]
    }

    func realAddress(_ loc: SavedLocation) -> Address? {
        realPath(loc).map { book.normalize(path: $0) }
    }

    func grantedRoots() -> Set<String> {
        grantedRootPaths
    }

    func refreshGrantedRoots() {
        var roots = Set<String>()
        var reals = [String: String]()
        for (id, url) in resolved {
            let real = PathUtil.standardize(url.resolvingSymlinksInPath().path)
            reals[id] = real
            roots.insert(PathUtil.canonical(real))
        }
        grantedRootPaths = roots
        locationRealPaths = reals
        filesServer?.updateGrantedRoots(roots)
    }

    nonisolated static func coordinatedRead(_ url: URL) async throws {
        try await Task.detached {
            var coordError: NSError?
            var readError: Error?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordError) { u in
                if !FileManager.default.isReadableFile(atPath: u.path) {
                    readError = ProviderError(message: L("files.app.error.providerUnavailable", ["name": u.lastPathComponent]))
                }
            }
            if let e = coordError ?? readError { throw e }
        }.value
    }

    func preview(_ url: URL, among list: [URL]?) {
        quickLookItems = list ?? [url]
        quickLook = url
    }

    func materialize(_ entry: Entry) async throws -> URL {
        switch entry.target {
        case .file(let p):
            let url = URL(fileURLWithPath: p)
            if needsCoordination(url) { try await AppModel.coordinatedRead(url) }
            return url
        case .virtual(let key):
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2, let p = provider(parts[0]) else { throw ProviderError(message: L("files.libraries.unknownItem")) }
            return try await p.materialize(parts[1])
        case .address(let a):
            guard let u = url(for: a) else { throw ProviderError(message: L("files.app.error.virtualFolder", ["name": entry.name])) }
            return u
        }
    }

    func show(_ error: Error, title: String) {
        alert = AlertInfo(title: title, message: error.localizedDescription)
    }

    func request(_ action: BannerAction, tab: ExplorerTab) {
        switch action {
        case .request(let id):
            Task {
                await provider(id)?.requestAccess()
                load(tab)
            }
        case .openSettings:
            SystemSettings.open()
        case .limitedPhotos:
            if let vc = topViewController() { PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: vc) }
        case .addLocation:
            addLocation()
        case .scan:
            startScan()
        }
    }


    /// Every library prompt in turn, then local network. Only undetermined ones prompt.
    func requestAllPermissions() async {
        if PhotosProvider.status == .notDetermined { await photos.requestAccess() }
        if MPMediaLibrary.authorizationStatus() == .notDetermined { await music.requestAccess() }
        if CNContactStore.authorizationStatus(for: .contacts) == .notDetermined { await contacts.requestAccess() }
        if EKEventStore.authorizationStatus(for: .event) == .notDetermined { await calendars.requestAccess() }
        if EKEventStore.authorizationStatus(for: .reminder) == .notDetermined { await reminders.requestAccess() }
        LocalNetwork.triggerPrompt()
        for t in tabs {
            switch t.address {
            case .library, .gallery: load(t)
            default: break
            }
        }
    }

    func completeOnboarding() {
        showOnboarding = false
        load(active)
    }

    func probeRoots() -> [String] {
        var roots = ["/"] + FileSystem.wellKnown
        roots += [NSHomeDirectory(), Bundle.main.bundlePath, Bundle.main.bundleURL.deletingLastPathComponent().path, NSTemporaryDirectory()]
        roots += resolved.values.map(\.path)
        return roots
    }

    /// Rebuilds the cache from scratch, never trusting an existing `complete` flag.
    func runFullProbe(onDone: (() -> Void)? = nil) {
        guard !probe.running else { onDone?(); return }
        let flag = CancelFlag()
        probeCancel = flag
        probe = ProbeProgress(running: true, processed: 0, discovered: 0, phase: L("files.status.indexing"))
        let store = access
        let roots = probeRoots()
        let book = self.book
        let granted = grantedRootPaths
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let sink = ProbeSink(model: self)
        Task.detached {
            store.clearAll(osVersion: os)  // fresh: no stale reuse
            store.fullProbe(roots: roots, progress: { sink.post($0, $1) }, cancelled: { flag.isSet })
            let drv = FileSystem.drives()
            let sys = FileSystem.prewarmSystem(store: store, book: book, grantedRoots: granted)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.cachedDrives = drv
                self.warmCache = sys
                self.warmCache[.libraries] = self.librariesRoot()
                self.warmCache[.locations] = self.locationsListing()
                // clamp so the bar never sticks at 99%
                let total = max(self.probe.processed, self.probe.discovered, 1)
                self.probe = ProbeProgress(running: true, processed: total, discovered: total, phase: L("files.status.indexing"))
                self.refreshAll()
            }
            try? await Task.sleep(nanoseconds: 350_000_000)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.probe = ProbeProgress()
                self.ready = true
                onDone?()
                self.onReady()
            }
        }
    }

    func warmUp() {
        guard access.isComplete, !probe.running else { return }
        Task { await warm() }
    }

    private var lastIncrementalProbe: Date?

    /// `onForeground`: the automatic run when the app becomes active, at most every 5 minutes
    /// (returning from Control Center to start mirroring must not rescan every time).
    func runIncrementalProbe(onForeground: Bool = false) {
        guard !probe.running, !incrementalProbing, access.isComplete else { return }
        if onForeground, let last = lastIncrementalProbe, Date().timeIntervalSince(last) < 300 { return }
        lastIncrementalProbe = Date()
        incrementalProbing = true
        let flag = CancelFlag()
        probeCancel = flag
        let store = access
        let roots = probeRoots()
        Task.detached {
            store.incrementalProbe(roots: roots, progress: { _, _ in }, cancelled: { flag.isSet })
            await MainActor.run { [weak self] in
                self?.incrementalProbing = false
                self?.refreshAll()
                self?.warmUp()
            }
        }
    }

    func fullRescan() {
        guard !probe.running else { return }
        access.clearAll(osVersion: ProcessInfo.processInfo.operatingSystemVersionString)
        runFullProbe()
    }

    func cancelProbe() { probeCancel.set() }


    func canWrite(_ tab: ExplorerTab) -> Bool {
        tab.listing.folderURL != nil && tab.listing.writable
    }

    func isDeletable(_ e: Entry) -> Bool {
        if e.filePath != nil { return true }
        if case .virtual(let k) = e.target { return k.hasPrefix("photos|") && !k.hasPrefix("photos|meta") }
        return false
    }

    func copy(_ entries: [Entry], cut: Bool) {
        let usable = entries.filter { e in
            if case .address = e.target { return url(for: target(e)) != nil }
            return true
        }
        guard !usable.isEmpty else { return }
        clipboard = ClipItems(entries: usable, cut: cut && usable.allSatisfy { $0.filePath != nil || isFolderOnDisk($0) })
    }

    private func target(_ e: Entry) -> Address {
        if case .address(let a) = e.target { return a }
        return .home
    }

    private func isFolderOnDisk(_ e: Entry) -> Bool {
        if case .address(let a) = e.target { return url(for: a) != nil }
        return false
    }

    func paste(into tab: ExplorerTab) {
        guard let dest = tab.listing.folderURL, tab.listing.writable else {
            alert = AlertInfo(title: L("files.app.paste.cantPasteHere"), message: L("files.app.paste.readOnly"))
            return
        }
        guard let clip = clipboard else {
            pasteSystemClipboard(into: dest, tab: tab)
            return
        }
        Task {
            busy = L("files.app.busy.pasting", ["items": ByteFormat.items(clip.entries.count)])
            defer { busy = nil }
            var errors: [String] = []
            for e in clip.entries {
                do {
                    let src = try await materialize(e)
                    let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: dest.path)) ?? [])
                    let name = UniqueName.copy(of: src.lastPathComponent, existing: existing)
                    let to = dest.appendingPathComponent(name)
                    try await Task.detached {
                        if clip.cut { try FileManager.default.moveItem(at: src, to: to) }
                        else { try FileManager.default.copyItem(at: src, to: to) }
                    }.value
                } catch {
                    errors.append("\(e.name): \(error.localizedDescription)")
                }
            }
            if clip.cut { clipboard = nil }
            if !errors.isEmpty { alert = AlertInfo(title: L("files.app.paste.someFailed"), message: errors.joined(separator: "\n")) }
            refreshAll()
        }
    }

    private func pasteSystemClipboard(into dest: URL, tab: ExplorerTab) {
        let pb = UIPasteboard.general
        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: dest.path)) ?? [])
        do {
            if pb.hasImages, let img = pb.image, let data = img.pngData() {
                try data.write(to: dest.appendingPathComponent(UniqueName.make(L("files.app.paste.imageName"), ext: "png", existing: existing)))
            } else if pb.hasURLs, let u = pb.url {
                let text = "[InternetShortcut]\r\nURL=\(u.absoluteString)\r\n"
                try Data(text.utf8).write(to: dest.appendingPathComponent(UniqueName.make(L("files.app.paste.linkName"), ext: "url", existing: existing)))
            } else if pb.hasStrings, let s = pb.string {
                try Data(s.utf8).write(to: dest.appendingPathComponent(UniqueName.make(L("files.app.paste.textName"), ext: "txt", existing: existing)))
            } else {
                alert = AlertInfo(title: L("files.app.paste.nothing.title"), message: L("files.app.paste.nothing.message"))
                return
            }
        } catch {
            show(error, title: L("files.app.paste.cantPaste"))
        }
        listingCache[tab.address] = nil
        load(tab)
    }

    func refreshAll() {
        invalidateListingCache()
        for t in tabs where t.address.isFileSystem || t.address == .device { load(t) }
    }

    func delete(_ entries: [Entry]) {
        Task {
            var errors: [String] = []
            let photoEntries = entries.filter { if case .virtual = $0.target { return true }; return false }
            if !photoEntries.isEmpty {
                do { try await photos.delete(photoEntries) } catch { errors.append(error.localizedDescription) }
            }
            for e in entries {
                let u: URL?
                if let p = e.filePath { u = URL(fileURLWithPath: p) }
                else if case .address(let a) = e.target { u = url(for: a) } else { u = nil }
                guard let u else { continue }
                do { try FileManager.default.removeItem(at: u) } catch { errors.append("\(e.name): \(error.localizedDescription)") }
            }
            if !errors.isEmpty { alert = AlertInfo(title: L("files.app.delete.someFailed"), message: errors.joined(separator: "\n")) }
            invalidateListingCache()
            for t in tabs { load(t) }
        }
    }

    func fileURL(_ e: Entry) -> URL? {
        if let p = e.filePath { return URL(fileURLWithPath: p) }
        if case .address(let a) = e.target { return url(for: a) }
        return nil
    }

    func commitRename(_ req: RenameRequest, in tab: ExplorerTab) {
        let name = req.text.trimmingCharacters(in: .whitespaces)
        if let problem = NameRules.problem(with: name) {
            alert = AlertInfo(title: L("files.app.rename.cantRename"), message: problem)
            return
        }
        if case .address(.bookmark(let id, let comps)) = req.entry.target, comps.isEmpty {
            renameLocation(id, to: name)
            listingCache[tab.address] = nil
            load(tab)
            return
        }
        guard let src = fileURL(req.entry), name != src.lastPathComponent else { return }
        let dst = src.deletingLastPathComponent().appendingPathComponent(name)
        do {
            if FileManager.default.fileExists(atPath: dst.path) && dst.path.lowercased() != src.path.lowercased() {
                throw ProviderError(message: L("files.app.rename.exists", ["name": name]))
            }
            try FileManager.default.moveItem(at: src, to: dst)
            tab.selection = [dst.path]
        } catch {
            show(error, title: L("files.app.rename.cantRenameItem", ["name": req.entry.name]))
        }
        listingCache[tab.address] = nil
        load(tab)
    }

    func newFolder(in tab: ExplorerTab) {
        guard let dest = tab.listing.folderURL else { return }
        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: dest.path)) ?? [])
        let url = dest.appendingPathComponent(UniqueName.make(L("files.app.create.newFolderName"), existing: existing))
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            let child = tab.address.appending(url.lastPathComponent) ?? .home
            rename = RenameRequest(entry: Entry(id: url.path, name: url.lastPathComponent, isFolder: true, target: .address(child)),
                                   text: url.lastPathComponent)
        } catch {
            show(error, title: L("files.app.create.cantCreateFolder"))
        }
        listingCache[tab.address] = nil
        load(tab)
    }

    func newTextDocument(in tab: ExplorerTab) {
        guard let dest = tab.listing.folderURL else { return }
        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: dest.path)) ?? [])
        let url = dest.appendingPathComponent(UniqueName.make(L("files.app.create.newTextDocumentName"), ext: "txt", existing: existing))
        do {
            try Data().write(to: url)
            rename = RenameRequest(entry: Entry(id: url.path, name: url.lastPathComponent, isFolder: false, target: .file(url.path)),
                                   text: url.lastPathComponent)
        } catch {
            show(error, title: L("files.app.create.cantCreateFile"))
        }
        listingCache[tab.address] = nil
        load(tab)
    }

    func importFiles(into tab: ExplorerTab) {
        guard let dest = tab.listing.folderURL else { return }
        picker.present(types: [.item], asCopy: true, multiple: true) { [weak self] urls in
            guard let self else { return }
            for u in urls {
                let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: dest.path)) ?? [])
                let to = dest.appendingPathComponent(UniqueName.copy(of: u.lastPathComponent, existing: existing))
                do { try FileManager.default.moveItem(at: u, to: to) } catch { self.show(error, title: L("files.app.import.cantImport", ["name": u.lastPathComponent])) }
            }
            self.listingCache[tab.address] = nil
            self.load(tab)
        }
    }

    func share(_ entries: [Entry]) {
        Task {
            busy = L("files.app.busy.preparing", ["items": ByteFormat.items(entries.count)])
            var urls: [URL] = []
            for e in entries {
                if let u = try? await materialize(e) { urls.append(u) }
            }
            busy = nil
            guard !urls.isEmpty, let vc = topViewController() else { return }
            let av = UIActivityViewController(activityItems: urls, applicationActivities: nil)
            av.popoverPresentationController?.sourceView = vc.view
            av.popoverPresentationController?.sourceRect = CGRect(x: vc.view.bounds.midX, y: 80, width: 1, height: 1)
            vc.present(av, animated: true)
        }
    }

    func copyPath(_ entries: [Entry], tab: ExplorerTab) {
        let paths = entries.map { e -> String in
            if let u = fileURL(e) { return u.path }
            if case .address(let a) = e.target { return book.text(a) }
            return book.text(tab.address) + "/" + e.name
        }
        UIPasteboard.general.string = paths.joined(separator: "\n")
    }

    func togglePin(_ a: Address) {
        if pins.contains(a) { pins.unpin(a) } else { pins.pin(a) }
        persist()
    }

    func copyToDocuments(_ entries: [Entry]) {
        Task {
            busy = L("files.app.busy.copyingToDocuments")
            defer { busy = nil }
            for e in entries {
                do {
                    let src = try await materialize(e)
                    let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: FileSystem.received.path)) ?? [])
                    try FileManager.default.copyItem(at: src, to: FileSystem.received.appendingPathComponent(UniqueName.copy(of: src.lastPathComponent, existing: existing)))
                } catch {
                    show(error, title: L("files.app.error.cantCopy", ["name": e.name]))
                }
            }
            refreshAll()
        }
    }


    func handleIncoming(_ url: URL) {
        guard url.isFileURL else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: FileSystem.received.path)) ?? [])
        let dest = FileSystem.received.appendingPathComponent(UniqueName.copy(of: url.lastPathComponent, existing: existing))
        do {
            if url.path.hasPrefix(FileSystem.documents.appendingPathComponent("Inbox").path) {
                try FileManager.default.moveItem(at: url, to: dest)
            } else {
                try FileManager.default.copyItem(at: url, to: dest)
            }
            let tab = active
            navigate(tab, to: .app(.container, ["Documents", "Received"]))
            tab.selection = [dest.path]
        } catch {
            show(error, title: L("files.app.error.cantReceive", ["name": url.lastPathComponent]))
        }
    }


    static let scanTaskID = "com.tetherly.dev.scan"
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    func startScan(onFinish: ((Bool) -> Void)? = nil) {
        guard !scan.running else { return }
        let flag = CancelFlag()
        scanCancel = flag
        scan = ScanState(running: true, progress: nil, started: Date())
        var roots = ["/"] + FileSystem.wellKnown
        roots += [NSHomeDirectory(), Bundle.main.bundlePath, Bundle.main.bundleURL.deletingLastPathComponent().path, NSTemporaryDirectory()]
        roots += resolved.values.map(\.path)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let folder = FileSystem.scans.appendingPathComponent("Scan \(f.string(from: Date()))")
        log.info("Scan started with \(roots.count) roots")
        let sink = ProgressSink(model: self)
        Task {
            let summary = await Task.detached {
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let writer = try? CSVIndexWriter(url: folder.appendingPathComponent("index.csv"))
                var last = Date.distantPast
                let summary = Crawler(roots: roots).run(progress: { p in
                    let now = Date()
                    guard now.timeIntervalSince(last) > 0.25 || p.current.isEmpty else { return }
                    last = now
                    sink.post(p)
                }, visit: { path, kind, size, mtime in
                    writer?.write(path: path, kind: kind, size: size, mtime: mtime)
                }, cancelled: { flag.isSet })
                writer?.close()
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                enc.dateEncodingStrategy = .iso8601
                try? enc.encode(summary).write(to: folder.appendingPathComponent("summary.json"))
                try? Data(ScanReport.summaryText(summary).utf8).write(to: folder.appendingPathComponent("Summary.txt"))
                return summary
            }.value
            scan.running = false
            log.info("Scan finished: \(summary.files) files, \(summary.folders) folders, cancelled \(summary.cancelled)")
            for t in tabs where t.address == .app(.container, ["Documents", "Scans"]) || t.address == .app(.container, ["Documents"]) { load(t) }
            endBackgroundTask()
            onFinish?(!summary.cancelled)
        }
    }

    /// If iOS wants the background time back, the scan stops (partial index kept) and a
    /// BGProcessingTask reruns it later.
    func enteredBackground() {
        guard scan.running, backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Scan") { [weak self] in
            guard let self else { return }
            self.cancelScan()
            self.scheduleBackgroundScan()
            self.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    func scheduleBackgroundScan() {
        let req = BGProcessingTaskRequest(identifier: AppModel.scanTaskID)
        req.requiresNetworkConnectivity = false
        req.requiresExternalPower = false
        do { try BGTaskScheduler.shared.submit(req) } catch { log.error("Couldn't schedule background scan: \(error.localizedDescription, privacy: .public)") }
    }

    func runBackgroundScan(_ task: BGProcessingTask) {
        task.expirationHandler = { [weak self] in
            Task { @MainActor in self?.cancelScan() }
        }
        if scan.running {
            task.setTaskCompleted(success: true)
            return
        }
        startScan { ok in task.setTaskCompleted(success: ok) }
    }

    func cancelScan() {
        scanCancel.set()
    }
}

final class ProgressSink: @unchecked Sendable {
    private weak var model: AppModel?

    init(model: AppModel) {
        self.model = model
    }

    func post(_ p: ScanProgress) {
        Task { @MainActor [weak self] in self?.model?.scan.progress = p }
    }
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

final class PickerDelegate: NSObject, UIDocumentPickerDelegate {
    private var onPick: (([URL]) -> Void)?

    @MainActor
    func present(types: [UTType], asCopy: Bool, multiple: Bool, onPick: @escaping ([URL]) -> Void) {
        self.onPick = onPick
        let p = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: asCopy)
        p.allowsMultipleSelection = multiple
        p.delegate = self
        topViewController()?.present(p, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        onPick?(urls)
        onPick = nil
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        onPick = nil
    }
}

@MainActor
func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    var vc = scene?.keyWindow?.rootViewController ?? scene?.windows.first?.rootViewController
    while let p = vc?.presentedViewController { vc = p }
    return vc
}

/// A short Bonjour browse that only exists to front-load the local-network prompt.
enum LocalNetwork {
    nonisolated(unsafe) static var browser: NWBrowser?

    static func triggerPrompt() {
        let params = NWParameters()
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: "_smb._tcp", domain: nil), using: params)
        b.stateUpdateHandler = { _ in }
        b.browseResultsChangedHandler = { _, _ in }
        browser?.cancel()
        browser = b
        b.start(queue: .global(qos: .utility))
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
            b.cancel()
            if browser === b { browser = nil }
        }
    }
}

final class ProbeSink: @unchecked Sendable {
    private weak var model: AppModel?

    init(model: AppModel?) {
        self.model = model
    }

    func post(_ processed: Int, _ discovered: Int) {
        Task { @MainActor [weak self] in
            guard let m = self?.model else { return }
            m.probe.processed = processed
            m.probe.discovered = discovered
        }
    }
}

// Lets the portal switch Files off: drops the "files" service, its channels and the keep-alive.
extension AppModel {
    var filesServerRunning: Bool { filesServer != nil }

    func stopFilesServer() {
        filesServer?.stop()
        filesServer = nil
        KeepAlivePiP.shared.stop()
        ScreenAwake.shared.set("files.drive", false)
    }
}
