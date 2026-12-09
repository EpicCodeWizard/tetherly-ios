import SwiftUI
import UIKit
import TetherCore

extension UIColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(UIColor(hex: hex))
    }

    static func dynamic(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light) })
    }
}

enum Theme {
    static let mica = Color.dynamic(0xE8ECF1, 0x1C1E22)
    static let layer = Color.dynamic(0xF7F9FC, 0x2A2B2E)
    static let content = Color.dynamic(0xFFFFFF, 0x191919)
    static let pane = Color.dynamic(0xF9FAFB, 0x1F1F1F)
    static let divider = Color.dynamic(0xE3E5E8, 0x343434)
    static let field = Color.dynamic(0xFFFFFF, 0x2F3033)
    static let fieldBorder = Color.dynamic(0xD9DCE0, 0x3F4044)
    static let hover = Color.dynamic(0xEEF1F5, 0x2D2E31)
    static let selection = Color.dynamic(0xCCE4F7, 0x2E4A63)
    static let selectionBorder = Color.dynamic(0x99C9EF, 0x3F6A90)
    static let accent = Color.dynamic(0x005FB8, 0x60CDFF)
    static let text = Color.dynamic(0x1B1B1B, 0xFFFFFF)
    static let secondary = Color.dynamic(0x5F6368, 0xA8A8A8)
    static let denied = Color.dynamic(0x9A9A9A, 0x6E6E6E)
    static let danger = Color.dynamic(0xC42B1C, 0xFF99A4)
    static let driveBar = Color.dynamic(0x26A0DA, 0x4CC2FF)
    static let driveTrack = Color.dynamic(0xE6E6E6, 0x3A3A3A)

    static let body = Font.system(size: 13)
    static let small = Font.system(size: 12)
    static let caption = Font.system(size: 11)
    static let header = Font.system(size: 12)
    static let title = Font.system(size: 20, weight: .semibold)
    static let rowHeight: CGFloat = 30
}

struct ToolButtonStyle: ButtonStyle {
    var active = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 6)
            .frame(minWidth: 32, minHeight: 32)
            .background(RoundedRectangle(cornerRadius: 4)
                .fill(configuration.isPressed ? Theme.hover : (active ? Theme.selection : Color.clear)))
            .contentShape(Rectangle())
    }
}

extension DateFormatter {
    /// "11/4/2026 3:05 PM" in the user's locale.
    static let explorer: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()

    static let longExplorer: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .full
        f.timeStyle = .medium
        return f
    }()
}

func explorerDate(_ d: Date?) -> String {
    guard let d else { return "" }
    return DateFormatter.explorer.string(from: d)
}
