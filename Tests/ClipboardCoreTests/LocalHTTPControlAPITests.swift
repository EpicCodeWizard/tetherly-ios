import Foundation
import Testing
@testable import ClipboardCore

@Suite struct LocalHTTPControlAPITests {
    let router = FakeRouting()
    let settings = SettingsBox()
    let now = FakeNow()
    let log = RunLog()

    func api() -> ControlAPI {
        let s = settings, n = now
        return ControlAPI(router: router, settings: { s.get() }, runLog: log, now: { n.get() }, makeID: { "abc123" })
    }

    func json(_ r: HTTPResponse) -> [String: Any] {
        guard case let .data(d) = r.body else { return [:] }
        return (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
    }

    func textPart(_ s: String, name: String = "text") -> MultipartPart {
        MultipartPart(name: name, filename: nil, contentType: nil, body: .data(Data(s.utf8)))
    }

    func filePart(_ name: String, _ type: String?, _ data: Data) -> MultipartPart {
        MultipartPart(name: "file", filename: name, contentType: type, body: .data(data))
    }

    // MARK: healthz and routing

    @Test func healthz() async {
        let r = await api().handle(ControlRequest(method: "GET", path: "/healthz"))
        #expect(r.status == 200)
        #expect(json(r)["status"] as? String == "ok")
        #expect(json(r)["protocol"] as? Int == 2)
    }

    @Test func unknownPathAndWrongMethod() async {
        let a = api()
        let r = await a.handle(ControlRequest(method: "GET", path: "/nope"))
        #expect(r.status == 404)
        #expect(json(r)["status"] as? String == "error")
        let m = await a.handle(ControlRequest(method: "GET", path: "/send"))
        #expect(m.status == 405)
        #expect(json(m)["error"] as? String == "bad_request")
    }

    // MARK: send

    @Test func sendTextAuto() async {
        let r = await api().handle(ControlRequest(method: "POST", path: "/send", parts: [textPart("hello")]))
        let j = json(r)
        #expect(j["status"] as? String == "sent")
        #expect(j["items"] as? Int == 1)
        #expect(j["mode"] as? String == "wired")
        #expect(j["ms"] as? Int == 7)
        #expect(router.sent == [[text("hello")]])
        let run = await log.latest()
        #expect(run?.status == "sent")
        #expect(run?.utis == [UTI.plainText])
    }

    @Test func sendMapsURLTextAndFilesInOrder() async {
        let parts = [
            filePart("photo.png", "image/png", Data([1, 2])),
            textPart("  https://example.com/a?b=1 \n"),
            filePart("report.pdf", "application/pdf", Data([3])),
            filePart("notes.docx", nil, Data([4])),
            filePart("Text.txt", "text/plain", Data("plain".utf8)),
            filePart("blob", "application/x-unknown", Data([5])),
        ]
        _ = await api().handle(ControlRequest(method: "POST", path: "/send", parts: parts))
        let items = router.sent.first ?? []
        #expect(items.count == 6)
        // Surrounding whitespace keeps it plain text, byte for byte.
        #expect(items[0] == ClipItem([ClipRepresentation(uti: UTI.plainText, data: Data("  https://example.com/a?b=1 \n".utf8))]))
        #expect(items[1].representations[0].uti == UTI.png)
        #expect(items[1].representations[0].name == nil)  // images paste as pictures, not files
        #expect(items[2].representations[0] == ClipRepresentation(uti: "com.adobe.pdf", name: "report.pdf", data: Data([3])))
        #expect(items[3].representations[0].uti == "org.openxmlformats.wordprocessingml.document")
        #expect(items[3].representations[0].name == "notes.docx")
        #expect(items[4] == ClipItem([ClipRepresentation(uti: UTI.plainText, name: "Text.txt", data: Data("plain".utf8))]))
        #expect(items[5].representations[0].uti == UTI.data)
        #expect(items[5].representations[0].name == "blob")
    }

    /// The upload the PC's phone test sends, byte for byte as clipboard.exe builds it (phone_test.rs `multipart`),
    /// through the request reader with the part in memory (the 16 MB default) and spilled to a file.
    @Test func phoneTestStep10FileKeepsItsName() async throws {
        let data = Data((0..<(200 * 1024)).map { UInt8(($0 * 31) % 253) })
        let boundary = "----cbtest0123456789ab"
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"phone test.pdf\"\r\n".utf8)
        body.append(Data("Content-Type: application/pdf\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var raw = Data(("POST /send HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\nContent-Length: \(body.count)\r\n"
            + "Content-Type: multipart/form-data; boundary=\(boundary)\r\n\r\n").utf8)
        raw.append(body)
        for spill in [MultipartParser.defaultSpill, 64 * 1024] {
            for chunk in [raw.count, 1460, 7] {
                var reader = ControlRequestReader(spillThreshold: spill)
                var req: ControlRequest?
                var i = 0
                while i < raw.count, req == nil {
                    let j = min(i + chunk, raw.count)
                    req = try reader.feed(raw.subdata(in: i..<j))
                    i = j
                }
                let r = try #require(req)
                defer { r.tempFiles.forEach { try? FileManager.default.removeItem(at: $0) } }
                #expect(r.parts.count == 1)
                #expect(r.parts[0].name == "file")
                #expect(r.parts[0].filename == "phone test.pdf")
                #expect(r.parts[0].contentType == "application/pdf")
                #expect(try r.parts[0].body.load() == data)
                if spill == MultipartParser.defaultSpill {
                    #expect(r.tempFiles.isEmpty, "kept in memory")
                } else {
                    #expect(r.tempFiles.count == 1, "spilled")
                }
                let items = try ItemMapping.items(fromParts: r.parts)
                #expect(items == [ClipItem([ClipRepresentation(uti: "com.adobe.pdf", name: "phone test.pdf", data: data)])])
            }
        }
        var whole = ControlRequestReader()
        let req = try #require(try whole.feed(raw))
        _ = await api().handle(req)
        #expect(router.sent.first == [ClipItem([ClipRepresentation(uti: "com.adobe.pdf", name: "phone test.pdf", data: data)])])
    }

    @Test func photosKeepTheirNamePicturesGoUnnamed() async throws {
        let parts = [
            filePart("IMG_0001.JPG", "image/jpeg", Data([0xFF, 0xD8, 0xFF])),
            filePart("IMG_0002", "image/heic", Data([1])),
            filePart("IMG_0003.HEIF", nil, Data([2])),
            filePart("photo.png", "image/png", Data([3])),
            filePart("anim.gif", "image/gif", Data([4])),
            MultipartPart(name: "file", filename: nil, contentType: "image/jpeg", body: .data(Data([5]))),
        ]
        let items = try ItemMapping.items(fromParts: parts)
        let reps = items.map { $0.representations[0] }
        #expect(reps.map(\.uti) == [UTI.jpeg, "public.heic", "public.heif", UTI.png, "com.compuserve.gif", UTI.jpeg])
        #expect(reps.map(\.name) == ["IMG_0001.JPG", "IMG_0002.heic", "IMG_0003.HEIF", nil, nil, nil])
        #expect(reps.map { ItemMapping.kind(of: $0) } == [.file, .file, .file, .image, .image, .image])
    }

    @Test func sendNothing() async {
        let r = await api().handle(ControlRequest(method: "POST", path: "/send", parts: [textPart("")]))
        #expect(json(r)["status"] as? String == "error")
        #expect(json(r)["error"] as? String == "bad_request")
        #expect(json(r)["message"] as? String == "Nothing to send")
        #expect(router.sent.isEmpty)
    }

    @Test func sendFullModeNeedsForeground() async {
        let a = api()
        await log.record(kind: .send, status: "sent")
        for req in [
            ControlRequest(method: "POST", path: "/send", parts: [textPart("x"), textPart("full", name: "mode")]),
            ControlRequest(method: "POST", path: "/send", query: ["mode": "full"]),
        ] {
            let j = json(await a.handle(req))
            #expect(j["status"] as? String == "needs_foreground")
            #expect(j["url"] as? String == "tetherly://send?full=1")
            #expect(j["since"] as? Int == 1)
        }
        #expect(router.sent.isEmpty)
    }

    func readRequest(_ raw: String) throws -> ControlRequest? {
        var reader = ControlRequestReader()
        return try reader.feed(Data(raw.utf8))
    }

    @Test func sendAcceptsURLEncodedFormLikeShortcuts() async throws {
        let body = "mode=auto&text=https%3A%2F%2Fexample.com%2Fa%3Fb%3D1"
        let raw = "POST /send HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/x-www-form-urlencoded\r\n"
            + "Content-Length: \(body.utf8.count)\r\n\r\n" + body
        let req = try #require(try readRequest(raw))
        let j = json(await api().handle(req))
        #expect(j["status"] as? String == "sent")
        #expect(router.sent.first == [ClipItem([ClipRepresentation(uti: UTI.url, data: Data("https://example.com/a?b=1".utf8))])])
    }

    @Test func sendURLEncodedPlusIsSpace() async throws {
        let body = "text=hello+world%21&mode=auto"
        let raw = "POST /send HTTP/1.1\r\nContent-Type: application/x-www-form-urlencoded; charset=utf-8\r\n"
            + "Content-Length: \(body.utf8.count)\r\n\r\n" + body
        let req = try #require(try readRequest(raw))
        _ = await api().handle(req)
        #expect(router.sent.first == [ClipItem([ClipRepresentation(uti: UTI.plainText, data: Data("hello world!".utf8))])])
    }

    @Test func sendAcceptsJSONBody() async throws {
        let body = #"{"mode":"auto","text":"café"}"#
        let raw = "POST /send HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n" + body
        let req = try #require(try readRequest(raw))
        _ = await api().handle(req)
        #expect(router.sent.first == [ClipItem([ClipRepresentation(uti: UTI.plainText, data: Data("café".utf8))])])
    }

    @Test func nothingToSendReportsShapeWithoutContent() async throws {
        let body = "secret-value"
        let raw = "POST /send HTTP/1.1\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\n\r\n" + body
        let req = try #require(try readRequest(raw))
        let j = json(await api().handle(req))
        #expect(j["message"] as? String == "Nothing to send")
        let detail = try #require(j["detail"] as? String)
        #expect(detail.contains("text/plain") && detail.contains("12 bytes") && !detail.contains("secret"))
    }

    @Test func sendFullFidelityAlwaysSettingIgnoresParts() async {
        var s = AppSettings(); s.fullFidelity = .always
        settings.set(s)
        let j = json(await api().handle(ControlRequest(method: "POST", path: "/send", parts: [textPart("x")])))
        #expect(j["status"] as? String == "needs_foreground")
        #expect(router.sent.isEmpty)
    }

    @Test func sendErrorIsRecordedAndReported() async {
        router.sendResult = .failure(.unreachable(.wired))
        let r = await api().handle(ControlRequest(method: "POST", path: "/send", parts: [textPart("x")]))
        #expect(r.status == 200)
        let j = json(r)
        #expect(j["status"] as? String == "error")
        #expect(j["error"] as? String == "no_pc")
        #expect(j["message"] as? String == "PC not reachable (wired)")
        #expect(await log.latest()?.status == "error")
        #expect(await log.latest()?.message == "PC not reachable (wired)")
    }

    // MARK: receive

    func bundle(_ items: [ClipItem], mode: BridgeMode = .wireless) -> ReceivedBundle {
        ReceivedBundle(mode: mode, summary: BundleSummary(items: items), items: items, ms: 12)
    }

    @Test func receiveIgnoresFullFidelitySetting() async {
        var s = AppSettings(); s.fullFidelity = .always
        settings.set(s)
        router.receiveResult = .success(bundle([text("hi")]))
        let j = json(await api().handle(ControlRequest(method: "POST", path: "/receive")))
        #expect(j["status"] as? String == "ready")
    }

    @Test func receiveReadyListsBestNativeRep() async {
        let png = ClipItem([ClipRepresentation(uti: UTI.png, data: Data([1, 2, 3]))])
        let file = ClipItem([ClipRepresentation(uti: "com.adobe.pdf", name: "a ü.pdf", data: Data([9]), derived: true)])
        router.receiveResult = .success(bundle([text("hi"), png, file]))
        let a = api()
        let j = json(await a.handle(ControlRequest(method: "POST", path: "/receive")))
        #expect(j["status"] as? String == "ready")
        #expect(j["count"] as? Int == 3)
        let items = j["items"] as? [[String: Any]] ?? []
        #expect(items.map { $0["kind"] as? String } == ["text", "image", "file"])
        #expect(items[0]["url"] as? String == "http://127.0.0.1:47432/receive/item/0")
        #expect(items[0]["name"] is NSNull)
        #expect(items[1]["size"] as? Int == 3)
        #expect(items[2]["name"] as? String == "a ü.pdf")

        let t = await a.handle(ControlRequest(method: "GET", path: "/receive/item/0"))
        #expect(t.header("Content-Type") == "text/plain; charset=utf-8")
        #expect(t.body == .data(Data("hi".utf8)))
        let i = await a.handle(ControlRequest(method: "GET", path: "/receive/item/1"))
        #expect(i.header("Content-Type") == "image/png")
        let f = await a.handle(ControlRequest(method: "GET", path: "/receive/item/2"))
        #expect(f.header("Content-Type") == "application/pdf")
        #expect(f.header("Content-Disposition") == "attachment; filename=\"a _.pdf\"; filename*=UTF-8''a%20%C3%BC.pdf")
        let missing = json(await a.handle(ControlRequest(method: "GET", path: "/receive/item/7")))
        #expect(missing["status"] as? String == "error")
        let bad = json(await a.handle(ControlRequest(method: "GET", path: "/receive/item/x")))
        #expect(bad["message"] as? String == "Bad item number")
        #expect(await log.latest()?.status == "ready")
    }

    @Test func receiveItemsExpire() async {
        router.receiveResult = .success(bundle([text("hi")]))
        let a = api()
        _ = await a.handle(ControlRequest(method: "POST", path: "/receive"))
        now.advance(59)
        #expect(await a.handle(ControlRequest(method: "GET", path: "/receive/item/0")).body == .data(Data("hi".utf8)))
        now.advance(2)
        let j = json(await a.handle(ControlRequest(method: "GET", path: "/receive/item/0")))
        #expect(j["status"] as? String == "error")
    }

    @Test func receiveBestNativeOrder() {
        let rich = ClipItem([
            ClipRepresentation(uti: UTI.plainText, data: Data("t".utf8)),
            ClipRepresentation(uti: UTI.url, data: Data("u".utf8)),
            ClipRepresentation(uti: UTI.rtf, data: Data("r".utf8)),
            ClipRepresentation(uti: UTI.html, data: Data("h".utf8)),
            ClipRepresentation(uti: UTI.windowsPrefix + "s.13", data: Data([1]), desc: Data(count: 20)),
        ])
        #expect(ItemMapping.bestNative(rich)?.uti == UTI.html)
        let onlyWin = ClipItem([ClipRepresentation(uti: UTI.windowsPrefix + "s.2", data: Data([1]), desc: Data(count: 20))])
        #expect(ItemMapping.bestNative(onlyWin) == nil)
        let unknownAndText = ClipItem([
            ClipRepresentation(uti: "com.apple.flat-rtfd", data: Data([1])),
            ClipRepresentation(uti: UTI.plainText, data: Data([2])),
        ])
        #expect(ItemMapping.bestNative(unknownAndText)?.uti == UTI.plainText)
    }

    @Test func receiveRichTextNeedsForegroundAndKeepsBundle() async {
        let rich = ClipItem([
            ClipRepresentation(uti: UTI.html, data: Data("<b>a</b>".utf8), derived: true),
            ClipRepresentation(uti: UTI.plainText, data: Data("a".utf8), derived: true),
        ])
        router.receiveResult = .success(bundle([rich]))
        let a = api()
        let j = json(await a.handle(ControlRequest(method: "POST", path: "/receive")))
        #expect(j["status"] as? String == "needs_foreground")
        #expect(j["url"] as? String == "tetherly://receive?apply=abc123")
        let pending = await a.takePendingApply("abc123")
        #expect(pending?.items == [rich])
        #expect(pending?.mode == .wireless)
        #expect(await a.takePendingApply("abc123") == nil)
    }

    @Test func pendingApplyExpires() async {
        let rich = ClipItem([ClipRepresentation(uti: UTI.html, data: Data([1])), ClipRepresentation(uti: UTI.rtf, data: Data([2]))])
        router.receiveResult = .success(bundle([rich]))
        let a = api()
        _ = await a.handle(ControlRequest(method: "POST", path: "/receive"))
        now.advance(61)
        #expect(await a.takePendingApply("abc123") == nil)
    }

    @Test func receiveWindowsEntriesFollowKeepSetting() async {
        let item = ClipItem([
            ClipRepresentation(uti: UTI.plainText, data: Data("a".utf8), derived: true),
            ClipRepresentation(uti: UTI.windowsPrefix + "s.13", data: Data([97, 0]), desc: Data(count: 20)),
        ])
        router.receiveResult = .success(bundle([item]))
        let auto = json(await api().handle(ControlRequest(method: "POST", path: "/receive")))
        #expect(auto["status"] as? String == "ready")
        var s = AppSettings(); s.keepWindowsFormats = .always
        settings.set(s)
        let always = json(await api().handle(ControlRequest(method: "POST", path: "/receive")))
        #expect(always["status"] as? String == "needs_foreground")
    }

    @Test func receiveOnlyWindowsEntriesNeedsForeground() async {
        let item = ClipItem([ClipRepresentation(uti: UTI.windowsPrefix + "r.41", data: Data([1]), desc: Data(count: 20))])
        router.receiveResult = .success(bundle([item]))
        let j = json(await api().handle(ControlRequest(method: "POST", path: "/receive")))
        #expect(j["status"] as? String == "needs_foreground")
    }

    @Test func receiveEmptyAndError() async {
        router.receiveResult = .success(bundle([]))
        let a = api()
        #expect(json(await a.handle(ControlRequest(method: "POST", path: "/receive")))["status"] as? String == "empty")
        #expect(await log.latest()?.status == "empty")
        router.receiveResult = .failure(.busy)
        let e = json(await a.handle(ControlRequest(method: "POST", path: "/receive")))
        #expect(e["status"] as? String == "error")
        #expect(e["error"] as? String == "busy")
        router.receiveResult = .failure(.tooLarge)
        #expect(json(await a.handle(ControlRequest(method: "POST", path: "/receive")))["error"] as? String == "too_large")
    }

    // MARK: status

    @Test func statusWithoutRuns() async {
        let j = json(await api().handle(ControlRequest(method: "GET", path: "/status")))
        #expect(j["status"] as? String == "none")
        #expect(j["runId"] as? Int == 0)
    }

    @Test func statusReturnsLatestRun() async {
        await log.record(kind: .send, status: "sent-full-fidelity", mode: .wired, items: 2, ms: 40)
        let j = json(await api().handle(ControlRequest(method: "GET", path: "/status")))
        #expect(j["status"] as? String == "sent")
        #expect(j["fullFidelity"] as? Bool == true)
        #expect(j["runId"] as? Int == 1)
        #expect(j["ms"] as? Int == 40)
        #expect(j["mode"] as? String == "wired")
    }

    @Test func statusLongPollWakesOnNewRun() async {
        await log.record(kind: .send, status: "sent")
        let a = api()
        let l = log
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            await l.record(kind: .receive, status: "done", mode: .wireless, items: 1, ms: 9)
        }
        let t0 = ContinuousClock.now
        let j = json(await a.handle(ControlRequest(method: "GET", path: "/status", query: ["wait": "5", "since": "1"])))
        #expect(ContinuousClock.now - t0 < .seconds(3))
        #expect(j["status"] as? String == "done")
        #expect(j["runId"] as? Int == 2)
    }

    @Test func statusLongPollTimesOutWithLatest() async {
        await log.record(kind: .send, status: "error", message: "PC not reachable (wired)")
        let t0 = ContinuousClock.now
        let j = json(await api().handle(ControlRequest(method: "GET", path: "/status", query: ["wait": "0.3", "since": "1"])))
        #expect(ContinuousClock.now - t0 >= .milliseconds(250))
        #expect(j["runId"] as? Int == 1)
        #expect(j["status"] as? String == "error")
        #expect(j["message"] as? String == "PC not reachable (wired)")
    }

    @Test func statusSinceOlderReturnsImmediately() async {
        await log.record(kind: .send, status: "sent")
        await log.record(kind: .receive, status: "done")
        let t0 = ContinuousClock.now
        let j = json(await api().handle(ControlRequest(method: "GET", path: "/status", query: ["wait": "10", "since": "1"])))
        #expect(ContinuousClock.now - t0 < .seconds(1))
        #expect(j["runId"] as? Int == 2)
    }

    // MARK: wait

    @Test func waitAnswersWhenTheTaggedRunFinishes() async {
        let a = api()
        let l = log
        Task {
            try? await Task.sleep(for: .milliseconds(100))
            await l.record(kind: .send, status: "sent", tag: "other")
            try? await Task.sleep(for: .milliseconds(100))
            await l.record(kind: .send, status: "sent-full-fidelity", mode: .wireless, items: 2, tag: "r1")
        }
        let t0 = ContinuousClock.now
        let j = json(await a.handle(ControlRequest(method: "GET", path: "/wait", query: ["run": "r1"])))
        #expect(ContinuousClock.now - t0 >= .milliseconds(180))
        #expect(ContinuousClock.now - t0 < .seconds(3))
        #expect(j["status"] as? String == "sent")
        #expect(j["items"] as? Int == 2)
    }

    @Test func waitReturnsAFinishedRunAtOnce() async {
        await log.record(kind: .receive, status: "done", tag: "r2")
        await log.record(kind: .send, status: "sent")
        let t0 = ContinuousClock.now
        let j = json(await api().handle(ControlRequest(method: "GET", path: "/wait", query: ["run": "r2"])))
        #expect(ContinuousClock.now - t0 < .seconds(1))
        #expect(j["status"] as? String == "done")
    }

    @Test func waitTimesOutAndNeedsARun() async {
        let a = api()
        let j = json(await a.handle(ControlRequest(method: "GET", path: "/wait", query: ["run": "r3", "timeout": "0.2"])))
        #expect(j["status"] as? String == "error")
        #expect(j["error"] as? String == "timeout")
        let missing = json(await a.handle(ControlRequest(method: "GET", path: "/wait")))
        #expect(missing["error"] as? String == "bad_request")
    }

    // MARK: bridge-status

    @Test func bridgeStatusReachable() async {
        router.statusResult = BridgeStatusResult(reachable: true, mode: .wired, pcName: "DESKTOP-1", protocol: 2,
                                                 capabilities: ["send", "receive"])
        let j = json(await api().handle(ControlRequest(method: "GET", path: "/bridge-status")))
        #expect(j["status"] as? String == "ok")
        #expect(j["reachable"] as? Bool == true)
        #expect(j["mode"] as? String == "wired")
        #expect(j["pcName"] as? String == "DESKTOP-1")
        #expect(j["protocol"] as? Int == 2)
        #expect(j["capabilities"] as? [String] == ["send", "receive"])
    }

    @Test func bridgeStatusUnreachableAndBusy() async {
        let a = api()
        let j = json(await a.handle(ControlRequest(method: "GET", path: "/bridge-status")))
        #expect(j["status"] as? String == "error")
        #expect(j["error"] as? String == "no_pc")
        #expect(j["reachable"] as? Bool == false)
        #expect(j["message"] as? String == "PC not reachable (wired)")
        router.statusResult = BridgeStatusResult(reachable: false, message: RouterError.busy.message)
        #expect(json(await a.handle(ControlRequest(method: "GET", path: "/bridge-status")))["error"] as? String == "busy")
    }

    // MARK: request errors

    @Test func parseErrorsMapToReplies() {
        func j(_ e: Error) -> [String: Any] { json(ControlAPI.errorResponse(for: e)) }
        #expect(j(MultipartError.tooLarge)["error"] as? String == "too_large")
        #expect(j(HTTPParseError.bodyTooLarge)["message"] as? String == "Clipboard is too large")
        #expect(j(HTTPParseError.truncated)["error"] as? String == "bad_request")
        #expect(ControlAPI.errorResponse(for: HTTPParseError.truncated).status == 200)
    }

    @Test func urlDetection() {
        #expect(ItemMapping.isSingleAbsoluteURL("https://example.com"))
        #expect(ItemMapping.isSingleAbsoluteURL("mailto:a@b.c"))
        #expect(!ItemMapping.isSingleAbsoluteURL(" mailto:a@b.c\n"))  // whitespace keeps it text, exactly as copied
        #expect(!ItemMapping.isSingleAbsoluteURL("see https://example.com"))
        #expect(!ItemMapping.isSingleAbsoluteURL("example.com"))
        #expect(!ItemMapping.isSingleAbsoluteURL("note: hi"))
        #expect(!ItemMapping.isSingleAbsoluteURL(""))
    }

    @Test func utiMapping() {
        #expect(ItemMapping.uti(contentType: "image/jpeg; q=1", filename: nil) == UTI.jpeg)
        #expect(ItemMapping.uti(contentType: "application/octet-stream", filename: "a.HEIC") == "public.heic")
        #expect(ItemMapping.uti(contentType: nil, filename: nil) == UTI.data)
        #expect(ItemMapping.mime(forUTI: UTI.jpeg) == "image/jpeg")
        #expect(ItemMapping.mime(forUTI: UTI.rtf) == "text/rtf")
        #expect(ItemMapping.mime(forUTI: "x.y") == "application/octet-stream")
    }

    @Test func runLogKeepsFifty() async {
        let l = RunLog()
        for _ in 0..<60 { await l.record(kind: .send, status: "sent") }
        let all = await l.all()
        #expect(all.count == 50)
        #expect(all.first?.id == 11)
        #expect(all.last?.id == 60)
        let restored = RunLog(records: all)
        #expect(await restored.record(kind: .send, status: "sent").id == 61)
    }
}
