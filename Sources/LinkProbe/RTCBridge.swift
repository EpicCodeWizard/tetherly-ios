import Foundation
import WebKit
import UIKit

/// WebRTC through WKWebView (WebKit's RTCPeerConnection: ICE + DTLS + SCTP data channels), one per
/// probe set. WKWebView only runs its timers and ICE while it sits in a window, so the bridge adds
/// its 1x1 point, nearly transparent web view to the app's key window for the length of a probe and
/// removes it in `close()`. It takes no touches.
final class RTCBridge: NSObject, WKScriptMessageHandler {
    var onEvent: (([String: Any]) -> Void)?
    private let eventQueue: DispatchQueue
    private var loaded = false, queued: [String] = []
    private var webView: WKWebView?

    init(eventQueue: DispatchQueue) { self.eventQueue = eventQueue }

    // main thread only
    private func view() -> WKWebView {
        if let w = webView { return w }
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(WeakHandler(self), name: "p2p")
        let w = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: cfg)
        w.alpha = 0.01
        w.isUserInteractionEnabled = false
        w.isAccessibilityElement = false
        if let win = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows).first(where: \.isKeyWindow) ?? UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first?.windows.first {
            win.addSubview(w)
        }
        w.loadHTMLString(RTCBridge.html, baseURL: URL(string: "https://localhost/"))
        webView = w
        return w
    }

    func userContentController(_ u: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let s = m.body as? String, let d = s.data(using: .utf8),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return }
        if o["ev"] as? String == "ready" {
            loaded = true
            for j in queued { webView?.evaluateJavaScript(j, completionHandler: nil) }
            queued = []; return
        }
        eventQueue.async { self.onEvent?(o) }
    }

    func js(_ s: String) {
        DispatchQueue.main.async {
            let w = self.view()
            if self.loaded { w.evaluateJavaScript(s, completionHandler: nil) } else { self.queued.append(s) }
        }
    }
    func send(_ label: String, _ text: String) { js("send('\(label)', atob('\(Data(text.utf8).base64EncodedString())'))") }
    func makeOffer(iceServers: [[String: String]]) {
        let b64 = ((try? JSONSerialization.data(withJSONObject: iceServers)) ?? Data("[]".utf8)).base64EncodedString()
        js("makeOffer('\(b64)')")
    }
    func setAnswer(_ sdp: String) { js("setAnswer('\(Data(sdp.utf8).base64EncodedString())')") }
    func stats() { js("stats()") }

    func close() {
        DispatchQueue.main.async {
            self.webView?.evaluateJavaScript("if (pc) pc.close();", completionHandler: nil)
            self.webView?.configuration.userContentController.removeScriptMessageHandler(forName: "p2p")
            self.webView?.removeFromSuperview()
            self.webView = nil; self.loaded = false; self.queued = []
        }
    }

    static let html = """
    <html><body><script>
    let pc = null, ch = {};
    function post(o) { window.webkit.messageHandlers.p2p.postMessage(JSON.stringify(o)); }
    window.onerror = function(m) { post({ev: "err", msg: String(m)}); };
    async function makeOffer(b64) {
      try {
        pc = new RTCPeerConnection({iceServers: JSON.parse(atob(b64))});
        ch.rel = pc.createDataChannel("rel");
        ch.unrel = pc.createDataChannel("unrel", {ordered: false, maxRetransmits: 0});
        for (const k of ["rel", "unrel"]) {
          ch[k].onopen = () => post({ev: "open", label: k});
          ch[k].onmessage = (e) => post({ev: "msg", label: k, data: String(e.data)});
        }
        pc.oniceconnectionstatechange = () => post({ev: "ice", state: pc.iceConnectionState});
        await pc.setLocalDescription(await pc.createOffer());
        await new Promise((r) => {
          if (pc.iceGatheringState === "complete") r();
          pc.onicegatheringstatechange = () => { if (pc.iceGatheringState === "complete") r(); };
          setTimeout(r, 8000);
        });
        post({ev: "offer", sdp: pc.localDescription.sdp});
      } catch (e) { post({ev: "err", msg: String(e)}); }
    }
    async function setAnswer(b64) {
      try { await pc.setRemoteDescription({type: "answer", sdp: atob(b64)}); post({ev: "ice", state: "answer-set"}); }
      catch (e) { post({ev: "err", msg: String(e)}); }
    }
    function send(label, data) { const c = ch[label]; if (c && c.readyState === "open") c.send(data); }
    async function stats() {
      const s = await pc.getStats(); let out = {};
      s.forEach((r) => {
        if (r.type === "candidate-pair" && r.state === "succeeded" && (r.nominated || r.selected)) {
          const l = s.get(r.localCandidateId), m = s.get(r.remoteCandidateId);
          out = {local: l && l.candidateType, remote: m && m.candidateType, raddr: m && (m.address || m.ip), rport: m && m.port};
        }
      });
      post({ev: "stats", stats: out});
    }
    window.onload = () => post({ev: "ready"});
    </script></body></html>
    """
}

/// WKUserContentController retains its handlers; this keeps the bridge collectable.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ t: WKScriptMessageHandler) { target = t }
    func userContentController(_ u: WKUserContentController, didReceive m: WKScriptMessage) {
        target?.userContentController(u, didReceive: m)
    }
}
