import CryptoKit
import NiruxCore
import XCTest
@testable import NiruxPhoneModel

@MainActor
final class PhoneDirectTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let server = DirectServer()
    private let target = UUID()

    private func list() throws -> TaskList {
        let phone = NiruxCloud.PairedPhone(.init(
            server: URL(string: "https://example.invalid")!, device: "phone", secret: "unused",
            token: .init(clientID: "test", clientSecret: "test")
        ))
        let token = try JSONDecoder().decode(NiruxCloud.DeviceToken.self, from: Data(DirectServer.token.utf8))
        let link = PhoneLink(phone, key: P256.Signing.PrivateKey(), token: token, transport: { [server] in try await server.answer($0) })
        let list = TaskList(link: link) { _ in XCTFail("Unexpected unpair") }
        list.notes.restore(phone, in: files())
        return list
    }

    private func files() -> NoteFiles {
        NoteFiles(root: root, defaults: UserDefaults(suiteName: root.lastPathComponent)!, protection: [])
    }

    private func row(_ id: String = "a", mode: String = "send", wanted: String = "mac", agent: String = "codex") -> String {
        #"""
        {"id":"\#(id)","title":"Test","owner":"mac","wanted":"\#(wanted)","agent":"\#(agent)",
         "directMessagesV1":{"target":"\#(target)","mode":"\#(mode)","seenAt":"2020-01-01T00:00:00.000Z"}}
        """#
    }

    private func stage(_ list: TaskList, in task: String = "a", photos: Int = 0) throws -> NiruxCloud.DirectMessage {
        let images = try (0..<photos).map { _ in try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([1]))) }
        list.notes.value.edit("OK", in: task)
        list.notes.attach(images, in: task, wait: nil)
        let message = NiruxCloud.DirectMessage(id: UUID(), to: .init(target: target, mode: .send), text: "OK", images: images.map(\.id))
        XCTAssertTrue(list.notes.value.stage(message, in: task))
        return message
    }

    private func load(_ list: TaskList, rows: [String]) async throws {
        server.rows = rows
        await list.load()
        try await waitUntil("outbox settled") { list.sendingDirect.isEmpty }
    }

    func testWaitingLetterOnlyUploadsToItsOriginalAuthorizedConversation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        defer { list.notes.finishSaving() }
        let message = try stage(list, photos: 1)
        let other = row().replacingOccurrences(of: target.uuidString, with: UUID().uuidString)
        let lead = row().replacingOccurrences(of: #""title":"Test""#, with: #""title":"Test","role":{"kind":"lead"}"#)
        let legacy = row().replacingOccurrences(of: "directMessagesV1", with: "legacy")
        for rows in [[], ["{}"], [row("b")], [other], [legacy], [lead], [row(mode: "resume")], [row(wanted: "cloud")], [row(agent: "other")]] {
            try await load(list, rows: rows)
            XCTAssertTrue(server.requests.isEmpty)
            XCTAssertEqual(list.notes.value.letters.first?.message, message)
            guard case .held = list.directProblem(message.id) else { return XCTFail("Missing explanation") }
        }
        try await load(list, rows: [row()])
        XCTAssertEqual(server.requests, [.upload(message.images[0]), .send(message.id)])
        XCTAssertNil(list.directProblem(message.id))
    }

    func testRemovalOrCancellationDuringFirstUploadStopsTheSecondAndThePost() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for cancel in [false, true] {
            let list = try list()
            let message = try stage(list, photos: 2)
            server.requests = []
            server.onUpload = {
                self.server.rows = []
                await list.load()
                if cancel { list.cancelDirect(message.id) }
            }
            try await load(list, rows: [row()])
            let first = DirectServer.Request.upload(message.images[0])
            XCTAssertEqual(server.requests, cancel ? [first, .cancel(message.id)] : [first])
            XCTAssertEqual(list.notes.value.letters.first?.phase, cancel ? .recorded(.cancelled) : .local)
            list.notes.erase()
        }
    }

    func testAReauthenticationCannotReplayAnUploadAfterCancellation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        defer { list.notes.finishSaving() }
        let message = try stage(list, photos: 1)
        server.onUpload = { list.cancelDirect(message.id) }
        server.expireToken = true
        try await load(list, rows: [row()])
        XCTAssertEqual(server.renewals, 1)
        XCTAssertEqual(server.requests, [.upload(message.images[0]), .cancel(message.id)])
        XCTAssertEqual(list.notes.value.letters.first?.phase, .recorded(.cancelled))
    }

    func testUnpairDuringTheUploadPreventsThePost() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        let message = try stage(list, photos: 1)
        server.onUpload = { list.notes.erase() }
        try await load(list, rows: [row()])
        XCTAssertEqual(server.requests, [.upload(message.images[0])])
        XCTAssertTrue(list.notes.value.letters.isEmpty)
    }

    func testUnpairDuringLegacyPhotoUploadStopsRetriesRemainingImagesAndCommands() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let question = NiruxCloud.Wait(id: "w", ask: .reply(said: "Ready?"), answered: false)
        let photos = try (0..<2).map { _ in try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([1]))) }
        for target in [TaskList.ReplyTarget.message, .wait(question)] {
            for count in [1, 2] {
                for expired in [false, true] {
                    let list = try list()
                    let owner = if case .message = target { "cloud" } else { "mac" }
                    try await load(list, rows: [#"{"id":"a","title":"A","owner":"\#(owner)","wanted":"\#(owner)"}"#])
                    let task = try XCTUnwrap(list.tasks.first)
                    server.requests = []
                    server.expireToken = expired
                    server.onUpload = { list.forget() }
                    let failure = await list.reply("OK", pictures: Array(photos.prefix(count)), to: task, target: target) { [question] }
                    XCTAssertNotNil(failure)
                    let again = await list.reply("OK", pictures: [], to: task, target: target) { [question] }
                    XCTAssertNotNil(again)
                    XCTAssertEqual(server.requests, [.upload(photos[0].id)])
                    XCTAssertEqual(server.renewals, 0)
                    XCTAssertTrue(list.tasks.isEmpty)
                }
            }
        }
    }

    func testMissingOrDamagedPictureIsLocalToItsLetterAndDraft() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for damage in [false, true] {
            server.requests = []
            let first = try list()
            let a = try stage(first, photos: 2)
            first.notes.value.attach(a.images, in: "a", wait: "question")
            first.notes.finishSaving()
            let folder = files().file(for: first.link.phone).appendingPathExtension("images")
            let broken = folder.appending(path: a.images[1].uuidString)
            if damage { try Data("broken".utf8).write(to: broken) } else { try FileManager.default.removeItem(at: broken) }
            let second = try list()
            XCTAssertNil(second.notes.failure)
            XCTAssertEqual(second.notes.missing(a.images), [a.images[1]])
            let b = try stage(second, in: "b")
            try await load(second, rows: [row(), row("b")])
            XCTAssertEqual(server.requests, [.send(b.id)])
            guard case .held = second.directProblem(a.id) else { return XCTFail("Missing attachment warning") }
            XCTAssertNil(second.directProblem(b.id))
            second.notes.finishSaving()
            let restored = try list()
            XCTAssertEqual(restored.notes.value.letters.map(\.phase), [.local, .recorded(.queued)])
            XCTAssertEqual(restored.notes.value.letters.last?.message, b)
            XCTAssertEqual(restored.notes.value.pictures("a", wait: "question"), a.images)
            restored.notes.erase()
        }
    }

    func testLostCancellationReleasesOnlyUnsharedPhotosOnceConfirmedWithoutAJournal() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        let message = try stage(list, photos: 2)
        list.notes.value.attach([message.images[0]], in: "b")
        server.offline = true
        list.cancelDirect(message.id)
        try await waitUntil("lost cancellation") { list.sendingDirect.isEmpty }
        let folder = files().file(for: list.link.phone).appendingPathExtension("images")
        list.notes.finishSaving()
        XCTAssertNotNil(list.directProblem(message.id))
        XCTAssertEqual(list.notes.pictures(message.images).count, 2)
        let again = try self.list()
        server.offline = false
        try await load(again, rows: [row("b")])
        XCTAssertEqual(server.requests, [.cancel(message.id), .cancel(message.id)])
        XCTAssertNil(again.directProblem(message.id))
        again.notes.finishSaving()
        let restored = try self.list()
        let letter = try XCTUnwrap(restored.notes.value.letters.first)
        XCTAssertEqual(letter.id, message.id)
        XCTAssertEqual(letter.phase, .recorded(.cancelled))
        XCTAssertNil(letter.message)
        XCTAssertEqual(restored.notes.value.imageIDs, [message.images[0]])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [message.images[0].uuidString])
        restored.notes.erase()
    }

    func testSendAndCancelOutagesAreExplainedOnlyOnTheAffectedUUID() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        defer { list.notes.finishSaving() }
        let a = try stage(list)
        let b = try stage(list)
        server.offline = true
        try await load(list, rows: [row()])
        guard case .retry(let send) = list.directProblem(a.id) else { return XCTFail("Missing send failure") }
        XCTAssertNil(list.directProblem(b.id))
        list.retryDirect(a.id)
        try await waitUntil("still offline") { list.sendingDirect.isEmpty }
        list.cancelDirect(a.id)
        try await waitUntil("cancel offline") { list.sendingDirect.isEmpty }
        guard case .retry(let cancel) = list.directProblem(a.id) else { return XCTFail("Missing cancellation failure") }
        XCTAssertNotEqual(send, cancel)
        XCTAssertNil(list.directProblem(b.id))
        server.offline = false
        server.cancellation = .uncertain
        list.retryDirect(a.id)
        try await waitUntil("confirmed cancellation outcome") { list.sendingDirect.isEmpty }
        XCTAssertNil(list.directProblem(a.id))
        XCTAssertEqual(list.notes.value.letters.map(\.phase), [.recorded(.uncertain), .recorded(.queued)])
        list.retryDirect(a.id)
        list.cancelDirect(a.id)
        XCTAssertTrue(list.sendingDirect.isEmpty)
        XCTAssertEqual(server.requests, [.send(a.id), .send(a.id), .cancel(a.id), .cancel(a.id), .send(b.id)])
    }
}

@MainActor
private final class DirectServer {
    enum Request: Equatable { case upload(UUID), send(UUID), cancel(UUID), command }
    static let token = #"{"token":"test","expiresAt":"2099-12-10T11:00:00.000Z"}"#
    var rows: [String] = []
    var requests: [Request] = []
    var onUpload: (() async -> Void)?
    var expireToken = false
    var renewals = 0
    var offline = false
    var cancellation = NiruxCloud.DirectReceipt.State.cancelled

    func answer(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        func response(_ text: String, _ status: Int = 200) -> (Data, URLResponse) {
            (Data(text.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        if request.httpMethod == "PUT" {
            requests.append(.upload(try XCTUnwrap(UUID(uuidString: url.lastPathComponent))))
            let action = onUpload
            onUpload = nil
            await action?()
            if expireToken {
                expireToken = false
                return response(#"{"error":"expired"}"#, 401)
            }
            return response("")
        }
        switch url.lastPathComponent {
        case "tasks": return response("[" + rows.joined(separator: ",") + "]")
        case "journal": return response("[]")
        case "commands":
            requests.append(.command)
            return response(#"{"seq":1,"type":"message","data":{"from":"user","text":"OK"}}"#)
        case "challenge": return response(#"{"challenge":"c1","expiresAt":"x"}"#)
        case "token":
            renewals += 1
            return response(Self.token)
        case "direct":
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
            let message = body["message"] as? [String: Any]
            let id = try XCTUnwrap(((message ?? body)["id"] as? String).flatMap(UUID.init(uuidString:)))
            requests.append(message == nil ? .cancel(id) : .send(id))
            if offline { throw URLError(.notConnectedToInternet) }
            let state = message == nil ? cancellation : .queued
            return response(#"{"id":"\#(id)","state":"\#(state.rawValue)"}"#)
        default: throw URLError(.badURL)
        }
    }
}
