import SwiftUI

struct ContentView: View {
    @State private var model = MicrophoneModule.shared.model
    @State private var showInputs = false
    @State private var showSettings = false
    @AppStorage("mic.ui.devMode") private var devMode = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch model.phase {
            case .starting:
                LoaderView(status: model.loadingStatus)
            case .unauthorized:
                VStack(spacing: 16) {
                    Text("ContinuityMicrophone needs the microphone to send it to your computer.")
                        .multilineTextAlignment(.center)
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                    .buttonStyle(.bordered)
                    .tint(LoaderView.accent)
                }
                .padding(32)
            case .noInput:
                Text(model.lastError?.split(separator: "\n").first.map(String.init) ?? "No microphone found.")
                    .multilineTextAlignment(.center)
                    .padding(32)
            case .running:
                if SettingsEngine.shared.bool("app.liveMeter") != false { LevelMeterView(model: model).ignoresSafeArea() }
                StreamOverlay(model: model)
                controls
            }
        }
        .foregroundStyle(.white)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .tint(LoaderView.accent)
        .sheet(isPresented: $showInputs) { InputBrowserView(model: model).tint(LoaderView.accent) }
        .sheet(isPresented: $showSettings) { SettingsView(model: model).tint(LoaderView.accent) }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            if devMode {
                ScrollView { HUDView(model: model).frame(maxWidth: .infinity, alignment: .leading) }
                    .scrollIndicators(.hidden)
                    .frame(maxHeight: .infinity, alignment: .top)
            } else {
                if !model.telemetry.audioConnected, !model.micPaused {
                    Text("Waiting for your computer")
                        .font(.footnote.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(.black.opacity(0.55), in: Capsule())
                }
                Spacer(minLength: 0)
            }
            if let message = model.userMessage {
                Text(message)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 14))
                    .onTapGesture { model.dismissNotice() }
            }
            HStack(spacing: 12) {
                Button { showInputs = true } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "mic")
                        Text(model.formatLabel).monospacedDigit()
                        if model.isApplying { MiniSpinner(size: 14) }
                    }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16)
                    .frame(height: 48)
                    .foregroundStyle(LoaderView.accent)
                    .background(.black.opacity(0.55), in: Capsule())
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(model.isApplying)
                .accessibilityLabel("Input \(model.formatLabel)")
                Spacer(minLength: 0)
                if devMode { BenchMenu(model: model) }
                Button { model.toggleMute() } label: { CircleIcon(systemName: model.muted ? "mic.slash.fill" : "mic.fill", alert: model.muted) }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel(model.muted ? "Unmute" : "Mute")
                Button { showSettings = true } label: { CircleIcon(systemName: "gearshape") }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel("Settings")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

private struct StreamOverlay: View {
    let model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        let paused = model.micPaused
        if paused || model.telemetry.audioConnected {
            ZStack {
                Color(white: 0.12).opacity(0.75).ignoresSafeArea()
                VStack(spacing: 8) {
                    HStack(spacing: 10) {
                        if !paused {
                            Circle()
                                .fill(model.muted ? Color.red : LoaderView.accent)
                                .frame(width: 9, height: 9)
                                .opacity(pulse ? 0.35 : 1)
                        }
                        Text(paused ? "Microphone paused" : model.muted ? "Muted" : "Streaming")
                            .font(.title3.weight(.semibold))
                    }
                    if !paused, let detail { Text(detail).font(.footnote).foregroundStyle(.white.opacity(0.6)) }
                }
            }
            .allowsHitTesting(false)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) { pulse = true }
            }
        }
    }

    private var detail: String? {
        let s = model.engineState
        guard s.running else { return nil }
        return "\(model.formatLabel.replacingOccurrences(of: " mono", with: " · mono").replacingOccurrences(of: " stereo", with: " · stereo")) · "
            + String(format: "%.1f ms", s.ioBuffer * 1000)
    }
}

struct CircleIcon: View {
    let systemName: String
    var alert = false

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 18, weight: .semibold))
            .frame(width: 48, height: 48)
            .foregroundStyle(alert ? Color.red : LoaderView.accent)
            .background(.black.opacity(0.55), in: Circle())
    }
}

private struct BenchMenu: View {
    let model: AppModel

    var body: some View {
        Menu {
            Button(model.isRecording ? "Stop recording" : "Start recording") { model.toggleRecording() }
            Button("Buffer ladder") { model.runBufferLadder() }
            Button("Network bench") { model.runTransportBench() }
        } label: {
            if model.benchStatus != nil {
                MiniSpinner(size: 18)
                    .frame(width: 48, height: 48)
                    .background(.black.opacity(0.55), in: Circle())
            } else {
                CircleIcon(systemName: model.isRecording ? "record.circle" : "wrench.and.screwdriver", alert: model.isRecording)
            }
        }
        .accessibilityLabel("Benchmarks")
        .disabled(model.benchStatus != nil)
    }
}
