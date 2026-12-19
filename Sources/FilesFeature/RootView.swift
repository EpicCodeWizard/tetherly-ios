import QuickLook
import SwiftUI
import TetherCore
import L10n

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var didSetPane = false

    var body: some View {
        // the first frame is always the loading view, never black
        ZStack {
            if model.showOnboarding {
                OnboardingView().environment(model)
            } else if !model.ready {
                WarmingView(phase: model.loadingPhase, canProceed: model.canProceed) { model.proceed() }
            } else {
                browser
            }
        }
        .task { await model.bootstrap() }
        // PiP's source layer must be in the visible hierarchy; this small is enough
        .overlay(alignment: .bottomTrailing) {
            KeepAliveHost().frame(width: 2, height: 2).allowsHitTesting(false)
        }
    }

    private var browser: some View {
        @Bindable var model = model
        return GeometryReader { geo in
            let compact = geo.size.width < 640
            let tab = model.active
            VStack(spacing: 0) {
                TabStrip()
                NavRow(tab: tab, compact: compact)
                CommandBar(tab: tab, compact: compact)
                Rectangle().fill(Theme.divider).frame(height: 1)
                if model.incrementalProbing { UpdatingStrip() }
                HStack(spacing: 0) {
                    if model.navPaneOpen && !compact {
                        NavigationPane(compact: false)
                            .frame(width: min(240, geo.size.width * 0.3))
                        Rectangle().fill(Theme.divider).frame(width: 1)
                    }
                    FolderView(tab: tab, compact: compact)
                        .id(tab.id)
                    if !compact && (model.showDetailsPane || model.showPreviewPane) {
                        Rectangle().fill(Theme.divider).frame(width: 1)
                        SidePane(tab: tab, preview: model.showPreviewPane && !model.showDetailsPane)
                            .frame(width: min(300, geo.size.width * 0.32))
                    }
                }
                Rectangle().fill(Theme.divider).frame(height: 1)
                StatusBar(tab: tab, compact: compact)
            }
            .background(Theme.mica.ignoresSafeArea())
            .overlay {
                if compact && model.navPaneOpen {
                    ZStack(alignment: .leading) {
                        Color.black.opacity(0.28).ignoresSafeArea()
                            .onTapGesture { withAnimation(.easeOut(duration: 0.18)) { model.navPaneOpen = false } }
                        NavigationPane(compact: true)
                            .frame(width: min(300, geo.size.width * 0.82))
                            .background(Theme.pane.ignoresSafeArea())
                            .shadow(color: .black.opacity(0.25), radius: 12)
                            .transition(.move(edge: .leading))
                    }
                }
            }
            .onAppear {
                if !didSetPane {
                    didSetPane = true
                    model.navPaneOpen = !compact
                }
            }
        }
        .tint(Theme.accent)
        .quickLookPreview($model.quickLook, in: model.quickLookItems)
        .sheet(item: $model.properties) { target in
            PropertiesSheet(target: target, tab: model.active)
        }
        .sheet(isPresented: $model.speedTestOpen) { SpeedTestSheet() }
        .alert(model.alert?.title ?? "", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            Button(L("common.ok"), role: .cancel) { model.alert = nil }
        } message: {
            Text(model.alert?.message ?? "")
        }
        .alert(L("files.actions.rename"), isPresented: Binding(get: { model.rename != nil }, set: { if !$0 { model.rename = nil } })) {
            TextField(L("files.root.renameName"), text: Binding(get: { model.rename?.text ?? "" }, set: { model.rename?.text = $0 }))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button(L("files.actions.rename")) {
                if let r = model.rename { model.commitRename(r, in: model.active) }
                model.rename = nil
            }
            Button(L("common.cancel"), role: .cancel) { model.rename = nil }
        }
        .alert(deleteTitle, isPresented: Binding(get: { model.confirmDelete != nil }, set: { if !$0 { model.confirmDelete = nil } })) {
            Button(L("files.actions.delete"), role: .destructive) {
                if let items = model.confirmDelete { model.delete(items) }
                model.confirmDelete = nil
            }
            Button(L("common.cancel"), role: .cancel) { model.confirmDelete = nil }
        } message: {
            Text(L("files.root.deleteMessage"))
        }
    }

    private var deleteTitle: String {
        guard let items = model.confirmDelete else { return "" }
        return items.count == 1 ? L("files.root.deleteOne", ["name": items[0].name]) : L("files.root.deleteMany", ["count": String(items.count)])
    }
}

/// Animated with TimelineView(.animation): ProgressView's indeterminate style renders frozen
/// in this build.
struct WarmingView: View {
    let phase: String
    var canProceed: Bool = false
    var onProceed: () -> Void = {}
    var body: some View {
        ZStack {
            Theme.content.ignoresSafeArea()
            VStack(spacing: 18) {
                FileIcon(kind: .home, size: 72)
                Text(L("files.root.appName")).font(.system(size: 22, weight: .semibold)).foregroundStyle(Theme.text)
                TimelineView(.animation) { timeline in
                    let t = timeline.date.timeIntervalSinceReferenceDate
                    VStack(spacing: 18) {
                        movingBar(t)
                        let dots = Int(t / 0.4) % 3 + 1
                        HStack(spacing: 1) {
                            Text(phase).font(Theme.small).foregroundStyle(Theme.secondary)
                            ForEach(0..<3, id: \.self) { i in
                                Text(".").font(Theme.small).foregroundStyle(Theme.secondary).opacity(i < dots ? 1 : 0)
                            }
                        }
                    }
                }
                if canProceed {
                    Button(action: onProceed) {
                        Text(L("files.root.proceed")).font(Theme.small.weight(.semibold))
                            .padding(.horizontal, 22).padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                    .padding(.top, 6)
                }
            }
            .padding(24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func movingBar(_ t: Double) -> some View {
        let width: CGFloat = 220
        let barWidth: CGFloat = 80
        let phase = (sin(t * 2.2) + 1) / 2
        let x = (width - barWidth) * phase
        return ZStack(alignment: .leading) {
            Capsule().fill(Theme.accent.opacity(0.18))
            Capsule().fill(Theme.accent).frame(width: barWidth).offset(x: x)
        }
        .frame(width: width, height: 4)
    }
}

struct UpdatingStrip: View {
    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            GeometryReader { geo in
                let w = geo.size.width
                let seg = max(60, w * 0.3)
                let x = (w - seg) * ((sin(t * 2.2) + 1) / 2)
                Capsule().fill(Theme.accent).frame(width: seg).offset(x: x)
            }
            .frame(height: 2)
            .background(Theme.accent.opacity(0.15))
        }
        .frame(height: 2)
    }
}


struct TabStrip: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(model.tabs) { tab in
                        TabButton(tab: tab, active: tab.id == model.activeID)
                    }
                    Button { model.newTab() } label: {
                        Image(systemName: "plus").font(.system(size: 13))
                            .foregroundStyle(Theme.text)
                            .frame(width: 32, height: 30)
                    }
                    .buttonStyle(ToolButtonStyle())
                    .accessibilityLabel(L("files.root.newTab"))
                    .keyboardShortcut("t", modifiers: .command)
                }
                .padding(.horizontal, 8)
                .padding(.top, 4)
            }
        }
        .frame(height: 38)
        .background(Theme.mica)
    }
}

struct TabButton: View {
    @Environment(AppModel.self) private var model
    let tab: ExplorerTab
    let active: Bool

    var body: some View {
        HStack(spacing: 6) {
            FileIcon(kind: addressIcon(tab.address, model: model), size: 16)
            Text(model.book.title(tab.address))
                .font(Theme.small)
                .lineLimit(1)
                .foregroundStyle(Theme.text)
                .frame(maxWidth: 150, alignment: .leading)
            if model.tabs.count > 1 {
                Button { model.closeTab(tab) } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.secondary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("files.root.closeTab"))
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(height: 34)
        .background(UnevenRoundedRectangle(topLeadingRadius: 7, topTrailingRadius: 7).fill(active ? Theme.layer : Color.clear))
        .contentShape(Rectangle())
        .onTapGesture { model.activeID = tab.id }
        .contextMenu {
            Button(L("files.root.newTab"), systemImage: "plus") { model.newTab() }
            Button(L("files.root.duplicateTab"), systemImage: "plus.square.on.square") { model.newTab(tab.address) }
            if model.tabs.count > 1 {
                Button(L("files.root.closeTab"), systemImage: "xmark") { model.closeTab(tab) }
                Button(L("files.root.closeOtherTabs"), systemImage: "xmark.square") {
                    for t in model.tabs where t.id != tab.id { model.closeTab(t) }
                }
            }
        }
    }
}

@MainActor
func addressIcon(_ a: Address, model: AppModel) -> IconKind {
    switch a {
    case .home: return .home
    case .gallery: return .gallery
    case .device: return .device
    case .locations: return .drive
    case .library(let id, let comps):
        if id == Address.librariesID { return .libraries }
        return comps.isEmpty ? (model.provider(id)?.icon ?? .folder) : .folder
    case .app(_, let c) where c.isEmpty: return .drive
    case .bookmark(_, let c) where c.isEmpty: return .drive
    default: return .folder
    }
}


struct NavRow: View {
    @Environment(AppModel.self) private var model
    let tab: ExplorerTab
    let compact: Bool
    @State private var searching = false

    var body: some View {
        HStack(spacing: 2) {
            if compact {
                navButton("sidebar.left", L("files.root.navigationPane")) {
                    withAnimation(.easeOut(duration: 0.18)) { model.navPaneOpen.toggle() }
                }
            }
            navButton("arrow.left", L("common.back"), disabled: tab.back.isEmpty) { model.goBack(tab) }
                .keyboardShortcut("[", modifiers: .command)
            navButton("arrow.right", L("files.root.forward"), disabled: tab.forward.isEmpty) { model.goForward(tab) }
                .keyboardShortcut("]", modifiers: .command)
            navButton("arrow.up", L("files.root.up"), disabled: tab.address.parent == nil) { model.goUp(tab) }
            if !compact {
                navButton("arrow.clockwise", L("files.actions.refresh")) { model.refresh(tab) }
                    .keyboardShortcut("r", modifiers: .command)
            }
            if compact && searching {
                SearchBox(tab: tab, autofocus: true)
                Button(L("common.cancel")) {
                    tab.filter = ""
                    tab.searchResults = nil
                    tab.recompute(showHidden: model.showHidden, showInaccessible: model.showInaccessible)
                    searching = false
                }
                .font(Theme.small)
                .padding(.horizontal, 4)
            } else {
                AddressBar(tab: tab, showRefresh: compact)
                if compact {
                    navButton("magnifyingglass", L("files.root.search")) { searching = true }
                } else {
                    SearchBox(tab: tab, autofocus: false)
                        .frame(width: 220)
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(Theme.layer)
    }

    private func navButton(_ symbol: String, _ label: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .foregroundStyle(disabled ? Theme.denied : Theme.text)
        }
        .buttonStyle(ToolButtonStyle())
        .disabled(disabled)
        .accessibilityLabel(label)
    }
}

struct AddressBar: View {
    @Environment(AppModel.self) private var model
    let tab: ExplorerTab
    var showRefresh = false
    @State private var editing = false
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 4) {
            if editing {
                TextField(L("files.root.address"), text: $text)
                    .font(Theme.body)
                    .focused($focused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .onSubmit(go)
                    .onChange(of: focused) { _, f in if !f { editing = false } }
                    .padding(.leading, 8)
            } else {
                FileIcon(kind: addressIcon(tab.address, model: model), size: 16)
                    .padding(.leading, 8)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        let crumbs = model.book.crumbs(tab.address)
                        ForEach(Array(crumbs.enumerated()), id: \.offset) { i, c in
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Theme.secondary)
                                .padding(.horizontal, 3)
                            Button { model.navigate(tab, to: c.address) } label: {
                                Text(c.title)
                                    .font(Theme.body)
                                    .foregroundStyle(Theme.text)
                                    .lineLimit(1)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 4)
                            }
                            .buttonStyle(.plain)
                            .id(i)
                        }
                    }
                }
                .defaultScrollAnchor(.trailing)
                Color.clear
                    .frame(minWidth: 24, maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: startEditing)
            }
            if showRefresh && !editing {
                Button { model.refresh(tab) } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 12)).foregroundStyle(Theme.secondary)
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("files.actions.refresh"))
            }
        }
        .frame(height: 32)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 4).fill(Theme.field))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(editing ? Theme.accent : Theme.fieldBorder, lineWidth: editing ? 1.5 : 1))
        .contextMenu {
            Button(L("files.root.editAddress"), systemImage: "pencil") { startEditing() }
            Button(L("files.root.copyAddressAsText"), systemImage: "doc.on.doc") { UIPasteboard.general.string = model.book.text(tab.address) }
        }
    }

    private func startEditing() {
        text = model.book.text(tab.address)
        editing = true
        focused = true
    }

    private func go() {
        editing = false
        guard let a = model.book.parse(text) else {
            model.alert = AlertInfo(title: L("files.root.addressNotFound.title", ["text": text]), message: L("files.root.addressNotFound.message"))
            return
        }
        model.navigate(tab, to: a)
    }
}

struct SearchBox: View {
    @Environment(AppModel.self) private var model
    let tab: ExplorerTab
    let autofocus: Bool
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var tab = tab
        HStack(spacing: 4) {
            TextField(L("files.root.searchIn", ["place": model.book.title(tab.address)]), text: $tab.filter)
                .font(Theme.body)
                .focused($focused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit(deepSearch)
                .onChange(of: tab.filter) { _, _ in
                    tab.searchTask?.cancel()
                    tab.searchResults = nil
                    tab.searching = false
                    tab.recompute(showHidden: model.showHidden, showInaccessible: model.showInaccessible)
                }
            if tab.searching {
                ProgressView().controlSize(.mini)
            }
            Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(Theme.secondary)
        }
        .padding(.horizontal, 8)
        .frame(height: 32)
        .background(RoundedRectangle(cornerRadius: 4).fill(Theme.field))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(focused ? Theme.accent : Theme.fieldBorder, lineWidth: focused ? 1.5 : 1))
        .onAppear { if autofocus { focused = true } }
    }

    private func deepSearch() {
        let q = tab.filter.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, let url = model.url(for: tab.address) else { return }
        let address = tab.address
        tab.searching = true
        tab.searchTask?.cancel()
        let t = tab
        let store = model.access
        let granted = model.grantedRoots()
        tab.searchTask = Task {
            let results = await Task.detached {
                FileSystem.search(in: url, query: q, store: store, grantedRoots: granted, child: { rel in
                    rel.split(separator: "/").reduce(address) { $0.appending(String($1)) ?? $0 }
                }, cancelled: { Task.isCancelled })
            }.value
            guard !Task.isCancelled else { return }
            t.searchResults = results
            t.searching = false
            t.recompute(showHidden: model.showHidden, showInaccessible: model.showInaccessible)
        }
    }
}


struct CommandBar: View {
    @Environment(AppModel.self) private var model
    let tab: ExplorerTab
    let compact: Bool

    var body: some View {
        @Bindable var tab = tab
        let sel = tab.selectedEntries
        let writable = model.canWrite(tab)
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    Menu {
                        Button(L("files.actions.newFolder"), systemImage: "folder.badge.plus") { model.newFolder(in: tab) }
                        Button(L("files.actions.newTextDocument"), systemImage: "doc.text") { model.newTextDocument(in: tab) }
                        Divider()
                        Button(L("files.actions.importFiles"), systemImage: "square.and.arrow.down") { model.importFiles(into: tab) }
                        Button(L("files.actions.addLocation"), systemImage: "externaldrive.badge.plus") { model.addLocation() }
                    } label: {
                        labeled("plus.circle.fill", L("files.actions.new"), tint: Theme.accent)
                    }
                    .disabled(!writable)
                    separator
                    icon("scissors", L("files.actions.cut"), sel.isEmpty) { model.copy(sel, cut: true) }
                    icon("doc.on.doc", L("files.actions.copy"), sel.isEmpty) { model.copy(sel, cut: false) }
                    icon("doc.on.clipboard", L("files.actions.paste"), !writable) { model.paste(into: tab) }
                    icon("character.cursor.ibeam", L("files.actions.rename"), !(sel.count == 1 && model.fileURL(sel[0]) != nil)) {
                        model.rename = RenameRequest(entry: sel[0], text: sel[0].name)
                    }
                    icon("square.and.arrow.up", L("files.actions.share"), sel.isEmpty) { model.share(sel) }
                    icon("trash", L("files.actions.delete"), sel.isEmpty || !sel.allSatisfy(model.isDeletable)) { model.confirmDelete = sel }
                    separator
                    Menu {
                        Picker(L("files.actions.sortBy"), selection: $tab.sortKey) {
                            ForEach(SortKey.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        Divider()
                        Picker(L("files.root.order"), selection: $tab.ascending) {
                            Text(L("files.root.ascending")).tag(true)
                            Text(L("files.root.descending")).tag(false)
                        }
                    } label: {
                        labeled("arrow.up.arrow.down", compact ? nil : L("files.root.sort"))
                    }
                    .onChange(of: tab.sortKey) { _, _ in tab.recompute(showHidden: model.showHidden, showInaccessible: model.showInaccessible) }
                    .onChange(of: tab.ascending) { _, _ in tab.recompute(showHidden: model.showHidden, showInaccessible: model.showInaccessible) }
                    ViewMenu(tab: tab, compact: compact)
                    separator
                    MoreMenu(tab: tab)
                }
                .padding(.horizontal, 6)
            }
            if !compact {
                Button { model.showDetailsPane.toggle() } label: {
                    labeled("sidebar.right", L("files.root.details"))
                }
                .buttonStyle(ToolButtonStyle(active: model.showDetailsPane))
                .padding(.trailing, 6)
            }
        }
        .frame(height: 42)
        .background(Theme.layer)
    }

    private var separator: some View {
        Rectangle().fill(Theme.divider).frame(width: 1, height: 22).padding(.horizontal, 4)
    }

    private func labeled(_ symbol: String, _ title: String?, tint: Color = Theme.text) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 15)).foregroundStyle(tint)
            if let title {
                Text(title).font(Theme.body).foregroundStyle(Theme.text)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.secondary)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 32)
        .contentShape(Rectangle())
    }

    private func icon(_ symbol: String, _ label: String, _ disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15))
                .foregroundStyle(disabled ? Theme.denied : Theme.text)
        }
        .buttonStyle(ToolButtonStyle())
        .disabled(disabled)
        .accessibilityLabel(label)
    }
}

struct ViewMenu: View {
    @Environment(AppModel.self) private var model
    let tab: ExplorerTab
    let compact: Bool

    var body: some View {
        @Bindable var model = model
        @Bindable var tab = tab
        Menu {
            Picker(L("files.actions.layout"), selection: $tab.viewMode) {
                ForEach(ViewMode.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) }
            }
            Divider()
            Menu(L("files.root.show")) {
                Toggle(L("files.root.navigationPane"), isOn: $model.navPaneOpen)
                Toggle(L("files.root.detailsPane"), isOn: $model.showDetailsPane)
                Toggle(L("files.root.previewPane"), isOn: $model.showPreviewPane)
                Toggle(L("files.root.itemCheckBoxes"), isOn: $model.showCheckboxes)
                Toggle(L("files.root.hiddenItems"), isOn: $model.showHidden)
                Toggle(L("files.root.inaccessibleItems"), isOn: $model.showInaccessible)
            }
            Toggle(L("files.root.singleTapOpens"), isOn: $model.singleTapOpens)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: tab.viewMode.symbol).font(.system(size: 15)).foregroundStyle(Theme.text)
                if !compact {
                    Text(L("files.actions.view")).font(Theme.body).foregroundStyle(Theme.text)
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.secondary)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 32)
        }
    }
}

struct MoreMenu: View {
    @Environment(AppModel.self) private var model
    let tab: ExplorerTab

    var body: some View {
        let sel = tab.selectedEntries
        Menu {
            Button(L("files.actions.selectAll"), systemImage: "checkmark.circle") { tab.selection = Set(tab.visible.map(\.id)) }
            Button(L("files.root.selectNone"), systemImage: "circle") { tab.selection.removeAll() }
            Button(L("files.root.invertSelection"), systemImage: "circle.lefthalf.filled") {
                tab.selection = Set(tab.visible.map(\.id)).subtracting(tab.selection)
            }
            Divider()
            if tab.address.parent != nil || tab.address == .device {
                Button(model.pins.contains(tab.address) ? L("files.actions.unpinFromQuickAccess") : L("files.actions.pinToQuickAccess"), systemImage: "pin") {
                    model.togglePin(tab.address)
                }
            }
            Button(L("files.root.copyPath"), systemImage: "link") {
                if sel.isEmpty { UIPasteboard.general.string = model.book.text(tab.address) } else { model.copyPath(sel, tab: tab) }
            }
            if sel.contains(where: { if case .virtual = $0.target { return true }; return false }) {
                Button(L("files.actions.copyToReceived"), systemImage: "square.and.arrow.down.on.square") { model.copyToDocuments(sel) }
            }
            Button(L("files.actions.openInNewTab"), systemImage: "plus.square.on.square") { model.newTab(tab.address) }
            Divider()
            Button(L("files.actions.addLocation"), systemImage: "externaldrive.badge.plus") { model.addLocation() }
            Divider()
            Button(L("files.root.rescanAccess"), systemImage: "arrow.triangle.2.circlepath") { model.runIncrementalProbe() }
            Button(L("files.root.fullRescanAccess"), systemImage: "arrow.clockwise.circle") { model.fullRescan() }
            Button(L("files.root.wirelessSpeedTest"), systemImage: "wifi") { model.speedTestOpen = true }
            DriveServerMenu()
            Divider()
            Button(L("files.actions.properties"), systemImage: "info.circle") {
                model.properties = PropertiesTarget(entries: sel, folder: sel.isEmpty ? tab.address : nil)
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 15)).foregroundStyle(Theme.text)
                .frame(width: 32, height: 32)
        }
        .accessibilityLabel(L("files.root.seeMore"))
    }
}

/// Read settings apply to the next request; socket buffers after Files restarts.
struct DriveServerMenu: View {
    @AppStorage("tetherfsReadAdvise") private var advise = true
    @AppStorage("tetherfsNoCache") private var noCache = false
    @State private var bufferKB = UserDefaults.standard.object(forKey: "tetherfsSocketBufferKB") as? Int ?? -1

    var body: some View {
        Menu {
            Toggle(L("files.root.driveServer.readAhead"), isOn: $advise)
            Toggle(L("files.root.driveServer.bypassCache"), isOn: $noCache)
            Picker(L("files.root.driveServer.socketBuffers"), selection: $bufferKB) {
                Text(L("files.root.driveServer.bufferDefault")).tag(-1)
                Text(L("files.root.driveServer.bufferAutomatic")).tag(0)
                Text(L("files.root.driveServer.buffer2MB")).tag(2048)
                Text(L("files.root.driveServer.buffer3MB")).tag(3072)
                Text(L("files.root.driveServer.buffer6MB")).tag(6144)
            }
            .pickerStyle(.menu)
        } label: {
            Label(L("files.root.driveServer.title"), systemImage: "externaldrive.connected.to.line.below")
        }
        .onChange(of: advise) { TetherFSService.applyTuning() }
        .onChange(of: noCache) { TetherFSService.applyTuning() }
        .onChange(of: bufferKB) {
            if bufferKB < 0 { UserDefaults.standard.removeObject(forKey: "tetherfsSocketBufferKB") }
            else { UserDefaults.standard.set(bufferKB, forKey: "tetherfsSocketBufferKB") }
            TetherFSService.applyTuning()
        }
    }
}


struct StatusBar: View {
    @Environment(AppModel.self) private var model
    let tab: ExplorerTab
    let compact: Bool

    var body: some View {
        @Bindable var tab = tab
        HStack(spacing: 12) {
            Text(countText).font(Theme.caption).foregroundStyle(Theme.text)
            if !tab.selection.isEmpty {
                Text(selectionText).font(Theme.caption).foregroundStyle(Theme.text)
            }
            if let busy = model.busy {
                ProgressView().controlSize(.mini)
                Text(busy).font(Theme.caption).foregroundStyle(Theme.secondary).lineLimit(1)
            } else if tab.loading {
                ProgressView().controlSize(.mini)
            }
            if model.probe.running {
                ProgressView(value: min(1, model.probe.fraction)).progressViewStyle(.linear).frame(width: 84)
                Text(L("files.root.indexingStatus", ["percent": String(Int(min(1, model.probe.fraction) * 100)), "count": ByteFormat.grouped(Int64(model.probe.processed))])).font(Theme.caption).foregroundStyle(Theme.accent).lineLimit(1)
                Button(L("files.root.stopIndexing")) { model.cancelProbe() }.font(Theme.caption)
            }
            Spacer(minLength: 0)
            if model.clipboard != nil {
                Image(systemName: model.clipboard?.cut == true ? "scissors" : "doc.on.clipboard")
                    .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                    .accessibilityLabel(L("files.root.clipboardItems"))
            }
            Button { tab.viewMode = .details } label: {
                Image(systemName: "list.bullet.rectangle").font(.system(size: 12))
                    .foregroundStyle(tab.viewMode == .details ? Theme.accent : Theme.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("files.root.detailsView"))
            Button { tab.viewMode = .large } label: {
                Image(systemName: "square.grid.2x2").font(.system(size: 12))
                    .foregroundStyle(tab.viewMode == .large ? Theme.accent : Theme.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("files.root.largeIconsView"))
        }
        .padding(.horizontal, 12)
        .frame(height: 26)
        .background(Theme.layer)
    }

    private var countText: String {
        switch tab.address {
        case .home: return L("files.root.homeCount", ["pinned": String(model.pins.items.count), "recent": String(model.recents.items.count)])
        case .gallery: return L("files.nav.gallery")
        default: return ByteFormat.items(tab.visible.count)
        }
    }

    private var selectionText: String {
        let sel = tab.selectedEntries
        let bytes = sel.compactMap(\.size).reduce(0, +)
        let n = sel.count == 1 ? L("files.root.oneItemSelected") : L("files.panes.itemsSelected", ["count": String(sel.count)])
        return bytes > 0 && !sel.contains(where: \.isFolder) ? "\(n)  \(ByteFormat.short(bytes))" : n
    }

    private var scanText: String {
        guard let p = model.scan.progress else { return L("files.root.scanning") }
        return L("files.root.scanningProgress", ["files": ByteFormat.grouped(Int64(p.files)), "bytes": ByteFormat.short(p.bytes)])
    }
}
