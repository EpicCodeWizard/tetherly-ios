import Photos
import QuickLookThumbnailing
import SwiftUI
import TetherCore
import L10n

struct FolderView: View {
    @Environment(AppModel.self) private var model
    let tab: ExplorerTab
    let compact: Bool

    var body: some View {
        Group {
            switch tab.address {
            case .home: HomeView(tab: tab)
            case .gallery: GalleryView(tab: tab)
            default: listingView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.content)
    }

    @ViewBuilder private var listingView: some View {
        VStack(spacing: 0) {
            // slim indicator: the rest of the UI stays responsive while the folder loads
            if tab.loading {
                LoadingStrip()
            }
            if let b = tab.listing.banner { BannerView(banner: b, tab: tab) }
            if tab.searchResults != nil {
                HStack {
                    Text(L("files.folder.searchResultsIn", ["place": model.book.title(tab.address)])).font(Theme.small).foregroundStyle(Theme.secondary)
                    Spacer()
                }
                .padding(.horizontal, 12).padding(.vertical, 4)
            }
            EntriesView(tab: tab, compact: compact)
        }
    }
}

struct LoadingStrip: View {
    @State private var shift = false
    var body: some View {
        GeometryReader { geo in
            Capsule()
                .fill(Theme.accent)
                .frame(width: geo.size.width * 0.35)
                .offset(x: shift ? geo.size.width * 0.65 : -geo.size.width * 0.35)
                .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: shift)
        }
        .frame(height: 2)
        .background(Theme.accent.opacity(0.15))
        .onAppear { shift = true }
    }
}

struct BannerView: View {
    @Environment(AppModel.self) private var model
    let banner: Banner
    let tab: ExplorerTab

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle.fill").foregroundStyle(Theme.accent)
            Text(banner.text).font(Theme.small).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let a = banner.action, !(a == .scan && model.scan.running) {
                Button(a.title) { model.request(a, tab: tab) }
                    .font(Theme.small)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.selection.opacity(0.45))
    }
}


struct EntriesView: View {
    @Environment(AppModel.self) private var model
    let tab: ExplorerTab
    let compact: Bool

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            ScrollView {
                VStack(spacing: 0) {
                    if !tab.listing.drives.isEmpty {
                        DrivesView(drives: tab.listing.drives)
                    }
                    if tab.visible.isEmpty && !tab.loading {
                        Text(tab.filter.isEmpty ? L("files.folder.empty") : L("files.folder.noMatches"))
                            .font(Theme.small).foregroundStyle(Theme.secondary)
                            .padding(.top, 40)
                    }
                    ForEach(groups, id: \.0) { title, items in
                        if let title, !title.isEmpty {
                            GroupHeader(title: title, count: items.count)
                        }
                        content(items, width: width)
                    }
                }
                .padding(.bottom, 20)
            }
            .contentShape(Rectangle())
            .contextMenu { BackgroundMenu(tab: tab) }
            .safeAreaInset(edge: .top, spacing: 0) {
                if tab.viewMode == .details && !tab.visible.isEmpty {
                    DetailsHeader(tab: tab, columns: Columns(width: width))
                }
            }
        }
    }

    private var groups: [(String?, [Entry])] {
        var out: [(String?, [Entry])] = []
        for e in tab.visible {
            if let last = out.last, last.0 == e.group { out[out.count - 1].1.append(e) } else { out.append((e.group, [e])) }
        }
        return out
    }

    @ViewBuilder private func content(_ items: [Entry], width: CGFloat) -> some View {
        switch tab.viewMode {
        case .details:
            LazyVStack(spacing: 0) {
                ForEach(items) { e in DetailsRow(entry: e, tab: tab, columns: Columns(width: width)) }
            }
        case .content:
            LazyVStack(spacing: 0) {
                ForEach(items) { e in ContentRow(entry: e, tab: tab) }
            }
        default:
            let spec = GridSpec(mode: tab.viewMode)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: spec.cell), spacing: 4)], alignment: .leading, spacing: 4) {
                ForEach(items) { e in GridCell(entry: e, tab: tab, spec: spec) }
            }
            .padding(8)
        }
    }
}

struct GroupHeader: View {
    let title: String
    let count: Int
    var body: some View {
        HStack(spacing: 8) {
            Text(L("files.folder.groupHeader", ["title": title, "count": String(count)])).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent)
            Rectangle().fill(Theme.divider).frame(height: 1)
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }
}

struct DrivesView: View {
    let drives: [DriveInfo]
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            GroupHeader(title: L("files.folder.devicesAndDrives"), count: drives.count)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 8)], alignment: .leading, spacing: 8) {
                ForEach(drives, id: \.name) { d in
                    HStack(spacing: 10) {
                        FileIcon(kind: .drive, size: 40)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(d.name).font(Theme.body).foregroundStyle(Theme.text).lineLimit(1)
                            GeometryReader { g in
                                let used = d.total > 0 ? CGFloat(d.total - d.free) / CGFloat(d.total) : 0
                                ZStack(alignment: .leading) {
                                    Rectangle().fill(Theme.driveTrack)
                                    Rectangle().fill(used > 0.9 ? Theme.danger : Theme.driveBar).frame(width: g.size.width * used)
                                }
                            }
                            .frame(height: 12)
                            Text(L("files.folder.driveFree", ["free": ByteFormat.short(d.free), "total": ByteFormat.short(d.total)]))
                                .font(Theme.caption).foregroundStyle(Theme.secondary)
                        }
                    }
                    .padding(8)
                }
            }
            .padding(.horizontal, 8)
        }
    }
}


struct Columns {
    let showDate: Bool
    let showItems: Bool
    let showType: Bool
    let date: CGFloat = 132
    let type: CGFloat = 124
    let items: CGFloat = 64
    let size: CGFloat = 76

    init(width: CGFloat) {
        showDate = width >= 470
        showItems = width >= 560
        showType = width >= 700
    }
}

struct DetailsHeader: View {
    @Environment(AppModel.self) private var model
    let tab: ExplorerTab
    let columns: Columns

    var body: some View {
        HStack(spacing: 0) {
            column(.name).frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 40)
            if columns.showDate { column(.modified).frame(width: columns.date, alignment: .leading) }
            if columns.showType { column(.type).frame(width: columns.type, alignment: .leading) }
            if columns.showItems {
                Text(L("files.props.items")).font(Theme.header).foregroundStyle(Theme.secondary)
                    .frame(width: columns.items, alignment: .trailing).padding(.trailing, 6)
                    .overlay(alignment: .leading) { Rectangle().fill(Theme.divider).frame(width: 1, height: 16) }
            }
            column(.size).frame(width: columns.size, alignment: .trailing).padding(.trailing, 12)
        }
        .frame(height: 30)
        .background(Theme.content)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.divider).frame(height: 1) }
    }

    private func column(_ key: SortKey) -> some View {
        Button {
            if tab.sortKey == key { tab.ascending.toggle() } else { tab.sortKey = key; tab.ascending = true }
            tab.recompute(showHidden: model.showHidden, showInaccessible: model.showInaccessible)
        } label: {
            HStack(spacing: 4) {
                Text(key.title).font(Theme.header).foregroundStyle(Theme.secondary)
                if tab.sortKey == key {
                    Image(systemName: tab.ascending ? "chevron.up" : "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.secondary)
                }
            }
            .padding(.horizontal, 6)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .trailing) { Rectangle().fill(Theme.divider).frame(width: 1, height: 16) }
    }
}

struct ItemInteraction: ViewModifier {
    @Environment(AppModel.self) private var model
    let entry: Entry
    let tab: ExplorerTab

    func body(content: Content) -> some View {
        if entry.denied != nil {
            // blocked: a tap only selects it, so its reason stays reachable in Properties
            content
                .onTapGesture { tab.selection = tab.selection.contains(entry.id) ? [] : [entry.id] }
                .contextMenu { ItemMenu(entry: entry, tab: tab) }
        } else if model.singleTapOpens {
            content
                .onTapGesture {
                    if tab.selection.isEmpty { model.open(entry, in: tab) } else { toggle() }
                }
                .contextMenu { ItemMenu(entry: entry, tab: tab) }
        } else {
            content
                .onTapGesture(count: 2) { model.open(entry, in: tab) }
                .onTapGesture { tab.selection = [entry.id] }
                .contextMenu { ItemMenu(entry: entry, tab: tab) }
        }
    }

    private func toggle() {
        if tab.selection.contains(entry.id) { tab.selection.remove(entry.id) } else { tab.selection.insert(entry.id) }
    }
}

struct CheckBox: View {
    @Environment(AppModel.self) private var model
    let entry: Entry
    let tab: ExplorerTab

    var body: some View {
        let on = tab.selection.contains(entry.id)
        let visible = model.showCheckboxes || !tab.selection.isEmpty
        Button {
            if on { tab.selection.remove(entry.id) } else { tab.selection.insert(entry.id) }
        } label: {
            Image(systemName: on ? "checkmark.square.fill" : "square")
                .font(.system(size: 15))
                .foregroundStyle(on ? Theme.accent : Theme.secondary.opacity(visible ? 1 : 0.35))
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(on ? L("files.folder.deselectItem", ["name": entry.name]) : L("files.folder.selectItem", ["name": entry.name]))
    }
}

struct DetailsRow: View {
    @Environment(AppModel.self) private var model
    let entry: Entry
    let tab: ExplorerTab
    let columns: Columns

    var body: some View {
        let selected = tab.selection.contains(entry.id)
        let cut = model.clipboard?.cut == true && model.clipboard?.entries.contains(where: { $0.id == entry.id }) == true
        HStack(spacing: 0) {
            CheckBox(entry: entry, tab: tab).padding(.leading, 4)
            HStack(spacing: 8) {
                FileIcon(kind: entry.icon, size: 18, denied: entry.denied != nil, restricted: entry.restricted != nil, link: entry.isSymlink)
                Text(entry.name).font(Theme.body).foregroundStyle(entry.denied != nil ? Theme.denied : Theme.text).lineLimit(1)
                Spacer(minLength: 0)
                if let c = entry.cloud { CloudBadge(state: c) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if columns.showDate {
                Text(explorerDate(entry.modified)).font(Theme.small).foregroundStyle(Theme.secondary).lineLimit(1)
                    .frame(width: columns.date, alignment: .leading).padding(.leading, 6)
            }
            if columns.showType {
                Text(entry.typeName).font(Theme.small).foregroundStyle(entry.denied != nil ? Theme.denied : Theme.secondary).lineLimit(1)
                    .frame(width: columns.type, alignment: .leading).padding(.leading, 6)
            }
            if columns.showItems {
                Text(entry.isFolder && entry.denied == nil ? (entry.itemCount.map { ByteFormat.grouped(Int64($0)) } ?? "") : "")
                    .font(Theme.small).foregroundStyle(Theme.secondary).lineLimit(1)
                    .frame(width: columns.items, alignment: .trailing).padding(.trailing, 6)
            }
            Text(entry.size.map(ByteFormat.column) ?? "").font(Theme.small).foregroundStyle(Theme.secondary).lineLimit(1)
                .frame(width: columns.size, alignment: .trailing).padding(.trailing, 12)
        }
        .frame(minHeight: Theme.rowHeight)
        .background(RoundedRectangle(cornerRadius: 4).fill(selected ? Theme.selection : Color.clear).padding(.horizontal, 4))
        .opacity(cut ? 0.5 : 1)
        .contentShape(Rectangle())
        .modifier(ItemInteraction(entry: entry, tab: tab))
    }
}

struct CloudBadge: View {
    let state: CloudState
    var body: some View {
        switch state {
        case .notDownloaded: Image(systemName: "icloud").font(.system(size: 11)).foregroundStyle(Theme.accent)
        case .downloading: Image(systemName: "arrow.down.circle").font(.system(size: 11)).foregroundStyle(Theme.accent)
        case .downloaded: Image(systemName: "checkmark.circle.fill").font(.system(size: 11)).foregroundStyle(Color(hex: 0x0F7B0F))
        case .local: EmptyView()
        }
    }
}

struct ContentRow: View {
    @Environment(AppModel.self) private var model
    let entry: Entry
    let tab: ExplorerTab

    var body: some View {
        let selected = tab.selection.contains(entry.id)
        HStack(spacing: 10) {
            CheckBox(entry: entry, tab: tab)
            Thumbnail(entry: entry, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name).font(Theme.body).foregroundStyle(entry.denied != nil ? Theme.denied : Theme.text).lineLimit(1)
                Text(entry.denied ?? entry.note ?? entry.typeName).font(Theme.caption).foregroundStyle(Theme.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 2) {
                Text(explorerDate(entry.modified)).font(Theme.caption).foregroundStyle(Theme.secondary)
                Text(entry.size.map(ByteFormat.short) ?? "").font(Theme.caption).foregroundStyle(Theme.secondary)
            }
            .padding(.trailing, 12)
        }
        .frame(minHeight: 54)
        .background(RoundedRectangle(cornerRadius: 4).fill(selected ? Theme.selection : Color.clear).padding(.horizontal, 4))
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.divider.opacity(0.6)).frame(height: 1).padding(.leading, 90) }
        .contentShape(Rectangle())
        .modifier(ItemInteraction(entry: entry, tab: tab))
    }
}


struct GridSpec {
    var icon: CGFloat
    var cell: CGFloat
    var horizontal: Bool
    var tiles: Bool

    init(mode: ViewMode) {
        switch mode {
        case .extraLarge: (icon, cell, horizontal, tiles) = (120, 150, false, false)
        case .large: (icon, cell, horizontal, tiles) = (72, 100, false, false)
        case .medium: (icon, cell, horizontal, tiles) = (44, 82, false, false)
        case .small: (icon, cell, horizontal, tiles) = (16, 170, true, false)
        case .list: (icon, cell, horizontal, tiles) = (16, 220, true, false)
        case .tiles: (icon, cell, horizontal, tiles) = (48, 250, true, true)
        default: (icon, cell, horizontal, tiles) = (16, 200, true, false)
        }
    }
}

struct GridCell: View {
    @Environment(AppModel.self) private var model
    let entry: Entry
    let tab: ExplorerTab
    let spec: GridSpec

    var body: some View {
        let selected = tab.selection.contains(entry.id)
        Group {
            if spec.horizontal {
                HStack(spacing: 8) {
                    Thumbnail(entry: entry, size: spec.icon)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.name).font(Theme.body).foregroundStyle(entry.denied != nil ? Theme.denied : Theme.text).lineLimit(1)
                        if spec.tiles {
                            Text(entry.denied ?? entry.typeName).font(Theme.caption).foregroundStyle(Theme.secondary).lineLimit(1)
                            Text(entry.size.map(ByteFormat.short) ?? entry.note ?? "").font(Theme.caption).foregroundStyle(Theme.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 6)
                .frame(minHeight: spec.tiles ? 60 : 28)
            } else {
                VStack(spacing: 4) {
                    Thumbnail(entry: entry, size: spec.icon)
                        .frame(height: spec.icon)
                    Text(entry.name).font(Theme.small).foregroundStyle(entry.denied != nil ? Theme.denied : Theme.text)
                        .lineLimit(2).multilineTextAlignment(.center)
                }
                .padding(6)
                .frame(maxWidth: .infinity)
            }
        }
        .background(RoundedRectangle(cornerRadius: 4).fill(selected ? Theme.selection : Color.clear))
        .overlay(alignment: .topLeading) {
            if selected || model.showCheckboxes {
                Image(systemName: selected ? "checkmark.square.fill" : "square").font(.system(size: 13))
                    .foregroundStyle(selected ? Theme.accent : Theme.secondary).padding(3)
                    .onTapGesture {
                        if selected { tab.selection.remove(entry.id) } else { tab.selection.insert(entry.id) }
                    }
            }
        }
        .contentShape(Rectangle())
        .modifier(ItemInteraction(entry: entry, tab: tab))
    }
}

struct Thumbnail: View {
    @Environment(AppModel.self) private var model
    let entry: Entry
    let size: CGFloat
    @State private var image: UIImage?

    private var wantsThumb: Bool {
        guard size >= 32, entry.denied == nil, !entry.isFolder else { return false }
        if entry.thumbnailKey != nil { return true }
        return entry.filePath != nil && [.image, .video, .pdf, .word, .excel, .powerpoint, .text, .font].contains(entry.icon)
    }

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
                    .frame(maxWidth: size, maxHeight: size)
                    .shadow(color: .black.opacity(0.15), radius: 1, y: 0.5)
            } else {
                FileIcon(kind: entry.icon, size: size, denied: entry.denied != nil, restricted: entry.restricted != nil, link: entry.isSymlink)
            }
        }
        .frame(width: size, height: size)
        .task(id: entry.id) {
            guard wantsThumb else { return }
            if let cached = ThumbCache.shared.object(forKey: "\(entry.id)@\(Int(size))" as NSString) {
                image = cached
                return
            }
            if let key = entry.thumbnailKey {
                model.photos.thumbnail(key, side: size) { img in
                    if let img {
                        image = img
                        ThumbCache.shared.setObject(img, forKey: "\(entry.id)@\(Int(size))" as NSString)
                    }
                }
            } else if let p = entry.filePath {
                let req = QLThumbnailGenerator.Request(fileAt: URL(fileURLWithPath: p), size: CGSize(width: size, height: size),
                                                       scale: UIScreen.main.scale, representationTypes: .thumbnail)
                if let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req) {
                    image = rep.uiImage
                    ThumbCache.shared.setObject(rep.uiImage, forKey: "\(entry.id)@\(Int(size))" as NSString)
                }
            }
        }
    }
}

enum ThumbCache {
    static let shared: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 800
        return c
    }()
}


struct ItemMenu: View {
    @Environment(AppModel.self) private var model
    let entry: Entry
    let tab: ExplorerTab

    var body: some View {
        // in Locations the menu acts on the bookmark, not the folder it points at
        if let loc = tab.address == .locations ? model.locations.item(entry.id) : nil {
            locationMenu(loc)
        } else {
            normalMenu()
        }
    }

    @ViewBuilder
    private func locationMenu(_ loc: SavedLocation) -> some View {
        Button(L("files.actions.open"), systemImage: "arrow.up.forward.square") { model.open(entry, in: tab) }
        if case .address(let a) = entry.target {
            Button(L("files.actions.openInNewTab"), systemImage: "plus.square.on.square") { model.newTab(a) }
            Button(model.pins.contains(a) ? L("files.actions.unpinFromQuickAccess") : L("files.actions.pinToQuickAccess"), systemImage: "pin") { model.togglePin(a) }
        }
        Divider()
        Button(L("files.actions.rename"), systemImage: "character.cursor.ibeam") {
            model.rename = RenameRequest(entry: Entry(id: loc.id, name: loc.name, isFolder: true,
                                                      target: .address(.bookmark(loc.id, []))), text: loc.name)
        }
        Button(L("files.actions.removeLocation"), systemImage: "eject", role: .destructive) { model.removeLocation(loc.id) }
        Divider()
        Button(L("files.actions.properties"), systemImage: "info.circle") { model.properties = PropertiesTarget(entries: [entry], folder: nil) }
    }

    @ViewBuilder
    private func normalMenu() -> some View {
        let items = tab.selection.contains(entry.id) && tab.selection.count > 1 ? tab.selectedEntries : [entry]
        let single = items.count == 1
        let isVirtual: Bool = { if case .virtual = entry.target { return true }; return false }()
        if single {
            Button(L("files.actions.open"), systemImage: "arrow.up.forward.square") { model.open(entry, in: tab) }
            if case .address(let a) = entry.target {
                Button(L("files.actions.openInNewTab"), systemImage: "plus.square.on.square") { model.newTab(a) }
                Button(model.pins.contains(a) ? L("files.actions.unpinFromQuickAccess") : L("files.actions.pinToQuickAccess"), systemImage: "pin") { model.togglePin(a) }
            }
        }
        Divider()
        Button(L("files.actions.cut"), systemImage: "scissors") { model.copy(items, cut: true) }
        Button(L("files.actions.copy"), systemImage: "doc.on.doc") { model.copy(items, cut: false) }
        Button(L("files.actions.copyAsPath"), systemImage: "link") { model.copyPath(items, tab: tab) }
        if single, model.fileURL(entry) != nil {
            Button(L("files.actions.rename"), systemImage: "character.cursor.ibeam") { model.rename = RenameRequest(entry: entry, text: entry.name) }
        }
        Button(L("files.actions.share"), systemImage: "square.and.arrow.up") { model.share(items) }
        if isVirtual {
            Button(L("files.actions.copyToReceived"), systemImage: "square.and.arrow.down.on.square") { model.copyToDocuments(items) }
        }
        if items.allSatisfy(model.isDeletable) {
            Button(L("files.actions.delete"), systemImage: "trash", role: .destructive) { model.confirmDelete = items }
        }
        Divider()
        if !tab.selection.contains(entry.id) {
            Button(L("files.actions.select"), systemImage: "checkmark.circle") { tab.selection.insert(entry.id) }
        }
        Button(L("files.actions.properties"), systemImage: "info.circle") { model.properties = PropertiesTarget(entries: items, folder: nil) }
    }
}

struct BackgroundMenu: View {
    @Environment(AppModel.self) private var model
    let tab: ExplorerTab

    var body: some View {
        @Bindable var tab = tab
        Menu(L("files.actions.view")) {
            Picker(L("files.actions.layout"), selection: $tab.viewMode) {
                ForEach(ViewMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
        }
        Menu(L("files.actions.sortBy")) {
            ForEach(SortKey.allCases, id: \.self) { key in
                Button(key.title + (tab.sortKey == key ? (tab.ascending ? L("files.folder.sortAscendingSuffix") : L("files.folder.sortDescendingSuffix")) : "")) {
                    if tab.sortKey == key { tab.ascending.toggle() } else { tab.sortKey = key; tab.ascending = true }
                    tab.recompute(showHidden: model.showHidden, showInaccessible: model.showInaccessible)
                }
            }
        }
        Button(L("files.actions.refresh"), systemImage: "arrow.clockwise") { model.refresh(tab) }
        Divider()
        if model.canWrite(tab) {
            Button(L("files.actions.paste"), systemImage: "doc.on.clipboard") { model.paste(into: tab) }
            Menu(L("files.actions.new")) {
                Button(L("files.actions.newFolder"), systemImage: "folder.badge.plus") { model.newFolder(in: tab) }
                Button(L("files.actions.newTextDocument"), systemImage: "doc.text") { model.newTextDocument(in: tab) }
                Button(L("files.actions.importFiles"), systemImage: "square.and.arrow.down") { model.importFiles(into: tab) }
            }
        }
        Button(L("files.actions.selectAll"), systemImage: "checkmark.circle") { tab.selection = Set(tab.visible.map(\.id)) }
        Divider()
        Button(L("files.actions.properties"), systemImage: "info.circle") { model.properties = PropertiesTarget(entries: [], folder: tab.address) }
    }
}
