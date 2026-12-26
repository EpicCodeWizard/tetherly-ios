import Common
import UIKit
import UniformTypeIdentifiers
import FilesCore
import L10n

/// The drive the PC mounts: the libraries (Photos, Music, Contacts, Calendars, Reminders,
/// Clipboard), saved locations and the Received folder,
/// served on the data link's "files" service.
@MainActor
final class AppModel {
    var locations: LocationList
    var book: AddressBook
    var resolved: [String: URL] = [:]
    var ready = false
    private var booting = false
    private var didReady = false
    private var filesServer: FilesService?
    let access: AccessStore
    var grantedRootPaths: Set<String> = []
    var locationRealPaths: [String: String] = [:]

    let photos = PhotosProvider()
    let music = MusicProvider()
    let contacts = ContactsProvider()
    let calendars = CalendarProvider(reminders: false)
    let reminders = CalendarProvider(reminders: true)
    let clipboardProvider = ClipboardProvider()
    private let picker = PickerDelegate()

    private let locationStore = JSONStore<LocationList>(url: FileSystem.support.appendingPathComponent("locations.json"))

    var providers: [LibraryProvider] {
        [photos, music, contacts, calendars, reminders, clipboardProvider]
    }

    init() {
        // cheap only: the heavy loading runs in bootstrap(), off the main thread
        FileSystem.prepareFolders()
        access = AccessStore(url: FileSystem.support.appendingPathComponent("access-cache.json"))
        locations = LocationList()
        book = AddressBook(containerPath: NSHomeDirectory(), bundlePath: Bundle.main.bundlePath)
        if let l = locationStore.load() { locations = l }
        rebuildBook()
    }

    /// Runs once after the first frame, off the main thread: loads the cache and resolves the
    /// locations, then answers the PC.
    func bootstrap() async {
        guard !booting, !ready else { return }
        booting = true
        let clock = Date()
        func tick(_ phase: String) { log.info("bootstrap \(phase, privacy: .public): \(Int(Date().timeIntervalSince(clock) * 1000))ms") }
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let store = access

        await Task.detached { store.load(osVersion: os) }.value
        tick("cache loaded (\(store.recordCount) records)")

        let items = locations.items
        let resolvedData = await Task.detached { AppModel.resolveLocations(items) }.value
        // a pick made meanwhile (setup's file access step) is already resolved: keep it
        for (id, url) in resolvedData.pairs where resolved[id] == nil { resolved[id] = url }
        grantedRootPaths.formUnion(resolvedData.roots)
        locationRealPaths.merge(resolvedData.reals) { current, _ in current }
        for (id, data, path) in resolvedData.stale { locations.update(id: id, bookmark: data, path: path) }
        if !resolvedData.stale.isEmpty { persist() }
        rebuildBook()
        tick("locations resolved (\(resolvedData.pairs.count))")

        markReady()
        booting = false
    }

    private func markReady() {
        guard !didReady else { return }
        didReady = true
        ready = true
        if FilesModule.shared.isRunning { startFilesServer() }
    }

    /// Serves the drive on the data link's "files" service. Idempotent.
    func startFilesServer() {
        guard filesServer == nil else { return }
        let service = FilesService(access: access, grantedRoots: grantedRootPaths, roots: driveRoots(), model: self)
        filesServer = service
        service.start()
    }

    func mirrorListing(_ address: Address) async -> Listing {
        await listing(for: address)
    }

    /// "F:<text>" is a serialized folder address. Leaf handles go to the bridge.
    func mirrorAddress(forHandle handle: String) -> Address? {
        guard handle.hasPrefix("F:") else { return nil }
        return book.parse(String(handle.dropFirst(2)))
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

    func provider(_ id: String) -> LibraryProvider? { providers.first { $0.id == id } }

    func rebuildBook() {
        var titles: [String: String] = [Address.librariesID: L("files.nav.tetherLibraries")]
        for p in providers { titles[p.id] = p.title }
        book.libraryTitles = titles
        book.locationsTitle = L("files.nav.tetherLocations")
        book.bookmarkNames = Dictionary(uniqueKeysWithValues: locations.items.map { ($0.id, $0.name) })
    }

    func persist() {
        try? locationStore.save(locations)
    }

    /// The folder picker: each pick is saved as a location (a security-scoped bookmark) that the
    /// PC's drive serves. `done` gets the new ids and the names that could not be saved; a cancel
    /// never calls it.
    func pickLocations(_ done: @escaping @MainActor (_ added: [String], _ failed: [String]) -> Void) {
        picker.present(types: [.folder], asCopy: false, multiple: true) { [weak self] urls in
            guard let self else { return }
            var added: [String] = []
            var failed: [String] = []
            for url in urls {
                _ = url.startAccessingSecurityScopedResource()
                // a drive's root reads "On My iPhone" or "iCloud Drive", not its folder name
                let name = ((try? url.resourceValues(forKeys: [.localizedNameKey]))?.localizedName ?? url.lastPathComponent)
                    .ifEmpty(L("files.app.defaultLocationName"))
                guard let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else {
                    failed.append(name)
                    continue
                }
                let item = self.locations.add(name: name, bookmark: data, path: url.path)
                self.resolved[item.id] = url
                // the bookmark now grants this subtree: drop stale denied records so it re-probes
                self.access.dropSubtree(PathUtil.standardize(url.resolvingSymlinksInPath().path))
                added.append(item.id)
            }
            self.refreshGrantedRoots()
            self.rebuildBook()
            self.persist()
            done(added, failed)
        }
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
        case .home, .gallery, .device:
            return Listing()
        case .locations:
            return locationsListing()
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
        filesServer?.updateDriveRoots(driveRoots())
    }

    /// The PC drive's root: the libraries, each location (a real folder served in place, or listed as
    /// unavailable when its bookmark no longer resolves), and the app's Received folder.
    func driveRoots() -> [TFSVirtualNode] {
        let now = TFSTime.ticks(from: Date())
        func folder(_ name: String, icon: TFSIcon, handle: String = "", real: String = "", unavailable: Bool = false) -> TFSVirtualNode {
            TFSVirtualNode(name: name, isDir: true, created: now, modified: now, accessed: now, changed: now,
                           icon: icon, handle: handle, realPath: real, unavailable: unavailable)
        }
        var nodes: [TFSVirtualNode] = providers.map {
            folder($0.title, icon: TFSIcon.from($0.icon), handle: "F:" + book.text(.library($0.id, [])))
        }
        for loc in locations.items {
            if let real = realPath(loc) {
                nodes.append(folder(loc.name, icon: .drive, real: real))
            } else {
                nodes.append(folder(L("files.drive.unavailable", ["name": loc.name]), icon: .drive, unavailable: true))
            }
        }
        // files opened in Tetherly from other apps land here, outside every picked location
        nodes.append(folder(L("files.drive.received"), icon: .folder, real: PathUtil.standardize(FileSystem.received.path)))
        let names = TFSRootNames.unique(nodes.map(\.name))
        for i in nodes.indices { nodes[i].name = names[i] }
        return nodes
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
        } catch {
            log.error("open in: \(url.lastPathComponent, privacy: .public) not received: \(error.localizedDescription, privacy: .public)")
        }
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

// Lets the portal switch Files off: drops the "files" service and its channels.
extension AppModel {
    func stopFilesServer() {
        filesServer?.stop()
        filesServer = nil
        ScreenAwake.shared.set("files.drive", false)
    }
}
