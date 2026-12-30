import CryptoKit
import NiruxCore
import XCTest
@testable import NiruxPhoneModel

@MainActor
final class PhoneDirectTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let server = DirectServer()
    private let target = UUID()

    private func list(
        host: String = "example.invalid", device: String = "phone", gone: @escaping (String?) -> Void = { _ in XCTFail("Unexpected unpair") }
    ) throws -> TaskList {
        let phone = NiruxCloud.PairedPhone(.init(
            server: URL(string: "https://\(host)")!, device: device, secret: "unused",
            token: .init(clientID: "test", clientSecret: "test")
        ))
        let token = try JSONDecoder().decode(NiruxCloud.DeviceToken.self, from: Data(DirectServer.token.utf8))
        let link = PhoneLink(phone, key: P256.Signing.PrivateKey(), token: token, transport: { [server] in try await server.answer($0) })
        let list = TaskList(link: link, gone: gone)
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
        let stopped = row().replacingOccurrences(of: #""title":"Test""#, with: #""title":"Test","status":"stopped""#)
        for rows in [[], ["{}"], [row("b")], [other], [legacy], [lead], [stopped], [row(mode: "resume")], [row(wanted: "cloud")], [row(agent: "other")]] {
            try await load(list, rows: rows)
            XCTAssertTrue(server.requests.isEmpty)
            XCTAssertEqual(list.notes.value.letters.first?.message, message)
            guard case .held = list.directProblem(message.id) else { return XCTFail("Missing explanation") }
        }
        try await load(list, rows: [row()])
        XCTAssertEqual(server.requests, [.upload(message.images[0]), .send(message.id)])
        XCTAssertNil(list.directProblem(message.id))
    }

    func testAServerTooOldForImagesGetsNoneUntilItsUpdate() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        defer { list.notes.finishSaving() }
        let photo = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([1])))
        server.version = 6
        try await load(list, rows: [row()])
        XCTAssertFalse(list.serverTakesImages)
        let task = try XCTUnwrap(list.tasks.first)
        let refusal = await list.reply("Look", pictures: [photo], to: task, target: .message) { [] }
        XCTAssertEqual(refusal, "Update Nirux Cloud on your server to attach images.")
        XCTAssertTrue(server.requests.isEmpty)
        server.version = 7
        try await load(list, rows: [row()])
        let failure = await list.reply("Look", pictures: [photo], to: task, target: .message) { [] }
        XCTAssertNil(failure)
        XCTAssertEqual(server.requests, [.upload(photo.id), .command])
    }

    func testAMessageLeavesForAnAntigravityThread() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        defer { list.notes.finishSaving() }
        let message = try stage(list)
        try await load(list, rows: [row(agent: "agy")])
        XCTAssertEqual(server.requests, [.send(message.id)])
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

    func testDeclinedMessageBecomesASeparateDraftAndOnlyAnExplicitSendUsesANewUUID() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try list()
        let original = try stage(first, photos: 1)
        server.delivery = .refused
        try await load(first, rows: [row()])
        XCTAssertEqual(server.requests, [.upload(original.images[0]), .send(original.id)])
        server.requests = []
        let existing = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([2])))
        first.notes.value.edit("Unsent", in: "a")
        first.notes.attach([existing], in: "a", wait: nil)
        first.notes.value.edit("Answer", in: "a", wait: "question")
        first.notes.value.attach(original.images, in: "a", wait: "question")
        let action = first.localMessage(original.id, in: "a")
        XCTAssertTrue(first.resolve(action, action: .recover))
        XCTAssertFalse(first.resolve(action, action: .recover))
        XCTAssertTrue(ThreadHistory([]).lines([], including: first.notes.value.letters).isEmpty)
        first.notes.finishSaving()

        let restored = try list()
        defer { restored.notes.finishSaving() }
        let changed = row().replacingOccurrences(of: target.uuidString, with: UUID().uuidString)
        let message = restored.localMessage(original.id, in: "a")
        for rows in [[changed], [row(mode: "resume")], [row(wanted: "cloud")]] {
            try await load(restored, rows: rows)
            let draft = try XCTUnwrap(restored.recovered(message))
            XCTAssertNil(restored.recoveredTarget(message))
            XCTAssertNotNil(restored.sendDraft(message, draft: draft))
        }
        try await load(restored, rows: [row()])
        let draft = try XCTUnwrap(restored.recovered(message))
        XCTAssertEqual(draft.text, original.text)
        XCTAssertEqual(draft.images, original.images)
        XCTAssertNil(restored.recovered(action))
        restored.notes.value.received(.init(original.id, .queued), in: "a")
        restored.retryDirect(original.id)
        XCTAssertTrue(restored.sendingDirect.isEmpty)
        XCTAssertTrue(server.requests.isEmpty)
        XCTAssertEqual(restored.notes.value.text("a", wait: "question"), "Answer")
        XCTAssertEqual(restored.notes.value.pictures("a", wait: "question"), original.images)
        restored.notes.value.editRecovered(draft, text: "edited", images: draft.images)
        XCTAssertNotNil(restored.sendDraft(message, draft: draft))
        let edited = try XCTUnwrap(restored.recovered(message))
        server.delivery = .queued
        XCTAssertNil(restored.sendDraft(message, draft: edited))
        XCTAssertNotNil(restored.sendDraft(message, draft: edited))
        try await waitUntil("new submission recorded") { restored.sendingDirect.isEmpty }
        let fresh = try XCTUnwrap(restored.notes.value.letters.last?.message)
        XCTAssertNotEqual(fresh.id, original.id)
        XCTAssertEqual(fresh.text, edited.text)
        XCTAssertEqual(server.requests, [.upload(original.images[0]), .send(fresh.id)])
        XCTAssertEqual(restored.notes.value.text("a"), "Unsent")
        XCTAssertEqual(restored.notes.value.pictures("a"), [existing.id])
        XCTAssertTrue(restored.notes.value.recoveredDrafts.isEmpty)
    }

    func testLocalDeletionPreservesSharedPhotoAndTerminalReceiptThroughRestart() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try list()
        let original = try stage(source, photos: 2)
        source.notes.value.attach([original.images[0]], in: "b")
        source.notes.value.received(.init(original.id, .refused), in: "a")
        try await load(source, rows: [row(), row("b")])
        let url = files().file(for: source.link.phone)
        let folder = url.appendingPathExtension("images")
        let message = source.localMessage(original.id, in: "a")
        XCTAssertTrue(source.resolve(message, action: .delete))
        XCTAssertFalse(source.resolve(message, action: .recover))
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains(original.text))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [original.images[0].uuidString])
        let restored = try list()
        defer { restored.notes.finishSaving() }
        try await load(restored, rows: [row(), row("b")])
        restored.notes.value.received(.init(original.id, .refused), in: "a")
        XCTAssertNil(restored.notes.value.letters.first?.message)
        XCTAssertEqual(restored.notes.value.letters.first?.phase, .recorded(.refused))
        XCTAssertEqual(restored.notes.pictures(original.images).map(\.id), [original.images[0]])
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testRecoveryDoesNotCrossTaskServerDeviceOrRevocation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try list()
        let original = try stage(first, photos: 1)
        first.notes.value.received(.init(original.id, .refused), in: "a")
        let message = first.localMessage(original.id, in: "a")
        try await load(first, rows: [row(), row("b")])
        XCTAssertFalse(first.resolve(first.localMessage(original.id, in: "b"), action: .delete))
        for other in [try list(host: "other.invalid"), try list(device: "other")] {
            other.notes.value = first.notes.value
            try await load(other, rows: [row(), row("b")])
            XCTAssertFalse(other.resolve(message, action: .delete))
            XCTAssertEqual(other.notes.value.letters.first?.message, original)
            other.forget()
        }
        XCTAssertTrue(first.resolve(message, action: .recover))
        let draft = try XCTUnwrap(first.recovered(message))
        first.forget()
        XCTAssertNil(first.recovered(message))
        XCTAssertFalse(first.discardDraft(message))
        XCTAssertNotNil(first.sendDraft(message, draft: draft))
        XCTAssertTrue(server.requests.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files().file(for: first.link.phone).path))
    }

    func testMissingPhotoAndFailedCommitLeaveRefusalRecoverable() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try list()
        let original = try stage(source, photos: 2)
        source.notes.value.received(.init(original.id, .refused), in: "a")
        source.notes.finishSaving()
        let url = files().file(for: source.link.phone)
        let folder = url.appendingPathExtension("images")
        let manager = FileManager.default
        try manager.removeItem(at: folder.appending(path: original.images[0].uuidString))
        let restored = try list()
        defer { restored.notes.finishSaving() }
        try await load(restored, rows: [row()])
        let message = restored.localMessage(original.id, in: "a")
        let backup = url.appendingPathExtension("saved")
        try manager.moveItem(at: url, to: backup)
        try manager.createDirectory(at: url, withIntermediateDirectories: false)
        for choice in [PhoneNotes.RefusalAction.delete, .recover] {
            XCTAssertFalse(restored.resolve(message, action: choice))
            XCTAssertNotNil(restored.notes.failure)
            XCTAssertEqual(restored.notes.value.letters.first?.message, original)
            XCTAssertNil(restored.recovered(message))
        }
        try manager.removeItem(at: url)
        try manager.moveItem(at: backup, to: url)
        XCTAssertTrue(restored.resolve(message, action: .recover))
        let draft = try XCTUnwrap(restored.recovered(message))
        XCTAssertNil(restored.notes.failure)
        XCTAssertEqual(restored.notes.missing(draft.images), [original.images[0]])
        XCTAssertNotNil(restored.sendDraft(message, draft: draft))
        XCTAssertTrue(restored.discardDraft(message))
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: folder.path), [])
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testSwitchAwayAndBackInvalidatesCheckpointAndStaleRefusalActions() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        let original = try stage(list, photos: 1)
        list.notes.value.received(.init(original.id, .refused), in: "a")
        try await load(list, rows: [row()])
        let action = list.localMessage(original.id, in: "a")
        list.notes.setActive(true)
        XCTAssertTrue(list.notes.isActive(action.activation))
        list.notes.setActive(false)
        list.notes.setActive(true)
        XCTAssertFalse(list.resolve(action, action: .delete))
        XCTAssertFalse(list.resolve(action, action: .recover))
        let current = list.localMessage(original.id, in: "a")
        XCTAssertTrue(list.resolve(current, action: .recover))
        let draft = try XCTUnwrap(list.recovered(current))
        list.notes.setActive(false)
        list.notes.setActive(true)
        XCTAssertNotNil(list.sendDraft(current, draft: draft))
        XCTAssertFalse(list.discardDraft(current))
        XCTAssertTrue(server.requests.isEmpty)
        list.notes.finishSaving()

        let queue = DispatchQueue(label: "test.suspended.checkpoint")
        let notes = LocalNotes(saves: queue)
        notes.restore(list.link.phone, in: files())
        queue.suspend()
        Task { @MainActor in
            notes.setActive(false)
            notes.setActive(true)
            queue.resume()
        }
        let saved = await notes.checkpoint()
        XCTAssertFalse(saved)
        XCTAssertEqual(notes.value.recoveredDrafts, [draft])
        notes.erase()
        notes.setActive(true)
        notes.value = list.notes.value
        XCTAssertNil(notes.activation)
        XCTAssertEqual(notes.value, PhoneNotes())
        XCTAssertTrue(notes.pictures(draft.images).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files().file(for: list.link.phone).path))
    }

    func testSwitchAwayAndBackDuringUploadStopsTheGestureEvenIfTheTokenExpires() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for expired in [false, true] {
            let list = try list()
            let message = try stage(list, photos: 2)
            server.requests = []
            server.expireToken = expired
            server.onUpload = {
                list.notes.setActive(false)
                list.notes.setActive(true)
            }
            try await load(list, rows: [row()])
            XCTAssertEqual(server.requests, [.upload(message.images[0])])
            XCTAssertEqual(server.renewals, 0)
            XCTAssertEqual(list.notes.value.letters.first?.phase, .local)
            XCTAssertNil(list.directProblem(message.id))
            list.forget()
        }
    }

    func testPhotoPreparationKeepsTheOriginalActivationEvenWhenThePairingReturns() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try list()
        defer { source.notes.finishSaving() }
        let photo = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([2])))
        let token = source.notes.activation
        let attach = { (photo: NiruxCloud.Picture) in source.notes.attach([photo], in: "a", wait: nil) }
        do {
            try await source.notes.addPhoto(for: token) {
                await Task { @MainActor in
                    source.notes.setActive(false)
                    source.notes.setActive(true)
                }.value
                return photo
            } attach: { attach($0) }
            XCTFail("The stale selection completed")
        } catch is CancellationError {}
        XCTAssertTrue(source.notes.value.pictures("a").isEmpty)
        try await source.notes.addPhoto(for: source.notes.activation, prepare: { photo }, attach: attach)
        XCTAssertEqual(source.notes.value.pictures("a"), [photo.id])
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testRevocationDuringPostErasesOnlyTheOriginEvenAfterSwitchingAway() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for removedHere in [true, false] {
            var revoked = false
            let source = try list { _ in revoked = true }
            let other = try list(device: "alternate")
            let a = try stage(source, photos: 1)
            let b = try stage(other)
            server.requests = []
            server.revoked = !removedHere
            server.delivery = .refused
            server.onSend = {
                source.notes.setActive(false)
                if removedHere { source.forget() }
            }
            try await load(source, rows: [row()])
            XCTAssertEqual(server.requests, [.upload(a.images[0]), .send(a.id)])
            XCTAssertEqual(revoked, !removedHere)
            XCTAssertEqual(source.notes.value, PhoneNotes())
            XCTAssertNil(source.notes.activation)
            let url = files().file(for: source.link.phone)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathExtension("images").path))
            XCTAssertEqual(other.notes.value.letters.first?.message, b)
            other.forget()
        }
    }

    func testSwitchDuringPostKeepsOnlyTheOriginalReceiptAndDoesNotAdvanceTheQueue() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try list()
        let other = try list(device: "alternate")
        defer { source.notes.finishSaving(); other.notes.finishSaving() }
        let a = try stage(source)
        let b = try stage(source)
        other.notes.value = source.notes.value
        server.delivery = .uncertain
        server.onSend = {
            source.notes.setActive(false)
            source.notes.setActive(true)
        }
        try await load(source, rows: [row()])
        XCTAssertEqual(server.requests, [.send(a.id)])
        XCTAssertEqual(source.notes.value.letters.map(\.phase), [.recorded(.uncertain), .local])
        XCTAssertEqual(other.notes.value.letters.map(\.phase), [.local, .local])
        XCTAssertEqual(source.notes.value.nextLetter("a")?.id, b.id)
        let message = source.localMessage(a.id, in: "a")
        XCTAssertFalse(source.resolve(message, action: .recover))
        XCTAssertFalse(source.resolve(message, action: .delete))
    }
}

@MainActor
private final class DirectServer {
    enum Request: Equatable { case upload(UUID), send(UUID), cancel(UUID), command }
    static let token = #"{"token":"test","expiresAt":"2099-12-10T11:00:00.000Z"}"#
    var rows: [String] = []
    var requests: [Request] = []
    var onUpload: (() async -> Void)?
    var onSend: (() -> Void)?
    var expireToken = false
    var revoked = false
    var renewals = 0
    var offline = false
    var cancellation = NiruxCloud.DirectReceipt.State.cancelled
    var delivery = NiruxCloud.DirectReceipt.State.queued
    var version = 7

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
        case "protocol": return response(#"{"version":\#(version)}"#)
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
            onSend?()
            onSend = nil
            if revoked { return response(#"{"error":"this device is not allowed"}"#, 409) }
            if offline { throw URLError(.notConnectedToInternet) }
            let state = message == nil ? cancellation : delivery
            return response(#"{"id":"\#(id)","state":"\#(state.rawValue)"}"#)
        default: throw URLError(.badURL)
        }
    }
}
