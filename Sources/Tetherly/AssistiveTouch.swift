import Accessibility
import DataLink
import Foundation
import L10n
import SwiftUI
import UIKit

/// iOS shows a pointer for a Bluetooth mouse only while AssistiveTouch is on. The PC says when
/// its keyboard and mouse are connected with the mouse on (`assistive` on the data link, see the
/// PC's `assistive.rs`); while AssistiveTouch is off a modal asks for it. This side tells the PC
/// the AssistiveTouch state on every connect and change.
@MainActor @Observable
final class AssistiveTouch {
    static let shared = AssistiveTouch()
    static let service = "assistive"

    private(set) var running = UIAccessibility.isAssistiveTouchRunning
    /// The PC's mouse is connected to this iPhone (remote control with the mouse on).
    private(set) var pointerWanted = false
    /// "Not now": hidden until the next remote control session or the PC asks again.
    private(set) var dismissed = false

    var showing: Bool { pointerWanted && !running && !dismissed }

    @ObservationIgnored private var gate = AssistivePointerGate()
    @ObservationIgnored private var graceCheck: DispatchWorkItem?
    @ObservationIgnored private var channels: [ObjectIdentifier: DataChannel] = [:]
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    /// Once, before the data link starts, so the PC's channel is accepted from the first session.
    func register() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIAccessibility.assistiveTouchStatusDidChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AssistiveTouch.shared.refresh() }
        })
        // back from Settings: the change may have been posted while suspended
        observers.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AssistiveTouch.shared.refresh() }
        })
        DataLink.shared.register(Self.service, highBandwidth: false) { ch in await AssistiveTouch.serve(ch) }
    }

    func notNow() {
        gate.notNow()
        sync()
    }

    /// Mirrors the gate into observed state and rechecks when the grace runs out.
    private func sync() {
        let now = ProcessInfo.processInfo.systemUptime
        gate.tick(at: now)
        if pointerWanted != gate.wanted { pointerWanted = gate.wanted }
        if dismissed != gate.dismissed { dismissed = gate.dismissed }
        graceCheck?.cancel()
        graceCheck = nil
        guard let t = gate.nextCheck(at: now) else { return }
        let w = DispatchWorkItem { MainActor.assumeIsolated { AssistiveTouch.shared.sync() } }
        graceCheck = w
        DispatchQueue.main.asyncAfter(deadline: .now() + (t - now) + 0.05, execute: w)
    }

    /// Also polled by the sheet: the status notification can be missed (a change from the
    /// Accessibility Shortcut or Control Center while the sheet is up).
    func refresh() {
        let now = UIAccessibility.isAssistiveTouchRunning
        guard now != running else { return }
        running = now
        report()
    }

    private func report() {
        send(["type": "assistive", "on": running])
    }

    private func send(_ obj: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(obj), var d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        d.append(0x0A)
        for ch in channels.values { Task { try? await ch.send(d) } }
    }

    private func handle(_ obj: [String: Any]) {
        switch obj["type"] as? String {
        case "remote":
            gate.remote(obj["on"] as? Bool ?? false)
        case "show":
            gate.show()
        default:
            return
        }
        sync()
    }

    private nonisolated static func serve(_ ch: DataChannel) async {
        let id = ObjectIdentifier(ch)
        await MainActor.run {
            let s = AssistiveTouch.shared
            s.channels[id] = ch
            s.running = UIAccessibility.isAssistiveTouchRunning
            s.report()
        }
        var buf = Data()
        while let chunk = try? await ch.receive() {
            buf.append(chunk)
            while let nl = buf.firstIndex(of: 0x0A) {
                let line = buf.subdata(in: buf.startIndex..<nl)
                buf.removeSubrange(buf.startIndex...nl)
                guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
                await MainActor.run { AssistiveTouch.shared.handle(obj) }
            }
        }
        await MainActor.run {
            let s = AssistiveTouch.shared
            s.channels.removeValue(forKey: id)
            // the PC reopens the channel when its link moves to another transport: the modal
            // stays for the grace and goes only if no new channel speaks by then
            if s.channels.isEmpty {
                s.gate.lastChannelEnded(at: ProcessInfo.processInfo.systemUptime)
                s.sync()
            }
        }
    }

    /// The private URLs for Accessibility > Touch > AssistiveTouch, in order, before iOS 26. On
    /// iOS 18 a subpage may land on the top of Settings instead.
    nonisolated static let fallbackURLs = [
        "App-prefs:ACCESSIBILITY&path=TOUCH_REACHABILITY_TITLE/AIR_TOUCH_TITLE",
        "App-prefs:root=ACCESSIBILITY&path=TOUCH_REACHABILITY_TITLE/AIR_TOUCH_TITLE",
        "App-prefs:ACCESSIBILITY",
    ]

    /// Opens the AssistiveTouch page: the public API on iOS 26, else the private URLs, else the
    /// app's own Settings page.
    static func openSettings() {
        if #available(iOS 26.0, *) {
            Task { @MainActor in
                do {
                    try await AccessibilitySettings.openSettings(for: .assistiveTouch)
                } catch {
                    openFallback()
                }
            }
        } else {
            openFallback()
        }
    }

    private static func openFallback() {
        let tries = fallbackURLs.compactMap(URL.init(string:))
        func next(_ i: Int) {
            guard i < tries.count else {
                if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                return
            }
            UIApplication.shared.open(tries[i], options: [:]) { ok in
                if !ok { MainActor.assumeIsolated { next(i + 1) } }
            }
        }
        next(0)
    }
}

/// "Turn on AssistiveTouch": closes by itself once it is on. The sheet is as tall as its content,
/// so it never covers the screen behind it with empty space.
struct AssistiveTouchSheet: View {
    @State private var height: CGFloat = 360

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "cursorarrow.rays")
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(Color(.systemBlue))
                .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text(L("assistiveTouch.title"))
                    .font(.title3.bold())
                Text(L("assistiveTouch.detail"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 10) {
                Button {
                    AssistiveTouch.openSettings()
                } label: {
                    Text(L("assistiveTouch.open"))
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(.systemBlue))
                .controlSize(.large)
                Text(L("assistiveTouch.backHint"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(L("common.notNow")) { AssistiveTouch.shared.notNow() }
                .font(.body)
                .foregroundStyle(Color(.systemBlue))
                .buttonStyle(.borderless)
        }
        .padding(.horizontal, 24)
        .padding(.top, 28)
        .padding(.bottom, 16)
        .frame(maxWidth: 480)
        .background(
            GeometryReader { g in
                Color.clear
                    .onAppear { height = g.size.height }
                    .onChange(of: g.size.height) { _, h in height = h }
            }
        )
        .presentationDetents([.height(height)])
        .presentationDragIndicator(.visible)
        // closes as soon as AssistiveTouch is on, notification or not
        .task {
            while !Task.isCancelled {
                AssistiveTouch.shared.refresh()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }
}
