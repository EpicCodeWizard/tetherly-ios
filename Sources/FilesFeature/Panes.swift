import QuickLook
import SwiftUI
import TetherCore
import L10n

struct SidePane: View {
    @Environment(AppModel.self) private var model
    let tab: ExplorerTab
    let preview: Bool

    var body: some View {
        let sel = tab.selectedEntries
        Group {
            if preview {
                if sel.count == 1, let p = sel[0].filePath, sel[0].denied == nil {
                    QLPreview(url: URL(fileURLWithPath: p))
                } else {
                    placeholder(sel.count == 1 ? L("files.panes.openToPreview") : L("files.panes.selectToPreview"))
                }
            } else if sel.count == 1 {
                ScrollView { DetailsSummary(entry: sel[0], tab: tab).padding(14) }
            } else if sel.count > 1 {
                placeholder(L("files.panes.itemsSelected", ["count": String(sel.count)]))
            } else {
                VStack(spacing: 10) {
                    FileIcon(kind: addressIcon(tab.address, model: model), size: 72)
                    Text(model.book.title(tab.address)).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
                    Text(ByteFormat.items(tab.visible.count)).font(Theme.small).foregroundStyle(Theme.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxHeight: .infinity)
        .background(Theme.pane)
    }

    private func placeholder(_ text: String) -> some View {
        Text(text).font(Theme.small).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
            .padding().frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct DetailsSummary: View {
    @Environment(AppModel.self) private var model
    let entry: Entry
    let tab: ExplorerTab

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack { Spacer(); Thumbnail(entry: entry, size: 96); Spacer() }
            Text(entry.name).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
            Text(entry.typeName).font(Theme.small).foregroundStyle(Theme.secondary)
            if let d = entry.denied {
                Label(d, systemImage: "lock.fill").font(Theme.small).foregroundStyle(Theme.danger)
            }
            Rectangle().fill(Theme.divider).frame(height: 1)
            PropertyRows(rows: basics(entry) + entry.details)
            Button(L("files.actions.properties")) { model.properties = PropertiesTarget(entries: [entry], folder: nil) }
                .font(Theme.small).buttonStyle(.bordered)
        }
    }

    private func basics(_ e: Entry) -> [Detail] {
        var r: [Detail] = []
        if let s = e.size { r.append(Detail(L("files.props.size"), ByteFormat.full(s))) }
        if let d = e.modified { r.append(Detail(L("files.props.dateModified"), explorerDate(d))) }
        if let d = e.created { r.append(Detail(L("files.props.dateCreated"), explorerDate(d))) }
        if let n = e.note { r.append(Detail(L("files.props.status"), n)) }
        return r
    }
}

struct PropertyRows: View {
    let rows: [Detail]
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, r in
                VStack(alignment: .leading, spacing: 1) {
                    Text(r.label).font(Theme.caption).foregroundStyle(Theme.secondary)
                    Text(r.value.ifEmpty("-")).font(Theme.small).foregroundStyle(Theme.text).textSelection(.enabled)
                }
            }
        }
    }
}

struct QLPreview: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> QLPreviewController {
        let c = QLPreviewController()
        c.dataSource = context.coordinator
        return c
    }

    func updateUIViewController(_ c: QLPreviewController, context: Context) {
        if context.coordinator.url != url {
            context.coordinator.url = url
            c.reloadData()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}

struct PropertiesSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let target: PropertiesTarget
    let tab: ExplorerTab
    @State private var page = "General"
    @State private var fsSections: [(String, [Detail])] = []
    @State private var totals: String?

    private var entry: Entry? { target.entries.count == 1 ? target.entries[0] : nil }

    private var path: String? {
        if let e = entry { return model.fileURL(e)?.path }
        if let a = target.folder { return model.url(for: a)?.path }
        return nil
    }

    private var title: String {
        if let e = entry { return e.name }
        if let a = target.folder { return model.book.title(a) }
        return L("files.props.itemsCount", ["count": String(target.entries.count)])
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    if let e = entry { Thumbnail(entry: e, size: 40) }
                    else { FileIcon(kind: target.folder.map { addressIcon($0, model: model) } ?? .generic, size: 40) }
                    Text(title).font(.system(size: 15, weight: .semibold)).lineLimit(2)
                    Spacer()
                }
                .padding(14)
                Picker(L("files.props.page"), selection: $page) {
                    ForEach(pages, id: \.self) { Text(pageTitle($0)) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 14)
                ScrollView {
                    PropertyRows(rows: rows).padding(14).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .background(Theme.content)
            .navigationTitle(L("files.actions.properties"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(L("common.ok")) { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .task { await load() }
    }

    private var pages: [String] {
        var p = ["General"]
        if let e = entry, !e.details.isEmpty { p.append("Details") }
        if path != nil { p.append("Security") }
        return p
    }

    private func pageTitle(_ page: String) -> String {
        switch page {
        case "Details": return L("files.props.pageDetails")
        case "Security": return L("files.props.pageSecurity")
        default: return L("files.props.pageGeneral")
        }
    }

    private var rows: [Detail] {
        switch page {
        case "Details": return entry?.details ?? []
        case "Security": return fsSections.first { $0.0 == "Security" }?.1 ?? []
        default:
            var r: [Detail] = []
            if let fs = fsSections.first(where: { $0.0 == "General" }) {
                r = fs.1
            } else if let e = entry {
                r.append(Detail(L("files.props.type"), e.typeName))
                r.append(Detail(L("files.props.location"), model.book.text(tab.address)))
                if let s = e.size { r.append(Detail(L("files.props.size"), ByteFormat.full(s))) }
                if let d = e.created { r.append(Detail(L("files.props.created"), DateFormatter.longExplorer.string(from: d))) }
                if let d = e.modified { r.append(Detail(L("files.props.modified"), DateFormatter.longExplorer.string(from: d))) }
            } else if target.entries.count > 1 {
                let bytes = target.entries.compactMap(\.size).reduce(0, +)
                r.append(Detail(L("files.props.contains"), L("files.props.filesFolders", ["files": String(target.entries.filter { !$0.isFolder }.count), "folders": String(target.entries.filter(\.isFolder).count)])))
                r.append(Detail(L("files.props.sizeOfFiles"), ByteFormat.full(bytes)))
            } else if let a = target.folder {
                r.append(Detail(L("files.props.type"), L("files.props.virtualFolder")))
                r.append(Detail(L("files.props.location"), model.book.text(a)))
                r.append(Detail(L("files.props.items"), ByteFormat.items(tab.visible.count)))
            }
            if let e = entry {
                if let d = e.denied { r.append(Detail(L("files.props.access"), d)) }
                if let n = e.note { r.append(Detail(L("files.props.status"), n)) }
            }
            if let totals { r.append(Detail(L("files.props.contents"), totals)) }
            return r
        }
    }

    private func load() async {
        guard let path else { return }
        let sections = await Task.detached { FileSystem.properties(path: path) }.value
        fsSections = sections
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
            totals = L("files.props.calculating")
            let t = await Task.detached { FileSystem.folderTotals(URL(fileURLWithPath: path), cancelled: { Task.isCancelled }) }.value
            totals = L("files.props.totals", ["bytes": ByteFormat.full(t.bytes), "onDisk": ByteFormat.short(t.onDisk), "files": ByteFormat.grouped(Int64(t.files)), "folders": ByteFormat.grouped(Int64(t.folders))])
                + (t.errors > 0 ? L("files.props.totalsUnreadable", ["count": String(t.errors)]) : "")
        }
    }
}
