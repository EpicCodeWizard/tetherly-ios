import MicrophoneRuntime
import SwiftUI

/// Scrolling peak history per channel at 30 Hz; reading the peaks never touches the audio thread.
struct LevelMeterView: View {
    let model: AppModel
    @State private var history = PeakHistory()

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 30.0)) { context in
            Canvas { ctx, size in
                let _ = context.date
                history.sample(model.engine.rt, muted: model.muted)
                let channels = max(1, min(2, model.engineState.channels))
                let laneHeight = size.height / CGFloat(channels)
                for ch in 0..<channels {
                    let mid = laneHeight * (CGFloat(ch) + 0.5)
                    let values = history.values(ch)
                    let barWidth = size.width / CGFloat(values.count)
                    for (i, v) in values.enumerated() {
                        // -60...0 dBFS -> 0...1 so quiet speech still shows
                        let db = 20 * log10(max(Double(v), 1e-6))
                        let level = CGFloat(min(max((db + 60) / 60, 0), 1))
                        let h = max(2, level * laneHeight * 0.8)
                        let rect = CGRect(x: CGFloat(i) * barWidth + 1, y: mid - h / 2, width: max(1, barWidth - 2), height: h)
                        ctx.fill(Path(roundedRect: rect, cornerRadius: min(2, barWidth / 2)),
                                 with: .color(LoaderView.accent.opacity(0.25 + 0.75 * Double(level))))
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 120)
        .accessibilityHidden(true)
    }
}

/// Peak history for the meter (main actor only).
final class PeakHistory {
    private var buf: [[Float]] = [Array(repeating: 0, count: 90), Array(repeating: 0, count: 90)]
    private var next = 0

    func sample(_ rt: OpaquePointer, muted: Bool) {
        var p: [Float] = [0, 0]
        cm_audio_take_peaks(rt, &p)
        for c in 0..<2 { buf[c][next] = muted ? 0 : p[c] }
        next = (next + 1) % buf[0].count
    }

    func values(_ ch: Int) -> [Float] {
        let b = buf[ch]
        return Array(b[next...] + b[..<next])
    }
}
