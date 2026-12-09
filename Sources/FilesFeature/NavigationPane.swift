import SwiftUI
import TetherCore

struct NavigationPane: View {
    @Environment(AppModel.self) private var model
    let compact: Bool
    @State private var expanded: Set<String> = ["quick", "device", "locations"]

    var body: some View {
        let tab = model.active
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                row("home", "Home", .home, address: .home, tab: tab)
                row("gallery", "Gallery", .gallery, address: .gallery, tab: tab)
                divider
                header("quick", "Quick access", symbol: "star.fill")
                if expanded.contains("quick") {
                    ForEach(Array(model.pins.items.enumerated()), id: \.offset) { _, a in
                        row("pin", model.book.title(a), addressIcon(a, model: model), address: a, tab: tab, indent: 1, pinned: true)
                            .contextMenu {
                                Button("Open in new tab", systemImage: "plus.square.on.square") { model.newTab(a) }
                                Button("Unpin from Quick access", systemImage: "pin.slash") { model.togglePin(a) }
                            }
                    }
                }
                divider
                expandableRow("device", "This iPhone", .device, address: .device, tab: tab)
                if expanded.contains("device") {
                    ForEach(deviceChildren, id: \.0) { title, a in
                        row("d", title, iconFor(a), address: a, tab: tab, indent: 1)
                    }
                }
            }
            .padding(.vertical, 6)
        }
        .background(Theme.pane)
    }

    private func iconFor(_ a: Address) -> IconKind {
        switch a {
        case .libraries: return .libraries
        case .locations: return .drive
        case .app(.bundle, let c) where c.isEmpty: return .executable
        default: return .folder
        }
    }

    private var deviceChildren: [(String, Address)] {
        [("Tether-Libraries", .libraries), ("Tether-Locations", .locations), ("Tether Files", .app(.container, [])), ("Documents", .app(.container, ["Documents"])),
         ("App bundle", .app(.bundle, [])), ("System", .path("/System")),
         ("System Library", .path("/System/Library")), ("usr", .path("/usr")), ("Library", .path("/Library")),
         ("private/var", .path("/private/var"))]
    }

    private var divider: some View {
        Rectangle().fill(Theme.divider).frame(height: 1).padding(.vertical, 6).padding(.horizontal, 10)
    }

    private func header(_ key: String, _ title: String, symbol: String) -> some View {
        Button { toggle(key) } label: {
            HStack(spacing: 6) {
                Image(systemName: expanded.contains(key) ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.secondary).frame(width: 14)
                Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(Theme.accent).frame(width: 18)
                Text(title).font(Theme.body).foregroundStyle(Theme.text)
                Spacer()
            }
            .padding(.leading, 6)
            .frame(height: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func expandableRow(_ key: String, _ title: String, _ icon: IconKind, address: Address, tab: ExplorerTab) -> some View {
        HStack(spacing: 0) {
            Button { toggle(key) } label: {
                Image(systemName: expanded.contains(key) ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.secondary)
                    .frame(width: 20, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            row(key, title, icon, address: address, tab: tab, indent: 0, leading: 0)
        }
    }

    private func row(_ key: String, _ title: String, _ icon: IconKind, address: Address, tab: ExplorerTab,
                     indent: Int = 0, leading: CGFloat = 20, pinned: Bool = false, dim: Bool = false) -> some View {
        let selected = tab.address == address
        return Button {
            model.navigate(tab, to: address)
            if compact { withAnimation(.easeOut(duration: 0.18)) { model.navPaneOpen = false } }
        } label: {
            HStack(spacing: 8) {
                FileIcon(kind: icon, size: 16, denied: dim)
                Text(title).font(Theme.body).foregroundStyle(Theme.text).lineLimit(1)
                Spacer(minLength: 0)
                if pinned {
                    Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(Theme.secondary)
                }
            }
            .padding(.leading, leading + CGFloat(indent) * 16 + 6)
            .padding(.trailing, 8)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 4).fill(selected ? Theme.selection : Color.clear)
                    .overlay(alignment: .leading) {
                        if selected { Capsule().fill(Theme.accent).frame(width: 3, height: 16).padding(.leading, 1) }
                    }
                    .padding(.horizontal, 4)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func toggle(_ key: String) {
        if expanded.contains(key) { expanded.remove(key) } else { expanded.insert(key) }
    }
}
