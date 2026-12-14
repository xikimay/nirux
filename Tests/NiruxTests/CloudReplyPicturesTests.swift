import XCTest
@testable import Nirux

final class CloudReplyPicturesTests: XCTestCase {
    @MainActor
    func testTheWholeCaptionSurvivesBothDeliveryPathsOrNeitherTakesIt() async throws {
        let client = NiruxCloudClient(
            server: URL(string: "https://nirux.example.com")!, token: .init(clientID: "test", clientSecret: "test")
        ) { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!
            return (Data([1]), response)
        }
        let limit = NiruxCloud.Picture.maxCaption
        let temporary = FileManager.default.temporaryDirectory
        let long = temporary.appending(path: String(repeating: "directory/", count: 40))
        for (count, root) in [(1, temporary), (4, temporary), (4, long)] {
            let ids = (0..<count).map { _ in UUID() }
            let files = try await CloudReplyPictures.fetch(ids, task: "task_1", client: client, under: root, fallback: temporary)
            let folder = try XCTUnwrap(files.first?.deletingLastPathComponent())
            defer { try? FileManager.default.removeItem(at: folder) }
            let ready = CloudReplyPictures.ready(9, files)
            func prompt(_ text: String) -> String? {
                CloudReplyPictures.prompt(.init(seq: 9, stop: "w", reply: .text(text, images: ids)), pictures: ready)
            }
            for length in [7_517, limit] {
                let end = "🧭 👩🏽‍💻 e\u{301} FIN"
                let caption = String(repeating: "界", count: length - end.unicodeScalars.count) + end
                let full = try XCTUnwrap(prompt(caption))
                let claude = try XCTUnwrap(TypedPromptSanitizer.bracketedPaste(for: full))
                let codex = try XCTUnwrap(TypedPromptSanitizer.sanitize(full))
                XCTAssertTrue(claude.hasSuffix(caption + "\u{1B}[201~"))
                XCTAssertTrue(codex.hasSuffix(caption))
                XCTAssertTrue(files.allSatisfy { full.contains($0.lastPathComponent) })
            }
            let tooLong = String(repeating: "界", count: limit) + "!"
            XCTAssertFalse(NiruxCloud.Picture.captionFits(tooLong))
            XCTAssertNil(prompt(tooLong))
            XCTAssertFalse(ready.needsFetch(9, now: Date()))
            try FileManager.default.removeItem(at: files[count - 1])
            XCTAssertTrue(ready.needsFetch(9, now: Date()))
            XCTAssertNil(prompt("open all"))
        }
    }
}
