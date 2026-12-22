import Foundation
import UIKit
import ClipboardCore

/// Foreground-only pasteboard access. Never called from ControlAPI handlers.
enum PasteboardBridge {
    /// Reads every type of every pasteboard item. `com.tetherly.win.*` blobs become Windows entries after the native reps.
    @MainActor
    static func read() async -> [ClipItem] {
        let providers = UIPasteboard.general.itemProviders
        var items: [ClipItem] = []
        for provider in providers {
            var natives: [ClipRepresentation] = []
            var windows: [ClipRepresentation] = []
            var seen = Set<String>()
            var shareName: String?
            // all skips happen before loading, so a type that never delivers can't stall the read
            var wanted: [String] = []
            for type in provider.registeredTypeIdentifiers where seen.insert(type).inserted {
                // the share extension's hand-off stores a file's name next to it; use it, never send it
                if type == nameType { wanted.append(type); continue }
                // dyn.* are private; a file URL is a phone path that means nothing on Windows
                if type.hasPrefix("dyn.") || type == "public.file-url" { continue }
                // loading this promise type is known to hang forever (seen on macOS 12)
                if type == "com.apple.pasteboard.promised-suggested-file-name" { continue }
                // legacy pasteboard names ("Apple Web Archive pasteboard type") are not wire UTIs and
                // duplicate the standard types
                guard FileNames.isWireUTI(type) else { continue }
                wanted.append(type)
            }
            // load every type at once: each load is a round trip to the source app, so the total wait
            // becomes the longest one
            let loaded = await loadAll(provider, wanted)
            for (type, data) in zip(wanted, loaded) {
                guard let data else { continue }
                if type == nameType {
                    shareName = String(data: data, encoding: .utf8)
                    continue
                }
                if type.hasPrefix(UTI.windowsPrefix) {
                    if let rep = try? OpaqueBlob.representation(from: data) { windows.append(rep) }
                    continue
                }
                natives.append(ClipRepresentation(uti: type, data: data))
            }
            // only a provider with no text, URL, image or rich text rep is a file (a Files copy): naming
            // Safari or Notes copies would turn them into files on Windows
            let contentKinds: Set<ItemKind> = [.text, .url, .image, .html, .rtf]
            let hasContent = natives.contains { contentKinds.contains(ItemMapping.kind(of: $0)) }
            natives = FileNames.usefulNativeReps(natives)
            if let n = shareName, let name = FileNames.wireSafe(n), let i = natives.indices.first {
                natives[i].name = FileNames.withExtension(name, uti: natives[i].uti)
            } else if !hasContent, let name = FileNames.wireSafe(provider.suggestedName), let i = natives.indices.first {
                natives[i].name = FileNames.withExtension(name, uti: natives[i].uti)
            }
            let reps = natives + windows
            if !reps.isEmpty { items.append(ClipItem(reps)) }
        }
        return items
    }

    @MainActor
    static func write(_ items: [ClipItem]) {
        var providers: [NSItemProvider] = []
        for item in items {
            let provider = NSItemProvider()
            var seen = Set<String>()
            for rep in item.representations where seen.insert(rep.uti).inserted {
                let data = rep.isWindowsEntry ? OpaqueBlob.wrap(rep) : rep.data
                provider.registerDataRepresentation(forTypeIdentifier: rep.uti, visibility: .all) { completion in
                    completion(data, nil)
                    return nil
                }
                if let name = rep.name, provider.suggestedName == nil { provider.suggestedName = name }
            }
            if !seen.isEmpty { providers.append(provider) }
        }
        UIPasteboard.general.setItemProviders(providers, localOnly: true, expirationDate: nil)
    }

    /// Writes the bytes up front instead of promising them. iOS drops a promised write from an app
    /// in the background (an App Intent), since it can't call back into the app later.
    @MainActor
    static func writeNow(_ items: [ClipItem]) {
        var out: [[String: Any]] = []
        for item in items {
            var entry: [String: Any] = [:]
            for rep in item.representations where entry[rep.uti] == nil {
                entry[rep.uti] = rep.isWindowsEntry ? OpaqueBlob.wrap(rep) : rep.data
                if let name = rep.name, entry[nameType] == nil { entry[nameType] = Data(name.utf8) }
            }
            if !entry.isEmpty { out.append(entry) }
        }
        UIPasteboard.general.setItems(out, options: [.localOnly: true])
    }

    private static let nameType = "com.tetherly.file-name"

    private static func loadAll(_ provider: NSItemProvider, _ types: [String]) async -> [Data?] {
        if types.count < 2 { return await types.asyncMap { await load(provider, $0) } }
        return await withTaskGroup(of: (Int, Data?).self) { group in
            for (i, t) in types.enumerated() {
                group.addTask { (i, await load(provider, t)) }
            }
            var out = [Data?](repeating: nil, count: types.count)
            for await (i, d) in group { out[i] = d }
            return out
        }
    }

    private static func load(_ provider: NSItemProvider, _ type: String) async -> Data? {
        await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in
            _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in c.resume(returning: data) }
        }
    }
}

private extension Array {
    func asyncMap<T>(_ f: (Element) async -> T) async -> [T] {
        var out: [T] = []
        for e in self { out.append(await f(e)) }
        return out
    }
}
