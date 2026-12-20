import Foundation

/// File names that are valid on the wire (no `/`, `\` or NUL, at most 255 UTF-8 bytes) and readable on Windows.
public enum FileNames {
    /// Nil when nothing is left.
    public static func wireSafe(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var out = ""
        for ch in raw {
            let bad = ch == "/" || ch == "\\" || ch.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
            out.append(bad ? "_" : ch)
        }
        out = out.trimmingCharacters(in: .whitespacesAndNewlines)
        while out.utf8.count > 255 { out.removeLast() }
        return out.isEmpty ? nil : out
    }

    /// Keeps only text, URL, image and rich text reps when the item has any (vendor extras are useless on Windows).
    public static func usefulNativeReps(_ reps: [ClipRepresentation]) -> [ClipRepresentation] {
        let content: Set<ItemKind> = [.text, .url, .image, .html, .rtf]
        let kept = reps.filter { content.contains(ItemMapping.kind(of: $0)) }
        return kept.isEmpty ? reps : kept
    }

    public static func isWireUTI(_ uti: String) -> Bool {
        let bytes = Array(uti.utf8)
        return !bytes.isEmpty && bytes.count <= Limits.maxUTI && bytes.allSatisfy { $0 >= 0x21 && $0 <= 0x7E }
    }

    /// Adds an extension matching the UTI when the name has none (so Windows opens the file with the right app).
    public static func withExtension(_ name: String, uti: String) -> String {
        if ItemMapping.fileExtension(name) != nil { return name }
        guard let ext = preferredExtension[uti] else { return name }
        let candidate = name + "." + ext
        return candidate.utf8.count <= 255 ? candidate : name
    }

    static let preferredExtension: [String: String] = [
        UTI.plainText: "txt", "public.plain-text": "txt", UTI.html: "html", UTI.rtf: "rtf", UTI.png: "png",
        UTI.jpeg: "jpg", "public.heic": "heic", "com.compuserve.gif": "gif", "com.adobe.pdf": "pdf",
        "public.zip-archive": "zip", "public.mpeg-4": "mp4", "com.apple.quicktime-movie": "mov",
    ]
}
