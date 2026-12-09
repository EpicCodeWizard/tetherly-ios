import Foundation

public enum IconKind: String, Codable, Sendable, Hashable {
    case folder, image, video, audio, pdf, text, code, archive, word, excel, powerpoint, font
    case executable, calendar, contact, web, data, system, disk, generic, link
    case device, drive, home, gallery, libraries
    case libraryPhotos, libraryMusic, libraryContacts, libraryCalendars, libraryReminders
    case libraryDiagnostics, libraryClipboard
}

public enum EntryTarget: Hashable, Sendable {
    case address(Address)
    case file(String)
    case virtual(String)
}

public struct Detail: Hashable, Sendable {
    public let label: String
    public let value: String
    public init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }
}

public enum CloudState: String, Hashable, Sendable {
    case local, downloaded, notDownloaded, downloading
}

public struct Entry: Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var isFolder: Bool
    public var size: Int64?
    public var modified: Date?
    public var created: Date?
    public var typeName: String
    public var icon: IconKind
    public var target: EntryTarget
    /// Dead end: blocked with no way down.
    public var denied: String?
    /// Not readable but still navigable; shown as a hint, not a block.
    public var restricted: String?
    public var note: String?
    public var group: String?
    public var isHidden: Bool
    /// Hidden by default; shown with "Show inaccessible items".
    public var inaccessible: Bool
    public var isSymlink: Bool
    public var cloud: CloudState?
    public var thumbnailKey: String?
    public var itemCount: Int?
    public var details: [Detail]

    public init(id: String, name: String, isFolder: Bool, size: Int64? = nil, modified: Date? = nil,
                created: Date? = nil, typeName: String? = nil, icon: IconKind? = nil,
                target: EntryTarget, denied: String? = nil, restricted: String? = nil, note: String? = nil, group: String? = nil,
                isHidden: Bool = false, inaccessible: Bool = false, isSymlink: Bool = false, cloud: CloudState? = nil,
                thumbnailKey: String? = nil, itemCount: Int? = nil, details: [Detail] = []) {
        let t = FileTypes.describe(name: name, isFolder: isFolder)
        self.id = id
        self.name = name
        self.isFolder = isFolder
        self.size = size
        self.modified = modified
        self.created = created
        self.typeName = typeName ?? t.name
        self.icon = icon ?? t.icon
        self.target = target
        self.denied = denied
        self.restricted = restricted
        self.note = note
        self.group = group
        self.isHidden = isHidden
        self.inaccessible = inaccessible
        self.isSymlink = isSymlink
        self.cloud = cloud
        self.thumbnailKey = thumbnailKey
        self.itemCount = itemCount
        self.details = details
    }

    public var filePath: String? {
        if case .file(let p) = target { return p }
        return nil
    }
}

public enum FileTypes {
    private static let table: [String: (String, IconKind)] = [
        "txt": ("Text document", .text), "log": ("Log file", .text), "md": ("Markdown file", .text),
        "rtf": ("Rich text document", .text), "csv": ("CSV file", .excel), "tsv": ("TSV file", .text),
        "pdf": ("PDF document", .pdf),
        "png": ("PNG file", .image), "jpg": ("JPG file", .image), "jpeg": ("JPEG file", .image),
        "heic": ("HEIC file", .image), "heif": ("HEIF file", .image), "gif": ("GIF file", .image),
        "bmp": ("BMP file", .image), "tif": ("TIF file", .image), "tiff": ("TIFF file", .image),
        "webp": ("WEBP file", .image), "svg": ("SVG document", .image), "ico": ("Icon", .image),
        "dng": ("DNG raw image", .image), "raw": ("Raw image", .image), "cr2": ("CR2 raw image", .image),
        "nef": ("NEF raw image", .image), "arw": ("ARW raw image", .image), "avif": ("AVIF file", .image),
        "mov": ("MOV file", .video), "mp4": ("MP4 file", .video), "m4v": ("M4V file", .video),
        "avi": ("AVI file", .video), "mkv": ("MKV file", .video), "webm": ("WEBM file", .video),
        "mp3": ("MP3 file", .audio), "m4a": ("M4A file", .audio), "aac": ("AAC file", .audio),
        "wav": ("WAV file", .audio), "aif": ("AIF file", .audio), "aiff": ("AIFF file", .audio),
        "caf": ("CAF audio file", .audio), "flac": ("FLAC file", .audio), "m4r": ("Ringtone", .audio),
        "zip": ("Compressed (zipped) folder", .archive), "gz": ("GZ archive", .archive),
        "tar": ("TAR archive", .archive), "7z": ("7Z archive", .archive), "rar": ("RAR archive", .archive),
        "aar": ("Apple archive", .archive), "xz": ("XZ archive", .archive),
        "doc": ("Microsoft Word 97-2003 document", .word), "docx": ("Microsoft Word document", .word),
        "pages": ("Pages document", .word),
        "xls": ("Microsoft Excel 97-2003 worksheet", .excel), "xlsx": ("Microsoft Excel worksheet", .excel),
        "numbers": ("Numbers spreadsheet", .excel),
        "ppt": ("Microsoft PowerPoint 97-2003 presentation", .powerpoint),
        "pptx": ("Microsoft PowerPoint presentation", .powerpoint), "key": ("Keynote presentation", .powerpoint),
        "ttf": ("TrueType font file", .font), "otf": ("OpenType font file", .font), "ttc": ("TrueType collection", .font),
        "swift": ("Swift source file", .code), "c": ("C source file", .code), "h": ("C header file", .code),
        "m": ("Objective-C source file", .code), "cpp": ("C++ source file", .code), "py": ("Python file", .code),
        "js": ("JavaScript file", .code), "ts": ("TypeScript file", .code), "sh": ("Shell script", .code),
        "css": ("CSS file", .code),
        "html": ("HTML document", .web), "htm": ("HTML document", .web), "url": ("Internet shortcut", .web),
        "webloc": ("Web location", .web),
        "json": ("JSON file", .data), "xml": ("XML document", .data), "plist": ("Property list", .data),
        "strings": ("Strings file", .data), "stringsdict": ("Strings dictionary", .data),
        "yml": ("YAML file", .data), "yaml": ("YAML file", .data), "db": ("Database file", .data),
        "sqlite": ("SQLite database", .data), "car": ("Asset catalog", .data), "nib": ("Interface file", .data),
        "dylib": ("Dynamic library", .system), "a": ("Static library", .system), "tbd": ("Text-based stub library", .system),
        "framework": ("Framework", .system), "bundle": ("Bundle", .system), "appex": ("App extension", .system),
        "mobileprovision": ("Provisioning profile", .system), "dat": ("DAT file", .data),
        "app": ("Application", .executable), "ipa": ("iOS app package", .archive),
        "ics": ("iCalendar file", .calendar), "vcf": ("vCard file", .contact),
        "dmg": ("Disk image", .disk), "iso": ("Disc image", .disk), "img": ("Disk image", .disk),
    ]

    public static func describe(name: String, isFolder: Bool) -> (name: String, icon: IconKind) {
        if isFolder { return ("File folder", .folder) }
        let ext = fileExtension(name)
        if ext.isEmpty { return ("File", .generic) }
        if let t = table[ext] { return t }
        return ("\(ext.uppercased()) file", .generic)
    }

    public static func fileExtension(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        let ext = name[name.index(after: dot)...]
        if ext.isEmpty || ext.contains(" ") || ext.count > 16 { return "" }
        return ext.lowercased()
    }
}
