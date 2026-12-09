import SwiftUI

struct LoaderView: View {
    let status: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let accent = Color(red: 0x4C / 255, green: 0x9A / 255, blue: 0xFF / 255)

    var body: some View {
        VStack(spacing: 22) {
            TimelineView(.animation) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                if reduceMotion {
                    Circle()
                        .stroke(Self.accent, lineWidth: 3)
                        .opacity(0.45 + 0.35 * sin(t * 2))
                } else {
                    Circle()
                        .trim(from: 0, to: 0.72)
                        .stroke(AngularGradient(colors: [Self.accent.opacity(0), Self.accent.opacity(0.6), .white],
                                                center: .center, startAngle: .degrees(0), endAngle: .degrees(260)),
                                style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees((t * 300).truncatingRemainder(dividingBy: 360)))
                }
            }
            .frame(width: 44, height: 44)
            .accessibilityHidden(true)

            Text(status)
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.7))
                .contentTransition(.opacity)
                .animation(.easeInOut(duration: 0.3), value: status)
                .id(status)
                .transition(.opacity)
        }
        .animation(.easeInOut(duration: 0.3), value: status)
        .accessibilityElement(children: .combine)
    }
}
