import Foundation
import Testing
@testable import ClipBridgeKit

struct LocalHTTPFileNamesTests {
    @Test func separatorsAndControlsBecomeUnderscores() {
        #expect(FileNames.wireSafe("Example: Domain / Page \\ x") == "Example: Domain _ Page _ x")
        #expect(FileNames.wireSafe("a\u{0}b\tc\u{7F}") == "a_b_c_")
    }

    @Test func legacyPasteboardNamesAreNotWireUTIs() {
        #expect(!FileNames.isWireUTI("Apple Web Archive pasteboard type"))
        #expect(!FileNames.isWireUTI("iOS rich content paste pasteboard type"))
        #expect(!FileNames.isWireUTI(""))
        #expect(FileNames.isWireUTI("com.apple.webarchive"))
        #expect(FileNames.isWireUTI(UTI.html))
    }

    @Test func safariRichCopyKeepsOnlyUsefulReps() {
        // the type list of a real Safari copy, minus the ones skipped earlier
        let utis = ["com.apple.webarchive", "public.rtf", "public.html", "public.utf8-plain-text",
                    "NSStringPboardType", "com.apple.WebKit.custom-pasteboard-data",
                    "public.utf16-external-plain-text", "com.apple.traditional-mac-plain-text"]
        let reps = utis.map { ClipRepresentation(uti: $0, data: Data([1])) }
        #expect(FileNames.usefulNativeReps(reps).map(\.uti) == ["public.rtf", "public.html", "public.utf8-plain-text"])
    }

    @Test func fileOnlyItemKeepsEveryRep() {
        let reps = [ClipRepresentation(uti: "com.adobe.pdf", data: Data([1])),
                    ClipRepresentation(uti: "com.example.custom", data: Data([2]))]
        #expect(FileNames.usefulNativeReps(reps) == reps)
    }

    @Test func emptyOrBlankIsNil() {
        #expect(FileNames.wireSafe(nil) == nil)
        #expect(FileNames.wireSafe("   ") == nil)
    }

    @Test func capsAt255Bytes() throws {
        let long = String(repeating: "é", count: 200)  // 400 bytes
        let safe = try #require(FileNames.wireSafe(long))
        #expect(safe.utf8.count <= 255)
        #expect(safe.allSatisfy { $0 == "é" })
    }

    @Test func extensionAddedOnlyWhenMissing() {
        #expect(FileNames.withExtension("report", uti: "com.adobe.pdf") == "report.pdf")
        #expect(FileNames.withExtension("report.pdf", uti: "com.adobe.pdf") == "report.pdf")
        #expect(FileNames.withExtension("blob", uti: "com.example.unknown") == "blob")
    }

    @Test func sanitizedNameEncodesAsValidFrame() throws {
        let name = try #require(FileNames.wireSafe("Page / Title"))
        let items = [ClipItem([ClipRepresentation(uti: "com.adobe.pdf", name: name, data: Data([1]))])]
        var decoder = FrameDecoder(limits: FrameLimits())
        for f in BundleEncoder.frames(for: items) { decoder.append(FrameCodec.encode(f)) }
        while let _ = try decoder.next() {}
    }
}
