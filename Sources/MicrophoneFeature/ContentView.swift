import SwiftUI
import TetherlyKit
import L10n

struct ContentView: View {
    @State private var model = MicrophoneModule.shared.model
    @State private var showInputs = false
    @State private var showSettings = false
    @AppStorage("mic.ui.devMode") private var devMode = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch model.phase {
            case .starting:
                LoaderView(status: model.loadingStatus)
            case .unauthorized:
                VStack(spacing: 16) {
                    Text(L("microphone.main.needsMicrophone"))
                        .multilineTextAlignment(.center)
                    Button(L("common.openSettings")) { SystemSettings.open() }
                    .buttonStyle(.bordered)
                    .tint(LoaderView.accent)
                }
                .padding(32)
            case .noInput:
                Text(model.lastError?.split(separator: "\n").first.map(String.init) ?? L("microphone.main.noMicrophoneFound"))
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
                    Text(L("microphone.main.waitingForComputer"))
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
                .accessibilityLabel(L("microphone.main.inputA11y", ["format": model.formatLabel]))
                Spacer(minLength: 0)
                if devMode { BenchMenu(model: model) }
                Button { model.toggleMute() } label: { CircleIcon(systemName: model.muted ? "mic.slash.fill" : "mic.fill", alert: model.muted) }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel(model.muted ? L("microphone.main.unmute") : L("microphone.main.mute"))
                Button { showSettings = true } label: { CircleIcon(systemName: "gearshape") }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel(L("microphone.main.settingsA11y"))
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
                        Text(paused ? L("microphone.main.overlayPaused") : model.muted ? L("microphone.main.overlayMuted") : L("microphone.main.overlayStreaming"))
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
        return L("microphone.main.overlayDetail", ["format": model.formatDetailLabel, "buffer": String(format: "%.1f", s.ioBuffer * 1000)])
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
            Button(model.isRecording ? L("microphone.benchMenu.stopRecording") : L("microphone.benchMenu.startRecording")) { model.toggleRecording() }
            Button(L("microphone.benchMenu.bufferLadder")) { model.runBufferLadder() }
            Button(L("microphone.benchMenu.network")) { model.runTransportBench() }
        } label: {
            if model.benchStatus != nil {
                MiniSpinner(size: 18)
                    .frame(width: 48, height: 48)
                    .background(.black.opacity(0.55), in: Circle())
            } else {
                CircleIcon(systemName: model.isRecording ? "record.circle" : "wrench.and.screwdriver", alert: model.isRecording)
            }
        }
        .accessibilityLabel(L("microphone.benchMenu.a11y"))
        .disabled(model.benchStatus != nil)
    }
}
