import Photos
import SwiftUI
import TetherCore
import L10n

struct HomeView: View {
    @Environment(AppModel.self) private var model
    let tab: ExplorerTab

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                GroupHeader(title: L("files.home.quickAccess"), count: model.pins.items.count)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 6)], alignment: .leading, spacing: 6) {
                    ForEach(Array(model.pins.items.enumerated()), id: \.offset) { _, a in
                        Button { model.navigate(tab, to: a) } label: {
                            HStack(spacing: 10) {
                                FileIcon(kind: addressIcon(a, model: model), size: 40)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(model.book.title(a)).font(Theme.body).foregroundStyle(Theme.text).lineLimit(1)
                                    Text(model.book.crumbs(a).dropLast().map(\.title).joined(separator: " > ").ifEmpty(L("files.home.pinned")))
                                        .font(Theme.caption).foregroundStyle(Theme.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(Theme.secondary)
                            }
                            .padding(8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(L("files.actions.openInNewTab"), systemImage: "plus.square.on.square") { model.newTab(a) }
                            Button(L("files.actions.unpinFromQuickAccess"), systemImage: "pin.slash") { model.togglePin(a) }
                        }
                    }
                    Button { model.addLocation() } label: {
                        HStack(spacing: 10) {
                            FileIcon(kind: .drive, size: 40)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L("files.home.addLocation")).font(Theme.body).foregroundStyle(Theme.accent)
                                Text(L("files.home.addLocationDetail")).font(Theme.caption).foregroundStyle(Theme.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 8)

                if !model.cachedDrives.isEmpty {
                    DrivesView(drives: model.cachedDrives)
                }

                GroupHeader(title: L("files.home.recent"), count: model.recents.items.count)
                if model.recents.items.isEmpty {
                    Text(L("files.home.recentEmpty")).font(Theme.small).foregroundStyle(Theme.secondary).padding(.horizontal, 12)
                }
                ForEach(Array(model.recents.items.enumerated()), id: \.offset) { _, r in
                    Button { openRecent(r) } label: {
                        HStack(spacing: 8) {
                            FileIcon(kind: FileTypes.describe(name: r.name, isFolder: false).icon, size: 18)
                            Text(r.name).font(Theme.body).foregroundStyle(Theme.text).lineLimit(1)
                            Spacer(minLength: 8)
                            Text(model.book.title(r.parent)).font(Theme.caption).foregroundStyle(Theme.secondary).lineLimit(1)
                            Text(explorerDate(r.date)).font(Theme.caption).foregroundStyle(Theme.secondary)
                        }
                        .padding(.horizontal, 12).frame(height: 32).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.bottom, 20)
        }
    }

    private func openRecent(_ r: RecentItem) {
        guard let dir = model.url(for: r.parent) else { model.navigate(tab, to: r.parent); return }
        let url = dir.appendingPathComponent(r.name)
        if FileManager.default.fileExists(atPath: url.path) {
            model.preview(url, among: nil)
        } else {
            model.alert = AlertInfo(title: L("files.home.cantFind.title", ["name": r.name]), message: L("files.home.cantFind.message"))
        }
    }
}

struct GalleryView: View {
    @Environment(AppModel.self) private var model
    let tab: ExplorerTab
    @State private var assets: PHFetchResult<PHAsset>?
    @State private var sections: [(String, [Int])] = []
    @State private var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)

    var body: some View {
        VStack(spacing: 0) {
            if let b = model.photos.accessBanner() { BannerView(banner: b, tab: tab) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    ForEach(sections, id: \.0) { title, indexes in
                        Section {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 3)], spacing: 3) {
                                ForEach(indexes, id: \.self) { i in
                                    if let a = assets?.object(at: i) { GalleryCell(asset: a) }
                                }
                            }
                            .padding(.horizontal, 6)
                        } header: {
                            Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Theme.content)
                        }
                    }
                }
            }
        }
        .task(id: status) { load() }
        .onChange(of: tab.loading) { _, _ in status = PHPhotoLibrary.authorizationStatus(for: .readWrite) }
    }

    private func load() {
        guard status == .authorized || status == .limited else { return }
        let o = PHFetchOptions()
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let result = PHAsset.fetchAssets(with: o)
        let f = DateFormatter()
        f.dateFormat = "LLLL yyyy"
        var out: [(String, [Int])] = []
        result.enumerateObjects { a, i, _ in
            let key = a.creationDate.map { f.string(from: $0) } ?? L("files.gallery.unknownDate")
            if out.last?.0 == key { out[out.count - 1].1.append(i) } else { out.append((key, [i])) }
        }
        assets = result
        sections = out
    }
}

struct GalleryCell: View {
    @Environment(AppModel.self) private var model
    let asset: PHAsset
    @State private var image: UIImage?

    var body: some View {
        Color(hex: 0x808080).opacity(0.15)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill() }
            }
            .clipped()
            .overlay(alignment: .bottomTrailing) {
                if asset.mediaType == .video {
                    Text(String(format: "%d:%02d", Int(asset.duration) / 60, Int(asset.duration) % 60))
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.white).padding(3)
                        .shadow(radius: 2)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { open() }
            .contextMenu {
                Button(L("files.actions.open"), systemImage: "arrow.up.forward.square") { open() }
                Button(L("files.actions.copyToReceived"), systemImage: "square.and.arrow.down.on.square") { model.copyToDocuments([entry]) }
                Button(L("files.actions.share"), systemImage: "square.and.arrow.up") { model.share([entry]) }
                Button(L("files.actions.properties"), systemImage: "info.circle") { model.properties = PropertiesTarget(entries: model.photos.entries(single).filter { $0.id.hasSuffix("#0") }, folder: nil) }
            }
            .onAppear {
                model.photos.thumbnail(asset, side: 110) { image = $0 }
            }
    }

    private var single: PHFetchResult<PHAsset> {
        PHAsset.fetchAssets(withLocalIdentifiers: [asset.localIdentifier], options: nil)
    }

    private var entry: Entry {
        Entry(id: asset.localIdentifier + "#0", name: L("files.gallery.photoName"), isFolder: false, target: .virtual("photos|\(asset.localIdentifier)|0"))
    }

    private func open() {
        model.open(entry, in: model.active)
    }
}
