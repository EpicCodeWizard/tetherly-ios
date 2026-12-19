import SwiftUI
import ClipBridgeKit
import L10n

struct PairingView: View {
    enum Method: Hashable { case scan, enter }

    @EnvironmentObject private var runtime: AppRuntime
    @Environment(\.dismiss) private var dismiss
    @State private var method: Method = .scan
    @State private var scanError: String?

    @State private var link = ""
    @State private var name = ""
    @State private var host = ""
    @State private var port = "47433"
    @State private var token = ""
    @State private var formError: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker(L("clipboard.pairing.method"), selection: $method) {
                    Text(L("clipboard.pairing.scanCode")).tag(Method.scan)
                    Text(L("clipboard.pairing.enterByHand")).tag(Method.enter)
                }
                .pickerStyle(.segmented)
                .padding()

                switch method {
                case .scan: scanPane
                case .enter: enterPane
                }
            }
            .navigationTitle(L("clipboard.pairing.navTitle"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("common.cancel")) { dismiss() }
                }
            }
        }
    }

    private var scanPane: some View {
        VStack(spacing: 12) {
            CameraGate { code in
                switch PairingLink.parse(code) {
                case .success(let record):
                    if let message = save(record) {
                        scanError = message
                        return false
                    }
                    return true
                case .failure(let error):
                    scanError = error.message
                    return false
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal)

            Text(scanError ?? L("clipboard.pairing.pointCamera"))
                .font(.subheadline)
                .foregroundStyle(scanError == nil ? Color.secondary : Color.red)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
                .padding(.bottom)
        }
    }

    private var enterPane: some View {
        Form {
            Section {
                TextField("clipbridge://pair?...", text: $link, axis: .vertical)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.callout.monospaced())
                PasteButton(payloadType: String.self) { strings in
                    Task { @MainActor in link = strings.first ?? "" }
                }
                .labelStyle(.titleAndIcon)
                Button(L("clipboard.pairing.pairWithLink")) { pairWithLink() }
                    .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: {
                Text(L("clipboard.pairing.linkHeader"))
            } footer: {
                Text(L("clipboard.pairing.linkFooter"))
            }

            Section {
                TextField(L("clipboard.pairing.pcNamePlaceholder"), text: $name)
                TextField(L("clipboard.pairing.addressPlaceholder"), text: $host)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField(L("clipboard.pairing.portPlaceholder"), text: $port)
                    .keyboardType(.numberPad)
                TextField(L("clipboard.pairing.codePlaceholder"), text: $token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
                Button(L("clipboard.pairing.pairWithDetails")) { pairWithFields() }
                    .disabled(host.isEmpty || token.isEmpty)
            } header: {
                Text(L("clipboard.pairing.detailsHeader"))
            }

            if let formError {
                Section {
                    Label(formError, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }
        }
    }

    private func pairWithLink() {
        switch PairingLink.parse(link) {
        case .success(let record): formError = save(record)
        case .failure(let error): formError = error.message
        }
    }

    private func pairWithFields() {
        switch PairingLink.validate(name: name, host: host, port: port, token: token) {
        case .success(let record): formError = save(record)
        case .failure(let error): formError = error.message
        }
    }

    /// Hands the canonical link to the runtime. Returns an error message, or nil after dismissing.
    private func save(_ record: PairingRecord) -> String? {
        do {
            try runtime.pair(with: PairingLink.url(for: record))
            dismiss()
            return nil
        } catch let error as LocalizedError {
            return error.errorDescription ?? L("clipboard.pairing.saveFailed")
        } catch {
            return L("clipboard.pairing.saveFailed")
        }
    }
}
