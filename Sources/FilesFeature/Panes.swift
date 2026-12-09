import QuickLook
import SwiftUI
import TetherCore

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
                    placeholder(sel.count == 1 ? "Open this item to preview it." : "Select a file to preview.")
                }
            } else if sel.count == 1 {
                ScrollView { DetailsSummary(entry: sel[0], tab: tab).padding(14) }
            } else if sel.count > 1 {
                placeholder("\(sel.count) items selected")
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
            Button("Properties") { model.properties = PropertiesTarget(entries: [entry], folder: nil) }
                .font(Theme.small).buttonStyle(.bordered)
        }
    }

    private func basics(_ e: Entry) -> [Detail] {
        var r: [Detail] = []
        if let s = e.size { r.append(Detail("Size", ByteFormat.full(s))) }
        if let d = e.modified { r.append(Detail("Date modified", explorerDate(d))) }
        if let d = e.created { r.append(Detail("Date created", explorerDate(d))) }
        if let n = e.note { r.append(Detail("Status", n)) }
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
        return "\(target.entries.count) items"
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
                Picker("Page", selection: $page) {
                    ForEach(pages, id: \.self) { Text($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 14)
                ScrollView {
                    PropertyRows(rows: rows).padding(14).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .background(Theme.content)
            .navigationTitle("Properties")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("OK") { dismiss() } }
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

    private var rows: [Detail] {
        switch page {
        case "Details": return entry?.details ?? []
        case "Security": return fsSections.first { $0.0 == "Security" }?.1 ?? []
        default:
            var r: [Detail] = []
            if let fs = fsSections.first(where: { $0.0 == "General" }) {
                r = fs.1
            } else if let e = entry {
                r.append(Detail("Type", e.typeName))
                r.append(Detail("Location", model.book.text(tab.address)))
                if let s = e.size { r.append(Detail("Size", ByteFormat.full(s))) }
                if let d = e.created { r.append(Detail("Created", DateFormatter.longExplorer.string(from: d))) }
                if let d = e.modified { r.append(Detail("Modified", DateFormatter.longExplorer.string(from: d))) }
            } else if target.entries.count > 1 {
                let bytes = target.entries.compactMap(\.size).reduce(0, +)
                r.append(Detail("Contains", "\(target.entries.filter { !$0.isFolder }.count) files, \(target.entries.filter(\.isFolder).count) folders"))
                r.append(Detail("Size of files", ByteFormat.full(bytes)))
            } else if let a = target.folder {
                r.append(Detail("Type", "Virtual folder"))
                r.append(Detail("Location", model.book.text(a)))
                r.append(Detail("Items", ByteFormat.items(tab.visible.count)))
            }
            if let e = entry {
                if let d = e.denied { r.append(Detail("Access", d)) }
                if let n = e.note { r.append(Detail("Status", n)) }
            }
            if let totals { r.append(Detail("Contents", totals)) }
            return r
        }
    }

    private func load() async {
        guard let path else { return }
        let sections = await Task.detached { FileSystem.properties(path: path) }.value
        fsSections = sections
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
            totals = "Calculating..."
            let t = await Task.detached { FileSystem.folderTotals(URL(fileURLWithPath: path), cancelled: { Task.isCancelled }) }.value
            totals = "\(ByteFormat.full(t.bytes)), \(ByteFormat.short(t.onDisk)) on disk. \(ByteFormat.grouped(Int64(t.files))) files, \(ByteFormat.grouped(Int64(t.folders))) folders"
                + (t.errors > 0 ? ", \(t.errors) unreadable" : "")
        }
    }
}
