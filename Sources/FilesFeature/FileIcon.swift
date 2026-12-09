import SwiftUI
import TetherCore

struct FileIcon: View {
    let kind: IconKind
    var size: CGFloat = 16
    var denied = false
    var restricted = false
    var link = false

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            switch kind {
            case .folder: FolderGlyph(size: size)
            case .device, .drive, .home, .gallery, .libraries, .libraryPhotos, .libraryMusic, .libraryContacts,
                 .libraryCalendars, .libraryReminders, .libraryDiagnostics, .libraryClipboard:
                PlaceGlyph(kind: kind, size: size)
            default: PageGlyph(kind: kind, size: size)
            }
            if denied {
                Image(systemName: "lock.fill")
                    .font(.system(size: max(7, size * 0.38), weight: .bold))
                    .foregroundStyle(.white)
                    .padding(max(1, size * 0.06))
                    .background(Circle().fill(Color(hex: 0x6B6B6B)))
                    .offset(x: -size * 0.04, y: size * 0.04)
            } else if restricted {
                // navigable but not readable: amber key, folder stays enabled
                Image(systemName: "key.fill")
                    .font(.system(size: max(6, size * 0.3), weight: .bold))
                    .foregroundStyle(Color(hex: 0xBE7A00))
                    .padding(max(1, size * 0.05))
                    .background(Circle().fill(.white.opacity(0.95)))
                    .offset(x: -size * 0.03, y: size * 0.04)
            } else if link {
                Image(systemName: "arrow.up.right")
                    .font(.system(size: max(6, size * 0.32), weight: .heavy))
                    .foregroundStyle(Color(hex: 0x005FB8))
                    .padding(max(1, size * 0.05))
                    .background(RoundedRectangle(cornerRadius: 2).fill(.white))
                    .overlay(RoundedRectangle(cornerRadius: 2).stroke(Color(hex: 0x9A9A9A), lineWidth: 0.5))
            }
        }
        .frame(width: size, height: size)
        .opacity(denied ? 0.75 : 1)
    }
}

private struct FolderBack: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let w = r.width, h = r.height
        let rad = w * 0.06
        p.move(to: CGPoint(x: r.minX + rad, y: r.minY + h * 0.14))
        p.addLine(to: CGPoint(x: r.minX + w * 0.36, y: r.minY + h * 0.14))
        p.addLine(to: CGPoint(x: r.minX + w * 0.46, y: r.minY + h * 0.24))
        p.addLine(to: CGPoint(x: r.maxX - rad, y: r.minY + h * 0.24))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY + h * 0.24 + rad), control: CGPoint(x: r.maxX, y: r.minY + h * 0.24))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY + h * 0.84))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + h * 0.84))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + h * 0.14 + rad))
        p.addQuadCurve(to: CGPoint(x: r.minX + rad, y: r.minY + h * 0.14), control: CGPoint(x: r.minX, y: r.minY + h * 0.14))
        p.closeSubpath()
        return p
    }
}

struct FolderGlyph: View {
    let size: CGFloat
    var body: some View {
        ZStack {
            FolderBack().fill(Color(hex: 0xE0A225))
            RoundedRectangle(cornerRadius: size * 0.07)
                .fill(LinearGradient(colors: [Color(hex: 0xFFE38A), Color(hex: 0xFFC83D)], startPoint: .top, endPoint: .bottom))
                .frame(width: size, height: size * 0.56)
                .offset(y: size * 0.12)
        }
        .frame(width: size, height: size)
    }
}

private struct PageShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let w = r.width, h = r.height
        p.move(to: CGPoint(x: r.minX + w * 0.16, y: r.minY + h * 0.04))
        p.addLine(to: CGPoint(x: r.minX + w * 0.62, y: r.minY + h * 0.04))
        p.addLine(to: CGPoint(x: r.minX + w * 0.84, y: r.minY + h * 0.26))
        p.addLine(to: CGPoint(x: r.minX + w * 0.84, y: r.minY + h * 0.96))
        p.addLine(to: CGPoint(x: r.minX + w * 0.16, y: r.minY + h * 0.96))
        p.closeSubpath()
        return p
    }
}

private struct FoldShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let w = r.width, h = r.height
        p.move(to: CGPoint(x: r.minX + w * 0.62, y: r.minY + h * 0.04))
        p.addLine(to: CGPoint(x: r.minX + w * 0.62, y: r.minY + h * 0.26))
        p.addLine(to: CGPoint(x: r.minX + w * 0.84, y: r.minY + h * 0.26))
        p.closeSubpath()
        return p
    }
}

struct PageGlyph: View {
    let kind: IconKind
    let size: CGFloat

    var body: some View {
        ZStack {
            PageShape().fill(Color.white)
            PageShape().stroke(Color(hex: 0x8A8A8A), lineWidth: max(0.5, size / 40))
            FoldShape().fill(Color(hex: 0xDADADA))
            FoldShape().stroke(Color(hex: 0x8A8A8A), lineWidth: max(0.5, size / 40))
            badge
        }
        .frame(width: size, height: size)
    }

    @ViewBuilder private var badge: some View {
        let style = IconStyle.of(kind)
        if let letter = style.letter {
            Text(letter)
                .font(.system(size: size * 0.34, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: size * 0.46, height: size * 0.42)
                .background(RoundedRectangle(cornerRadius: size * 0.06).fill(style.color))
                .offset(x: -size * 0.12, y: size * 0.18)
        } else if let symbol = style.symbol {
            if size >= 24 {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.3, weight: .semibold))
                    .foregroundStyle(style.color)
                    .offset(y: size * 0.14)
            } else {
                RoundedRectangle(cornerRadius: 1)
                    .fill(style.color)
                    .frame(width: size * 0.42, height: size * 0.26)
                    .offset(y: size * 0.2)
            }
        } else if kind == .text || kind == .generic {
            VStack(spacing: size * 0.08) {
                ForEach(0..<3, id: \.self) { _ in
                    Rectangle().fill(Color(hex: kind == .text ? 0x8A8A8A : 0xD0D0D0)).frame(width: size * 0.4, height: max(0.5, size * 0.04))
                }
            }
            .offset(y: size * 0.12)
        }
    }
}

struct PlaceGlyph: View {
    let kind: IconKind
    let size: CGFloat
    var body: some View {
        let style = IconStyle.of(kind)
        RoundedRectangle(cornerRadius: size * 0.22)
            .fill(LinearGradient(colors: [style.color.opacity(0.85), style.color], startPoint: .top, endPoint: .bottom))
            .overlay(Image(systemName: style.symbol ?? "folder")
                .font(.system(size: size * 0.55, weight: .medium))
                .foregroundStyle(.white))
            .frame(width: size * 0.92, height: size * 0.92)
            .frame(width: size, height: size)
    }
}

struct IconStyle {
    var color: Color
    var symbol: String?
    var letter: String?

    static func of(_ kind: IconKind) -> IconStyle {
        switch kind {
        case .image: return IconStyle(color: Color(hex: 0x0078D4), symbol: "photo")
        case .video: return IconStyle(color: Color(hex: 0x8E44AD), symbol: "play.rectangle.fill")
        case .audio: return IconStyle(color: Color(hex: 0xE67E22), symbol: "music.note")
        case .pdf: return IconStyle(color: Color(hex: 0xD13438), letter: "PDF")
        case .code: return IconStyle(color: Color(hex: 0x0063B1), symbol: "chevron.left.forwardslash.chevron.right")
        case .archive: return IconStyle(color: Color(hex: 0xC19C00), symbol: "doc.zipper")
        case .word: return IconStyle(color: Color(hex: 0x185ABD), letter: "W")
        case .excel: return IconStyle(color: Color(hex: 0x107C41), letter: "X")
        case .powerpoint: return IconStyle(color: Color(hex: 0xC43E1C), letter: "P")
        case .font: return IconStyle(color: Color(hex: 0x444444), symbol: "textformat")
        case .executable: return IconStyle(color: Color(hex: 0x5C2D91), symbol: "app.badge")
        case .calendar: return IconStyle(color: Color(hex: 0xD13438), symbol: "calendar")
        case .contact: return IconStyle(color: Color(hex: 0x0078D4), symbol: "person.crop.square")
        case .web: return IconStyle(color: Color(hex: 0x0F7B0F), symbol: "globe")
        case .data: return IconStyle(color: Color(hex: 0x6B6B6B), symbol: "curlybraces")
        case .system: return IconStyle(color: Color(hex: 0x6B6B6B), symbol: "gearshape.2")
        case .disk: return IconStyle(color: Color(hex: 0x6B6B6B), symbol: "opticaldiscdrive")
        case .link: return IconStyle(color: Color(hex: 0x005FB8), symbol: "link")
        case .device: return IconStyle(color: Color(hex: 0x4A5560), symbol: "iphone")
        case .drive: return IconStyle(color: Color(hex: 0x4A5560), symbol: "internaldrive")
        case .home: return IconStyle(color: Color(hex: 0x0067C0), symbol: "house.fill")
        case .gallery: return IconStyle(color: Color(hex: 0x0099BC), symbol: "photo.on.rectangle.angled")
        case .libraries: return IconStyle(color: Color(hex: 0x7A5AF8), symbol: "books.vertical.fill")
        case .libraryPhotos: return IconStyle(color: Color(hex: 0x0099BC), symbol: "photo.fill")
        case .libraryMusic: return IconStyle(color: Color(hex: 0xE3008C), symbol: "music.note")
        case .libraryContacts: return IconStyle(color: Color(hex: 0x6B7785), symbol: "person.crop.circle.fill")
        case .libraryCalendars: return IconStyle(color: Color(hex: 0xD13438), symbol: "calendar")
        case .libraryReminders: return IconStyle(color: Color(hex: 0xF7630C), symbol: "checklist")
        case .libraryDiagnostics: return IconStyle(color: Color(hex: 0x107C10), symbol: "stethoscope")
        case .libraryClipboard: return IconStyle(color: Color(hex: 0x8764B8), symbol: "list.clipboard.fill")
        default: return IconStyle(color: Color(hex: 0x8A8A8A))
        }
    }
}
