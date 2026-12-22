import Foundation

public enum ItemKind: String, Sendable, Equatable {
    case text, url, html, rtf, image, file
}

public enum ItemMapping {
    static let mimeToUTI: [String: String] = [
        "text/plain": UTI.plainText,
        "text/html": UTI.html,
        "text/rtf": UTI.rtf,
        "application/rtf": UTI.rtf,
        "text/uri-list": UTI.url,
        "image/png": UTI.png,
        "image/jpeg": UTI.jpeg,
        "image/jpg": UTI.jpeg,
        "image/gif": "com.compuserve.gif",
        "image/heic": "public.heic",
        "image/heif": "public.heif",
        "image/tiff": "public.tiff",
        "image/bmp": "com.microsoft.bmp",
        "image/webp": "org.webmproject.webp",
        "image/svg+xml": "public.svg-image",
        "application/pdf": "com.adobe.pdf",
        "application/json": "public.json",
        "application/zip": "public.zip-archive",
        "text/csv": "public.comma-separated-values-text",
        "audio/mpeg": "public.mp3",
        "audio/mp4": "public.mpeg-4-audio",
        "video/mp4": "public.mpeg-4",
        "video/quicktime": "com.apple.quicktime-movie",
    ]

    static let extToUTI: [String: String] = [
        "txt": UTI.plainText, "text": UTI.plainText, "html": UTI.html, "htm": UTI.html, "rtf": UTI.rtf,
        "png": UTI.png, "jpg": UTI.jpeg, "jpeg": UTI.jpeg, "gif": "com.compuserve.gif", "heic": "public.heic",
        "heif": "public.heif", "tif": "public.tiff", "tiff": "public.tiff", "bmp": "com.microsoft.bmp",
        "webp": "org.webmproject.webp", "svg": "public.svg-image", "pdf": "com.adobe.pdf", "json": "public.json",
        "zip": "public.zip-archive", "csv": "public.comma-separated-values-text", "mp3": "public.mp3",
        "m4a": "public.mpeg-4-audio", "mp4": "public.mpeg-4", "mov": "com.apple.quicktime-movie",
        "docx": "org.openxmlformats.wordprocessingml.document",
        "xlsx": "org.openxmlformats.spreadsheetml.sheet",
        "pptx": "org.openxmlformats.presentationml.presentation",
    ]

    static let imageUTIs: Set<String> = [
        UTI.png, UTI.jpeg, "com.compuserve.gif", "public.heic", "public.heif", "public.tiff",
        "com.microsoft.bmp", "org.webmproject.webp", "public.image",
    ]

    /// UTI for a part from its Content-Type, then its file name extension. Falls back to `public.data`.
    public static func uti(contentType: String?, filename: String?) -> String {
        if let ct = contentType {
            let mime = HeaderParams.parse(ct).value.lowercased()
            if let u = mimeToUTI[mime] { return u }
        }
        if let ext = filename.flatMap(fileExtension), let u = extToUTI[ext] { return u }
        return UTI.data
    }

    public static func mime(forUTI uti: String) -> String {
        switch uti {
        case UTI.plainText: return "text/plain; charset=utf-8"
        case UTI.html: return "text/html; charset=utf-8"
        case UTI.url: return "text/plain; charset=utf-8"
        case UTI.rtf: return "text/rtf"
        default:
            if let m = mimeToUTI.first(where: { $0.value == uti && $0.key != "image/jpg" && $0.key != "application/rtf" })?.key {
                return m
            }
            return "application/octet-stream"
        }
    }

    static func fileExtension(_ name: String) -> String? {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
        let ext = name[name.index(after: dot)...].lowercased()
        return ext.isEmpty ? nil : ext
    }

    /// Any whitespace makes it text: the value must arrive byte for byte, as copied.
    public static func isSingleAbsoluteURL(_ text: String) -> Bool {
        let t = text
        guard !t.isEmpty, !t.contains(where: { $0.isWhitespace }) else { return false }
        guard let c = URLComponents(string: t), let scheme = c.scheme?.lowercased(), !scheme.isEmpty else { return false }
        if let host = c.host, !host.isEmpty { return true }
        return ["mailto", "tel", "sms", "facetime"].contains(scheme) && !c.path.isEmpty
    }

    public static func items(fromParts parts: [MultipartPart]) throws -> [ClipItem] {
        var items: [ClipItem] = []
        if let text = parts.first(where: { $0.name == "text" && $0.filename == nil }) {
            let data = try text.body.load()
            let string = String(decoding: data, as: UTF8.self)
            if !string.isEmpty {
                if isSingleAbsoluteURL(string) {
                    items.append(ClipItem([ClipRepresentation(uti: UTI.url, data: data)]))
                } else {
                    items.append(ClipItem([ClipRepresentation(uti: UTI.plainText, data: data)]))
                }
            }
        }
        for part in parts where part.name == "file" || (part.name == "text" && part.filename != nil) {
            let uti = uti(contentType: part.contentType, filename: part.filename)
            let data = try part.body.load()
            if data.isEmpty && part.filename == nil { continue }
            // images travel unnamed so they paste as pictures on Windows; camera photos keep their name
            // (the PC still makes the picture, and without a name it would arrive as image.jpg)
            let name: String?
            if isPhoto(uti) {
                name = FileNames.wireSafe(part.filename).map { FileNames.withExtension($0, uti: uti) }
            } else {
                name = isImage(uti) ? nil : FileNames.wireSafe(part.filename)
            }
            items.append(ClipItem([ClipRepresentation(uti: uti, name: name, data: data)]))
        }
        return items
    }

    /// One item handed over by Shortcuts (Set Clipboard's content). Text becomes text or a link like the
    /// upload's text field, images go unnamed, anything else is a file.
    public static func item(uti: String, filename: String?, data: Data) -> ClipItem? {
        if textUTIs.contains(uti) {
            guard !data.isEmpty else { return nil }
            let string = String(decoding: data, as: UTF8.self)
            let kind = isSingleAbsoluteURL(string) ? UTI.url : UTI.plainText
            return ClipItem([ClipRepresentation(uti: kind, data: data)])
        }
        if uti == UTI.url {
            guard !data.isEmpty else { return nil }
            return ClipItem([ClipRepresentation(uti: UTI.url, data: data)])
        }
        if data.isEmpty && filename == nil { return nil }
        let name: String?
        if isPhoto(uti) {
            name = FileNames.wireSafe(filename).map { FileNames.withExtension($0, uti: uti) }
        } else {
            name = isImage(uti) ? nil : FileNames.wireSafe(filename)
        }
        return ClipItem([ClipRepresentation(uti: uti, name: name, data: data)])
    }

    static let textUTIs: Set<String> = ["public.plain-text", "public.utf8-plain-text", "public.text"]

    static func isImage(_ uti: String) -> Bool { imageUTIs.contains(uti) }

    static func isPhoto(_ uti: String) -> Bool { uti == UTI.jpeg || uti == "public.heic" || uti == "public.heif" }

    public static func kind(of rep: ClipRepresentation) -> ItemKind {
        if rep.name != nil { return .file }
        if imageUTIs.contains(rep.uti) { return .image }
        switch rep.uti {
        case UTI.html: return .html
        case UTI.rtf: return .rtf
        case UTI.url: return .url
        case UTI.plainText, "public.plain-text", "public.text": return .text
        default: return .file
        }
    }

    /// Best native rep: file > image > html > rtf > url > text. Nil when the item has no native rep.
    public static func bestNative(_ item: ClipItem) -> ClipRepresentation? {
        let natives = item.representations.filter { !$0.isWindowsEntry }
        if let named = natives.first(where: { $0.name != nil }) { return named }
        let order: [ItemKind] = [.image, .html, .rtf, .url, .text]
        for k in order {
            if let rep = natives.first(where: { kind(of: $0) == k }) { return rep }
        }
        return natives.first
    }
}
