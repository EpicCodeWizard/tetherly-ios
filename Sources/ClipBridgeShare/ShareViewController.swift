import UIKit
import SwiftUI
import UniformTypeIdentifiers

/// Share sheet entry "Copy to PC": posts what was shared to the app's POST /send, as the shortcuts do.
@objc(ShareViewController)
final class ShareViewController: UIViewController {
    private let model = ShareModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        let host = UIHostingController(rootView: ShareCard(model: model, close: { [weak self] in self?.finish() }))
        host.view.backgroundColor = .clear
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)

        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        model.openApp = { [weak self] url in self?.openContainingApp(url) ?? false }
        Task { @MainActor in
            await model.run(providers)
            if model.handedOff { finish(); return }
            if case .sent = model.state {
                try? await Task.sleep(for: .milliseconds(700))
                finish()
            }
        }
    }

    /// Share extensions can't open URLs through public API; the extension process still has a UIApplication in
    /// its responder chain whose openURL:options:completionHandler: does it.
    private func openContainingApp(_ url: URL) -> Bool {
        let sel = NSSelectorFromString("openURL:options:completionHandler:")
        var responder: UIResponder? = self
        while let r = responder {
            if r.isKind(of: UIApplication.self), r.responds(to: sel) {
                typealias Fn = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, (@convention(block) (Bool) -> Void)?) -> Void
                unsafeBitCast(r.method(for: sel), to: Fn.self)(r, sel, url as NSURL, NSDictionary(), nil)
                return true
            }
            responder = r.next
        }
        return false
    }

    private func finish() {
        extensionContext?.completeRequest(returningItems: nil)
    }
}

@MainActor
final class ShareModel: ObservableObject {
    enum State: Equatable { case reading, sending, sent(String), failed(String) }
    @Published var state: State = .reading

    var openApp: ((URL) -> Bool)?
    @Published var handedOff = false

    func run(_ providers: [NSItemProvider]) async {
        // the health check runs while the content loads (it used to wait for the load)
        let running = Task { await LoopbackSend.isRunning() }
        defer { running.cancel() }
        let began = ContinuousClock.now
        do {
            let content = try await SharedContent.load(providers)
            guard !content.isEmpty else { state = .failed("Nothing to send"); return }
            state = .sending
            let request = LoopbackSend.build(content)
            // a slow load (large file) asks again so the answer is current when the upload starts
            let isUp: Bool
            if ContinuousClock.now - began > .seconds(2) { isUp = await LoopbackSend.isRunning() } else { isUp = await running.value }
            if isUp {
                state = .sent(try await LoopbackSend.send(request))
                return
            }
            // not running (or suspended by iOS): put the items on the clipboard and open the app's
            // full-fidelity send, which starts it, reads the clipboard, sends and shows the result
            guard Handoff.copy(content), let open = openApp, open(Handoff.url) else {
                throw ShareError(message: "ClipBridge is not running. Open it, then share again.")
            }
            handedOff = true
        } catch let e as ShareError {
            state = .failed(e.message)
        } catch {
            state = .failed("Could not read what was shared")
        }
    }
}

struct ShareError: Error { let message: String }

struct SharedContent {
    struct File { var name: String?; var mime: String; var uti: String; var data: Data }
    var texts: [String] = []
    var files: [File] = []
    var isEmpty: Bool { texts.isEmpty && files.isEmpty }

    /// Matches the app's limit for one representation.
    static let maxFileBytes = 64 * 1024 * 1024

    static func load(_ providers: [NSItemProvider]) async throws -> SharedContent {
        var out = SharedContent()
        for p in providers {
            let types = p.registeredTypeIdentifiers.compactMap(UTType.init)
            if let image = types.first(where: { $0.conforms(to: .image) }) {
                let data = try await loadData(p, image)
                // images go unnamed (a picture on Windows); a JPEG or HEIC photo keeps its name (IMG_0001)
                // so the file the PC makes from it is not a generated image.jpg
                let photo = image.conforms(to: .jpeg) || image.conforms(to: .heic) || image.conforms(to: .heif)
                let name = photo ? p.suggestedName.flatMap { $0.isEmpty ? nil : $0 } : nil
                out.files.append(File(name: name, mime: image.preferredMIMEType ?? "image/png", uti: image.identifier, data: data))
            } else if let type = types.first(where: { $0.conforms(to: .fileURL) }) ?? fileType(types) {
                out.files.append(try await loadFile(p, type))
            } else if types.contains(where: { $0.conforms(to: .url) }), let url = try await loadURL(p) {
                out.texts.append(url.absoluteString)
            } else if types.contains(where: { $0.conforms(to: .plainText) }), let text = try await loadText(p) {
                out.texts.append(text)
            }
        }
        return out
    }

    private static func fileType(_ types: [UTType]) -> UTType? {
        types.first { $0.conforms(to: .data) && !$0.conforms(to: .text) && !$0.conforms(to: .url) }
    }

    private static func loadData(_ p: NSItemProvider, _ type: UTType) async throws -> Data {
        try await withCheckedThrowingContinuation { c in
            p.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                if let data, data.count <= maxFileBytes { c.resume(returning: data) }
                else if data != nil { c.resume(throwing: ShareError(message: "Too large to send")) }
                else { c.resume(throwing: ShareError(message: "Could not read what was shared")) }
            }
        }
    }

    private static func loadFile(_ p: NSItemProvider, _ type: UTType) async throws -> File {
        if type.conforms(to: .fileURL), let url = try await loadURL(p), url.isFileURL {
            return try readFile(url, suggested: nil)
        }
        return try await withCheckedThrowingContinuation { c in
            // the URL is only valid inside this callback, so read it here
            p.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                guard let url else { c.resume(throwing: ShareError(message: "Could not read what was shared")); return }
                do { c.resume(returning: try readFile(url, suggested: p.suggestedName)) } catch { c.resume(throwing: error) }
            }
        }
    }

    private static func readFile(_ url: URL, suggested: String?) throws -> File {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= maxFileBytes else { throw ShareError(message: "Too large to send") }
        guard let data = try? Data(contentsOf: url) else { throw ShareError(message: "Could not read what was shared") }
        let type = UTType(filenameExtension: url.pathExtension)
        var name = url.lastPathComponent
        if let s = suggested, !s.isEmpty {
            name = s
            if (s as NSString).pathExtension.isEmpty, !url.pathExtension.isEmpty { name += "." + url.pathExtension }
        }
        return File(name: name, mime: type?.preferredMIMEType ?? "application/octet-stream",
                    uti: type?.identifier ?? UTType.data.identifier, data: data)
    }

    private static func loadURL(_ p: NSItemProvider) async throws -> URL? {
        try await withCheckedThrowingContinuation { c in
            _ = p.loadObject(ofClass: URL.self) { url, _ in c.resume(returning: url) }
        }
    }

    private static func loadText(_ p: NSItemProvider) async throws -> String? {
        try await withCheckedThrowingContinuation { c in
            _ = p.loadObject(ofClass: String.self) { s, _ in c.resume(returning: s) }
        }
    }
}

struct SendRequest {
    var body: Data
    var contentType: String
}

enum LoopbackSend {
    static let url = URL(string: "http://127.0.0.1:47432/send")!
    static let health = URL(string: "http://127.0.0.1:47432/healthz")!

    static func build(_ content: SharedContent) -> SendRequest {
        let boundary = "cbshare-" + UUID().uuidString
        let crlf = "\r\n"
        var body = Data()
        func part(_ headers: String, _ data: Data) {
            body.append(Data("--\(boundary)\(crlf)\(headers)\(crlf)\(crlf)".utf8))
            body.append(data)
            body.append(Data(crlf.utf8))
        }
        part("Content-Disposition: form-data; name=\"mode\"", Data("auto".utf8))
        if !content.texts.isEmpty {
            part("Content-Disposition: form-data; name=\"text\"\(crlf)Content-Type: text/plain; charset=utf-8",
                 Data(content.texts.joined(separator: "\n").utf8))
        }
        for f in content.files {
            // no filename for an unnamed picture: a made-up "item1" would become its file name on the PC
            let filename = f.name.map { "; filename=\"\($0.replacingOccurrences(of: "\"", with: "'"))\"" } ?? ""
            part("Content-Disposition: form-data; name=\"file\"\(filename)\(crlf)Content-Type: \(f.mime)", f.data)
        }
        body.append(Data("--\(boundary)--\(crlf)".utf8))
        return SendRequest(body: body, contentType: "multipart/form-data; boundary=\(boundary)")
    }

    /// True when the app answers within a second. A suspended app accepts the connection but never answers.
    static func isRunning() async -> Bool {
        var req = URLRequest(url: health, timeoutInterval: 1)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (_, resp) = try? await URLSession.shared.data(for: req) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    static func send(_ request: SendRequest) async throws -> String {
        var req = URLRequest(url: url, timeoutInterval: 90)
        req.httpMethod = "POST"
        req.setValue(request.contentType, forHTTPHeaderField: "Content-Type")
        let data: Data
        do {
            (data, _) = try await URLSession.shared.upload(for: req, from: request.body)
        } catch let e as URLError where [.cannotConnectToHost, .cannotFindHost, .networkConnectionLost].contains(e.code) {
            throw ShareError(message: "ClipBridge stopped. Share again.")
        } catch let e as URLError where e.code == .timedOut {
            throw ShareError(message: "ClipBridge did not answer")
        }
        guard let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let status = reply["status"] as? String else { throw ShareError(message: "ClipBridge gave an unexpected reply") }
        switch status {
        case "sent":
            let n = (reply["items"] as? Int) ?? 1
            return n == 1 ? "Copied to PC" : "Copied \(n) items to PC"
        case "needs_foreground":
            throw ShareError(message: "Full fidelity is set to always. Set it to auto in ClipBridge to share from here.")
        default:
            throw ShareError(message: (reply["message"] as? String) ?? "Could not send")
        }
    }
}

struct ShareCard: View {
    @ObservedObject var model: ShareModel
    let close: () -> Void

    var body: some View {
        VStack {
            Spacer()
            VStack(spacing: 14) {
                icon
                Text(title).font(.headline).multilineTextAlignment(.center)
                if case .failed = model.state {
                    Button("Close", action: close).buttonStyle(.borderedProminent)
                }
            }
            .padding(24)
            .frame(maxWidth: 320)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.15).ignoresSafeArea())
    }

    private var title: String {
        switch model.state {
        case .reading: return "Reading"
        case .sending: return "Sending to PC"
        case .sent(let s): return s
        case .failed(let m): return m
        }
    }

    @ViewBuilder private var icon: some View {
        switch model.state {
        case .reading, .sending:
            ProgressView().controlSize(.large)
        case .sent:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 48)).foregroundStyle(.green)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 48)).foregroundStyle(.orange)
        }
    }
}

/// Hand-off when the app is not running. On a free account the extension and the app share no storage
/// (no App Groups; named pasteboards are per app), so the items go on the general clipboard and
/// clipbridge://send?full=1 starts the app to send them. File names ride in a private type the app strips.
enum Handoff {
    static let url = URL(string: "clipbridge://send?full=1")!
    static let nameType = "com.epiccodewizard.clipbridge.file-name"

    static func copy(_ c: SharedContent) -> Bool {
        var items: [[String: Any]] = []
        if !c.texts.isEmpty {
            let text = c.texts.joined(separator: "\n")
            var item: [String: Any] = [UTType.utf8PlainText.identifier: text]
            if c.texts.count == 1, let u = URL(string: text), u.scheme != nil, !text.contains(where: \.isWhitespace) {
                item[UTType.url.identifier] = u
            }
            items.append(item)
        }
        for f in c.files {
            var item: [String: Any] = [f.uti: f.data]
            if let name = f.name { item[nameType] = Data(name.utf8) }
            items.append(item)
        }
        guard !items.isEmpty else { return false }
        UIPasteboard.general.setItems(items, options: [.localOnly: true])
        return UIPasteboard.general.numberOfItems > 0
    }
}
