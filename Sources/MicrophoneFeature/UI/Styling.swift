import SwiftUI
import UIKit
import L10n

struct PressableButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(isEnabled ? (configuration.isPressed ? 0.5 : 1) : 0.4)
    }
}

struct MiniSpinner: View {
    var size: CGFloat = 16
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            Circle()
                .trim(from: 0, to: reduceMotion ? 1 : 0.7)
                .stroke(LoaderView.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(reduceMotion ? 0 : (t * 360).truncatingRemainder(dividingBy: 360)))
                .opacity(reduceMotion ? 0.4 + 0.3 * sin(t * 3) : 1)
        }
        .frame(width: size, height: size)
        .accessibilityLabel(L("common.loading"))
    }
}

private let rowInset: CGFloat = 16

extension View {
    func settingsRow() -> some View {
        listRowInsets(EdgeInsets(top: 12, leading: rowInset, bottom: 12, trailing: 16))
            .alignmentGuide(.listRowSeparatorLeading) { _ in -rowInset }
    }

    func settingsCaption() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .multilineTextAlignment(.leading)
            .padding(.leading, rowInset - 20)
    }

    func rowButtonLabel() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }
}

/// Presents the system share sheet from the top-most view controller, calling `presented` once
/// it is on screen (or right away if nothing can present it).
enum ShareSheet {
    @MainActor
    static func present(_ items: [Any], presented: @escaping () -> Void) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard var top = scenes.flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController else {
            presented()
            return
        }
        while let next = top.presentedViewController { top = next }
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.popoverPresentationController?.sourceView = top.view
        top.present(controller, animated: true, completion: presented)
    }
}
