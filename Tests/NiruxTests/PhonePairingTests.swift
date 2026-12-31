import CryptoKit
import NiruxCore
import XCTest
@testable import NiruxPhoneModel

@MainActor
final class PhonePairingTests: XCTestCase {
    private let fixture = PairingFixture()

    func testLiveTextNeedsExplicitConfirmationAndKeepsThePairingOnFailure() throws {
        defer { fixture.clean() }
        let legacy = try fixture.installLegacy()
        let phone = fixture.launch()
        let list = try fixture.open(phone)
        let saved = try XCTUnwrap(phone.pairings.saved.first)
        let signer = try P256.Signing.PrivateKey(rawRepresentation: saved.keyData)
        let device = try JSONDecoder().decode(NiruxCloud.Device.self, from: JSONSerialization.data(withJSONObject: [
            "id": saved.phone.device, "state": "approved", "screenKey": signer.point.base64URL, "createdAt": "", "expiresAt": ""
        ]))
        func scan() throws -> String {
            let grant = try XCTUnwrap(LiveScreenGrant(server: saved.phone.server, device: device, installation: UUID(), now: Date()))
            phone.scan()
            XCTAssertTrue(try phone.scanned(grant.code()))
            XCTAssertEqual(phone.stage, .verifyScreen(saved.address))
            return grant.approvalCode
        }
        let approved = try scan()
        XCTAssertNil(list.screenGrant)
        phone.confirmLiveScreen(approved)
        let first = try XCTUnwrap(list.screenGrant?.channel)
        let cancelled = try scan()
        phone.confirmLiveScreen(cancelled == "000000" ? "000001" : "000000")
        XCTAssertEqual(phone.stage, .verifyScreen(saved.address))
        XCTAssertEqual(list.screenGrant?.channel, first)
        XCTAssertEqual(fixture.launch().active?.screenGrant?.channel, first)
        phone.cancel()
        XCTAssertEqual(list.screenGrant?.channel, first)
        let failed = try scan()
        fixture.failWrites = true
        phone.confirmLiveScreen(failed)
        XCTAssertEqual(list.screenGrant?.channel, first)
        XCTAssertEqual(fixture.launch().active?.screenGrant?.channel, first)
        fixture.failWrites = false
        phone.confirmLiveScreen(try scan())
        XCTAssertNotEqual(list.screenGrant?.channel, first)
        phone.removeLiveScreen()
        XCTAssertNil(list.screenGrant)
        XCTAssertNil(fixture.launch().active?.screenGrant)
        XCTAssertEqual(fixture.data, legacy)
        XCTAssertTrue(fixture.requests.isEmpty)
    }

    func testHidingOneReplySurvivesRefreshAndLaunchWithoutSendingOrHidingAPermission() async throws {
        defer { fixture.clean() }
        let (phone, a, b, task) = try await fixture.twoLists()
        let question = try XCTUnwrap(a.digests[task.id]?.question)
        let permission = try XCTUnwrap(a.waits(task).first(where: \.pushesOrMerges))
        a.notes.value.edit("Draft", in: task.id, wait: question.id)
        a.setHidden(true, for: question, in: task)
        a.setHidden(true, for: permission, in: task)
        await a.load()
        XCTAssertEqual(a.requests(task).map(\.wait), [permission])
        XCTAssertTrue(a.needsYou(task))
        XCTAssertFalse(b.isHidden(question, in: task))
        XCTAssertTrue(phone.select(b.link.pairingID))
        XCTAssertTrue(phone.select(a.link.pairingID))
        let restarted = fixture.launch()
        let again = try fixture.open(restarted)
        await again.load()
        XCTAssertTrue(again.isHidden(question, in: task))
        XCTAssertEqual(again.notes.value.text(task.id, wait: question.id), "Draft")
        XCTAssertFalse(again.isHidden(.init(id: question.id, ask: question.ask, answered: false, opened: 4), in: task))
        let ring = try XCTUnwrap(restarted.pairings.ring([
            "pairing": again.link.pairingID, "taskId": task.id, "wait": question.id, "opened": question.opened
        ]))
        let saved = try XCTUnwrap(restarted.pairings.destination(for: ring))
        let answer = try await again.link.answer(.message("Late", answers: question.id), ring: ring,
                                                  hidden: { saved.hides($0, in: task.id) }, current: { true })
        XCTAssertEqual(answer, .closed)
        again.setHidden(false, for: question, in: task)
        XCTAssertEqual(again.requests(task).map(\.wait), [question, permission])
        XCTAssertTrue(fixture.commands.isEmpty)
        XCTAssertTrue(fixture.commandKeys.isEmpty)
    }

    func testInterruptedMigrationAndUnsuccessfulSecondScansKeepTheOriginalKeyAndFiles() async throws {
        defer { fixture.clean() }
        let legacy = try fixture.installLegacy()
        let phone = fixture.launch()
        let first = try fixture.open(phone)
        let session = try XCTUnwrap(first.notes.activation)
        first.notes.value.edit("original", in: fixture.task)
        first.notes.finishSaving()
        phone.scan()
        XCTAssertFalse(phone.scanned("not a QR"))
        phone.cancel()
        phone.scan()
        XCTAssertTrue(phone.scanned(fixture.code("A.invalid:443/", device: "dev_9876543210").url.absoluteString))
        XCTAssertTrue(fixture.requests.isEmpty)
        fixture.claim = "claimed"
        fixture.scanB(phone)
        try await waitUntil("Mac confirmation") { if case .waiting = phone.stage { true } else { false } }
        phone.cancel()
        for state in ["denied", "expired", "approved"] {
            fixture.claim = state
            fixture.failWrites = true
            fixture.scanB(phone)
            try await waitUntil("scan ended") { phone.stage == .ready }
            XCTAssertNotNil(phone.notice)
            XCTAssertTrue(phone.active === first)
            XCTAssertEqual(first.notes.activation, session)
            XCTAssertEqual(fixture.data, legacy)
            XCTAssertEqual(try fixture.open(fixture.launch()).notes.value.text(fixture.task), "original")
        }
        try await waitUntil("discard the unretained key") { fixture.deleted.contains("b.invalid") }
        XCTAssertFalse(fixture.deleted.contains("a.invalid"))
        fixture.failWrites = false
        let restored = fixture.launch()
        try await fixture.addB(restored)
        XCTAssertEqual(restored.pairings.saved.first?.id, first.link.pairingID)
        XCTAssertEqual(fixture.launch().pairings.saved.count, 2)
    }

    func testNamesSpacesFollowsAndPhotosSurviveSelectionRelaunchAndIndependentRemoval() async throws {
        defer { fixture.clean() }
        try fixture.installLegacy()
        let phone = fixture.launch()
        let first = try fixture.open(phone)
        let task = fixture.task
        let imageID = UUID()
        let imageA = try XCTUnwrap(NiruxCloud.Picture(id: imageID, format: .jpeg, bytes: Data([1])))
        let imageB = try XCTUnwrap(NiruxCloud.Picture(id: imageID, format: .jpeg, bytes: Data([2])))
        first.space = "A"
        first.notes.value.edit("A", in: task)
        first.notes.value.toggle(task, through: nil)
        first.notes.attach([imageA], in: task, wait: nil)
        fixture.offline = "a.invalid"
        await first.load()
        XCTAssertNotNil(first.failure)
        try await fixture.addB(phone)
        let second = try fixture.open(phone)
        XCTAssertNil(first.notes.activation)
        let session = try XCTUnwrap(second.notes.activation)
        await second.load()
        XCTAssertEqual(second.tasks.first?.title, "Same task")
        XCTAssertFalse(second.notes.value.follows(task))
        XCTAssertFalse(second.notes.value.hasDraft(task))
        second.space = "B"
        second.notes.value.edit("B", in: task)
        second.notes.attach([imageB], in: task, wait: nil)
        for item in phone.pairings.saved { phone.rename(item.id, to: "Studio") }
        let a = try XCTUnwrap(phone.pairings.saved.first)
        let b = try XCTUnwrap(phone.pairings.saved.last)
        XCTAssertNotEqual(phone.pairings.label(for: a), phone.pairings.label(for: b))
        XCTAssertTrue(phone.select(b.id))
        XCTAssertEqual(second.notes.activation, session)
        fixture.failWrites = true
        XCTAssertFalse(phone.select(a.id))
        await phone.unpair(b)
        XCTAssertTrue(phone.active === second)
        XCTAssertEqual(second.notes.activation, session)
        XCTAssertNil(first.notes.activation)
        XCTAssertTrue(fixture.deleted.isEmpty)
        fixture.failWrites = false
        XCTAssertTrue(phone.select(a.id))
        let restarted = fixture.launch()
        let original = try fixture.open(restarted)
        XCTAssertNotNil(original.notes.activation)
        XCTAssertNil(restarted.lists[b.id]?.notes.activation)
        XCTAssertEqual(original.link.pairingID, a.id)
        XCTAssertEqual(original.space, "A")
        XCTAssertTrue(original.notes.value.follows(task))
        XCTAssertEqual(original.notes.value.text(task), "A")
        XCTAssertEqual(original.notes.draftPhotos(task, wait: nil).pictures, [imageA])
        XCTAssertTrue(restarted.select(b.id))
        let remaining = try fixture.open(restarted)
        let remainingSession = try XCTUnwrap(remaining.notes.activation)
        XCTAssertEqual(remaining.space, "B")
        XCTAssertEqual(remaining.notes.draftPhotos(task, wait: nil).pictures, [imageB])
        await restarted.unpair(a)
        XCTAssertTrue(restarted.active === remaining)
        XCTAssertEqual(remaining.notes.activation, remainingSession)
        XCTAssertNil(original.notes.activation)
        XCTAssertFalse(FileManager.default.fileExists(atPath: restarted.noteFiles.file(for: a.phone).path))
        XCTAssertEqual(try fixture.open(fixture.launch()).notes.value.text(task), "B")
        await restarted.unpair(b)
        XCTAssertNil(remaining.notes.activation)
        XCTAssertEqual(fixture.deleted, ["b.invalid"])
        XCTAssertTrue(fixture.launch().pairings.saved.isEmpty)
        XCTAssertNil(restarted.active)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: restarted.noteFiles.directory.path).isEmpty)
    }

    func testSelectionSuspendsOldGesturesIncludingABA() async throws {
        defer { fixture.clean() }
        try fixture.installLegacy()
        let phone = fixture.launch()
        let first = try fixture.open(phone)
        let token = try XCTUnwrap(first.notes.activation)
        try await fixture.addB(phone)
        let second = try fixture.open(phone)
        XCTAssertNil(first.notes.activation)
        XCTAssertTrue(phone.select(first.link.pairingID))
        XCTAssertNil(second.notes.activation)
        XCTAssertNotNil(first.notes.activation)
        XCTAssertNotEqual(first.notes.activation, token)
    }

    func testReplyFromPreviousVisitDoesNotStartANewPost() async throws {
        defer { fixture.clean() }
        try fixture.installLegacy()
        let phone = fixture.launch()
        let first = try fixture.open(phone)
        await first.load()
        let task = try XCTUnwrap(first.tasks.first)
        try await fixture.addB(phone)
        XCTAssertTrue(phone.select(first.link.pairingID))
        let image = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([2])))
        first.notes.value.edit("A", in: task.id)
        first.notes.attach([image], in: task.id, wait: nil)
        fixture.hold = .upload
        let reply = Task { await first.reply("A", pictures: [image], to: task, target: .message, waits: { [] }) }
        try await waitUntil("image upload") { self.fixture.held != nil }
        XCTAssertTrue(phone.select(try XCTUnwrap(phone.pairings.saved.last?.id)))
        XCTAssertTrue(phone.select(first.link.pairingID))
        fixture.release()
        let error = await reply.value
        XCTAssertNotNil(error)
        XCTAssertEqual(fixture.uploads, ["a.invalid"])
        XCTAssertTrue(fixture.commandKeys.isEmpty)
        XCTAssertEqual(first.notes.value.text(task.id), "A")
        XCTAssertEqual(first.notes.draftPhotos(task.id, wait: nil).pictures, [image])
        XCTAssertTrue(fixture.commands.isEmpty, "unexpected POST \(fixture.commands)")
    }

    func testRingFromAWhileImageReplyToBIsInFlightAndLateRevocationOfA() async throws {
        defer { fixture.clean() }
        try fixture.installLegacy()
        let phone = fixture.launch()
        let first = try fixture.open(phone)
        let a = first.link.pairingID
        await first.load()
        try await fixture.addB(phone)
        let second = try fixture.open(phone)
        let b = second.link.pairingID
        await second.load()
        let task = try XCTUnwrap(second.tasks.first)
        second.notes.value.edit("B private", in: task.id)
        let image = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([2])))
        fixture.hold = .upload
        let reply = Task { await second.reply("B", pictures: [image], to: task, target: .message, waits: { [] }) }
        try await waitUntil("image upload") { self.fixture.held != nil }
        let ring = try XCTUnwrap(phone.pairings.ring(["pairing": a, "taskId": task.id, "wait": "w", "opened": 2]))
        let link = try XCTUnwrap(phone.list(for: ring)?.link)
        let session = try XCTUnwrap(second.notes.activation)
        let wrong = try await second.link.answer(.message("A", answers: "w"), ring: ring, current: { true })
        XCTAssertEqual(wrong, .closed)
        let sent = try await link.answer(.message("A", answers: "w"), ring: ring, current: { true })
        XCTAssertEqual(sent, .sent)
        XCTAssertTrue(phone.active === second)
        XCTAssertEqual(second.notes.activation, session)
        XCTAssertNil(first.notes.activation)
        XCTAssertTrue(phone.open(ring))
        XCTAssertNotNil(first.notes.activation)
        XCTAssertNil(second.notes.activation)
        fixture.release()
        let error = await reply.value
        XCTAssertNotNil(error)
        XCTAssertEqual(fixture.uploads, ["b.invalid"])
        XCTAssertEqual(fixture.commands, ["a.invalid A"])
        XCTAssertEqual(fixture.commandKeys.count, 1)
        XCTAssertEqual(second.notes.value.text(task.id), "B private")
        XCTAssertTrue(phone.active === first)
        XCTAssertEqual(first.notes.value.text(task.id), "")
        fixture.hold = .revocation
        let read = Task { await first.load() }
        try await waitUntil("A reading") { self.fixture.held != nil }
        read.cancel()
        XCTAssertTrue(phone.select(b))
        let returned = try XCTUnwrap(second.notes.activation)
        XCTAssertNotEqual(returned, session)
        fixture.release()
        await read.value
        XCTAssertTrue(phone.active === second)
        XCTAssertEqual(second.notes.activation, returned)
        XCTAssertNil(first.notes.activation)
        XCTAssertNil(phone.list(for: ring))
        XCTAssertFalse(phone.open(ring))
        XCTAssertEqual(phone.pairings.saved.map(\.id), [b])
        second.notes.finishSaving()
        XCTAssertEqual(try fixture.open(fixture.launch()).notes.value.text(task.id), "B private")
    }

    func testATappedNotificationWaitsForThePhotoBeingTaken() async throws {
        defer { fixture.clean() }
        let (phone, list, _, _) = try await fixture.twoLists()
        XCTAssertTrue(phone.opensRings)
        list.setTakingPhoto(true)
        XCTAssertFalse(phone.opensRings)
        let read = list.listed
        list.setTakingPhoto(false)
        XCTAssertTrue(phone.opensRings)
        try await waitUntil("list read after the photo") { list.listed > read }
    }

    func testExplicitNotificationKeepsItsOriginDuringASwitchWhileThreadActionsRequireAnActiveList() async throws {
        defer { fixture.clean() }
        let (phone, a, b, task) = try await fixture.twoLists()
        let wait = try XCTUnwrap(a.waits(task).first { $0.id == "w" })
        let approval = try XCTUnwrap(a.requests(task).first { $0.wait.pushesOrMerges })
        let ring = try XCTUnwrap(phone.pairings.ring(["pairing": a.link.pairingID, "taskId": task.id, "wait": wait.id, "opened": 2]))
        let origin = try XCTUnwrap(phone.list(for: ring))
        a.notes.value.edit("A draft", in: task.id, wait: wait.id)
        fixture.hold = .journal
        let action = Task { try await origin.link.answer(.message("A", answers: wait.id), ring: ring, current: { true }) }
        try await waitUntil("A reading the notification") { self.fixture.held != nil }
        XCTAssertTrue(phone.select(b.link.pairingID))
        await b.load()
        let other = try XCTUnwrap(b.tasks.first)
        XCTAssertEqual(other.id, task.id)
        b.notes.value.edit("B draft", in: task.id)
        let session = try XCTUnwrap(b.notes.activation)
        XCTAssertNil(a.notes.activation)
        let count = fixture.requests.count
        let reply = await a.reply("stale", pictures: [], to: task, target: .wait(wait)) { [wait] }
        let answer = await a.answer(approval, allow: true)
        let stop = await a.send(.stop, to: task, key: UUID())
        XCTAssertNotNil(reply)
        XCTAssertFalse(answer)
        XCTAssertNotNil(stop)
        XCTAssertEqual(fixture.requests.count, count)
        let image = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([2])))
        let failure = await b.reply("B", pictures: [image], to: other, target: .message) { [] }
        XCTAssertNil(failure)
        fixture.release()
        let result = try await action.value
        XCTAssertEqual(result, .sent)
        XCTAssertEqual(fixture.uploads, ["b.invalid"])
        XCTAssertEqual(fixture.commands, ["b.invalid B", "a.invalid A"])
        XCTAssertEqual(b.notes.activation, session)
        XCTAssertNil(a.notes.activation)
        XCTAssertEqual(a.notes.value.text(task.id, wait: wait.id), "A draft")
        XCTAssertEqual(b.notes.value.text(task.id), "B draft")
        b.notes.finishSaving()
    }

    func testReturningDuringAPhotoStopsFurtherUploadsRenewalAndBothKindsOfReply() async throws {
        defer { fixture.clean() }
        let (phone, a, b, task) = try await fixture.twoLists()
        let wait = try XCTUnwrap(a.waits(task).first { $0.id == "w" })
        let images = try [1, 2].map { try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([$0]))) }
        for (target, id) in [(TaskList.ReplyTarget.message, nil as String?), (.wait(wait), wait.id)] {
            for expired in [false, true] {
                a.notes.value.edit("old", in: task.id, wait: id)
                a.notes.attach(images, in: task.id, wait: id)
                fixture.hold = .upload
                fixture.expire = expired ? .upload : nil
                let count = fixture.requests.count
                let reply = Task { await a.reply("old", pictures: images, to: task, target: target) { [wait] } }
                try await waitUntil("first photo") { self.fixture.held != nil }
                XCTAssertTrue(phone.select(b.link.pairingID))
                XCTAssertTrue(phone.select(a.link.pairingID))
                a.notes.value.edit("new", in: task.id, wait: id)
                fixture.release()
                let failure = await reply.value
                XCTAssertNotNil(failure)
                XCTAssertEqual(fixture.requests.count, count + 1)
                XCTAssertEqual(fixture.requests.last?.lastPathComponent, images[0].id.uuidString.lowercased())
                XCTAssertTrue(fixture.commands.isEmpty)
                XCTAssertEqual(a.notes.value.text(task.id, wait: id), "new")
                XCTAssertEqual(a.notes.draftPhotos(task.id, wait: id).pictures, images)
            }
        }
        a.notes.finishSaving()
    }

    func testPermissionCannotResumeOnReturnDuringAChallengeOrTokenRenewal() async throws {
        defer { fixture.clean() }
        let (phone, a, b, task) = try await fixture.twoLists()
        let wait = try XCTUnwrap(a.waits(task).first { $0.pushesOrMerges })
        for call in [PairingFixture.Call.command, .challenge, .token] {
            if a.tasks.isEmpty { await a.load() }
            fixture.hold = call
            fixture.expire = .command
            let answer = try await fixture.requestApproval(a, task: task, wait: wait)
            fixture.confirm()
            try await waitUntil("permission request or renewal") { self.fixture.held != nil }
            let count = fixture.requests.count
            XCTAssertTrue(phone.select(b.link.pairingID))
            XCTAssertTrue(phone.select(a.link.pairingID))
            fixture.release()
            let sent = await answer.value
            XCTAssertFalse(sent)
            XCTAssertEqual(fixture.requests.count, count)
            XCTAssertTrue(fixture.commands.isEmpty)
            XCTAssertFalse(a.isAnswered(wait, in: task))
            XCTAssertFalse(a.isAnswering(wait, in: task))
            XCTAssertNil(a.refusal(wait, in: task))
            XCTAssertTrue(a.permissionConflicts.isEmpty)
        }
    }

    func testOriginalPostIsNotRepeatedWhenSwitchingDuringReceipt() async throws {
        try await checkOriginalPost(expired: false)
    }

    func testOld401CannotRenewAndResendToOriginalServerAfterSwitch() async throws {
        try await checkOriginalPost(expired: true)
    }

    private func checkOriginalPost(expired: Bool) async throws {
        defer { fixture.clean() }
        let (phone, a, b, task) = try await fixture.twoLists()
        a.notes.value.edit("old", in: task.id)
        fixture.hold = .command
        if expired { fixture.expire = .command }
        let reply = Task { await a.reply("old", pictures: [], to: task, target: .message) { [] } }
        try await waitUntil("command in flight") { self.fixture.held != nil }
        let posted = try XCTUnwrap(fixture.commandKeys.first)
        let requests = fixture.requests
        XCTAssertEqual(requests.filter { $0.lastPathComponent == "commands" }.compactMap(\.host), ["a.invalid"])
        XCTAssertTrue(phone.select(b.link.pairingID))
        b.notes.value.edit("B private", in: task.id)
        XCTAssertTrue(phone.select(a.link.pairingID))
        let duplicate = await a.reply("old", pictures: [], to: task, target: .message) { [] }
        XCTAssertNotNil(duplicate)
        if !expired { a.notes.value.edit("new", in: task.id) }
        let loads = a.loads
        fixture.release()
        let failure = await reply.value
        XCTAssertEqual(a.loads, loads)
        XCTAssertEqual(fixture.requests, requests)
        XCTAssertEqual(fixture.commandKeys, [posted])
        XCTAssertEqual(b.notes.value.text(task.id), "B private")
        if expired {
            XCTAssertNotNil(failure)
            XCTAssertTrue(fixture.commands.isEmpty)
            XCTAssertEqual(a.notes.value.text(task.id), "old")
            return
        }
        XCTAssertNil(failure)
        XCTAssertEqual(fixture.commands, ["a.invalid old"])
        XCTAssertEqual(a.notes.value.text(task.id), "new")
        let retry = await a.reply("old", pictures: [], to: task, target: .message) { [] }
        XCTAssertNil(retry)
        XCTAssertEqual(fixture.commandKeys, [posted, posted])
        a.notes.finishSaving()
    }

    func testLateWaitReplyCannotFinishANewSessionButRevocationStillRetiresItsOrigin() async throws {
        defer { fixture.clean() }
        let (phone, a, b, task) = try await fixture.twoLists()
        let wait = try XCTUnwrap(a.waits(task).first { $0.id == "w" })
        a.notes.value.edit("A", in: task.id, wait: wait.id)
        for revoked in [false, true] {
            fixture.hold = revoked ? .revocation : .command
            let reply = Task { await a.reply("A", pictures: [], to: task, target: .wait(wait)) { [wait] } }
            try await waitUntil("reply posted") { self.fixture.held != nil }
            XCTAssertTrue(phone.select(b.link.pairingID))
            let session = try XCTUnwrap(b.notes.activation)
            if !revoked { XCTAssertTrue(phone.select(a.link.pairingID)) }
            fixture.release()
            let failure = await reply.value
            XCTAssertFalse(a.isAnswered(wait, in: task))
            XCTAssertNil(a.refusal(wait, in: task))
            if revoked {
                XCTAssertNotNil(failure)
                XCTAssertNil(phone.lists[a.link.pairingID])
                XCTAssertEqual(b.notes.activation, session)
            } else {
                XCTAssertNil(failure)
                XCTAssertEqual(a.notes.value.text(task.id, wait: wait.id), "A")
            }
        }
        XCTAssertEqual(fixture.commands, ["a.invalid A"])
    }

    func testReadPublishesAllListsTogetherAfterEveryKeyOpens() async throws {
        defer { fixture.clean() }
        try fixture.installLegacy()
        let phone = fixture.launch()
        try await fixture.addB(phone)
        let first = try XCTUnwrap(phone.pairings.saved.first)
        let second = try XCTUnwrap(phone.pairings.saved.last)
        let persisted = fixture.data
        let previous = try XCTUnwrap(phone.active?.notes.activation)
        for item in [second, first] {
            fixture.locked = item.keyData
            let restored = fixture.launch()
            guard case .unread = restored.stage else { return XCTFail("Expected a retry after the key failed to open") }
            XCTAssertTrue(restored.lists.isEmpty)
            XCTAssertTrue(restored.pairings.saved.isEmpty)
            XCTAssertNil(restored.active)
            XCTAssertFalse(restored.select(first.id))
            XCTAssertEqual(fixture.data, persisted)
            fixture.locked = nil
            restored.reread()
            XCTAssertEqual(restored.stage, .ready)
            XCTAssertEqual(restored.lists.count, 2)
            XCTAssertEqual(restored.active?.link.pairingID, second.id)
            XCTAssertNil(restored.lists[first.id]?.notes.activation)
            let session = try XCTUnwrap(restored.active?.notes.activation)
            XCTAssertNotEqual(session, previous)
            restored.reread()
            XCTAssertEqual(restored.active?.notes.activation, session)
        }
    }

    func testFaceIDCannotAuthorizeAfterReturningToTheSameTaskOrRemovingItsPairing() async throws {
        defer { fixture.clean() }
        try fixture.installLegacy()
        let phone = fixture.launch()
        try await fixture.addB(phone)
        let first = try XCTUnwrap(phone.pairings.saved.first)
        let second = try XCTUnwrap(phone.pairings.saved.last)
        let fallback = try fixture.open(phone)
        XCTAssertTrue(phone.select(first.id))
        let list = try fixture.open(phone)
        for remove in [false, true] {
            await list.load()
            let session = try XCTUnwrap(list.notes.activation)
            let task = try XCTUnwrap(list.tasks.first)
            let wait = try XCTUnwrap(list.waits(task).first(where: { $0.pushesOrMerges }))
            let answer = try await fixture.requestApproval(list, task: task, wait: wait)
            if remove {
                await phone.unpair(first)
                XCTAssertNil(list.notes.activation)
                XCTAssertNotNil(fallback.notes.activation)
            } else {
                XCTAssertTrue(phone.select(second.id))
                XCTAssertNil(list.notes.activation)
                XCTAssertNotNil(fallback.notes.activation)
                await fallback.load()
                XCTAssertEqual(fallback.tasks.first?.id, task.id)
                XCTAssertTrue(phone.select(first.id))
                XCTAssertNil(fallback.notes.activation)
                XCTAssertNotEqual(try XCTUnwrap(list.notes.activation), session)
                await list.load()
                XCTAssertTrue(list.waits(task).contains(wait))
            }
            fixture.confirm()
            let sent = await answer.value
            XCTAssertFalse(sent)
            XCTAssertTrue(fixture.commands.isEmpty)
        }
        XCTAssertTrue(phone.active === fallback)
        XCTAssertEqual(fixture.launch().active?.link.pairingID, second.id)
    }

    func testFailedSelectionKeepsThePendingOwnerCheckOnItsOriginalPairing() async throws {
        defer { fixture.clean() }
        try fixture.installLegacy()
        let phone = fixture.launch()
        let first = try fixture.open(phone)
        try await fixture.addB(phone)
        let second = try fixture.open(phone)
        await second.load()
        let task = try XCTUnwrap(second.tasks.first)
        let wait = try XCTUnwrap(second.waits(task).first(where: { $0.pushesOrMerges }))
        let answer = try await fixture.requestApproval(second, task: task, wait: wait)
        phone.rename(second.link.pairingID, to: "Studio")
        XCTAssertTrue(phone.select(second.link.pairingID))
        fixture.failWrites = true
        let ring = try XCTUnwrap(phone.pairings.ring(["pairing": first.link.pairingID, "taskId": task.id]))
        XCTAssertFalse(phone.open(ring))
        XCTAssertTrue(phone.list(for: ring) === first)
        XCTAssertTrue(phone.active === second)
        fixture.expire = .command
        fixture.confirm()
        let sent = await answer.value
        XCTAssertTrue(sent)
        XCTAssertEqual(fixture.commands, ["b.invalid permission"])
        XCTAssertEqual(fixture.commandKeys.count, 2)
        XCTAssertEqual(Set(fixture.commandKeys).count, 1)
    }

    func testRevocationActivatesFallbackEvenIfSavingFailsAndRetryKeepsItsSession() async throws {
        defer { fixture.clean() }
        try fixture.installLegacy()
        let phone = fixture.launch()
        let first = try fixture.open(phone)
        try await fixture.addB(phone)
        let second = try fixture.open(phone)
        let session = try XCTUnwrap(second.notes.activation)
        let a = first.link.pairingID
        XCTAssertTrue(phone.select(a))
        let ring = try XCTUnwrap(phone.pairings.ring(["pairing": a, "taskId": fixture.task]))
        let persisted = fixture.data
        fixture.failWrites = true
        _ = first.reading(NiruxCloudClient.Failure.answered(status: 404, reason: "device not found"))
        XCTAssertEqual(fixture.data, persisted)
        XCTAssertNotNil(phone.notice)
        XCTAssertNil(first.notes.activation)
        XCTAssertNil(phone.lists[a])
        XCTAssertNil(phone.list(for: ring))
        XCTAssertFalse(phone.open(ring))
        XCTAssertTrue(phone.active === second)
        let returned = try XCTUnwrap(second.notes.activation)
        XCTAssertNotEqual(returned, session)
        fixture.failWrites = false
        phone.reread()
        XCTAssertEqual(second.notes.activation, returned)
        let restarted = fixture.launch()
        XCTAssertEqual(restarted.pairings.saved.map(\.id), [second.link.pairingID])
        XCTAssertNotNil(restarted.active?.notes.activation)
        XCTAssertFalse(restarted.open(ring))
    }
}

@MainActor
private final class PairingFixture {
    enum Call { case upload, command, challenge, token, journal, revocation }
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let task = "task_0000000001"
    var data: Data?
    var locked: Data?
    var failWrites = false
    var grants: [String: LiveScreenGrant] = [:]
    var offline: String?
    var claim = "approved"
    var requests: [URL] = []
    var commands: [String] = []
    var commandKeys: [String] = []
    var deleted: [String] = []
    var uploads: [String] = []
    var hold: Call?
    var expire: Call?
    var held: CheckedContinuation<Void, Never>?
    var owner: CheckedContinuation<OwnerCheck, Never>?

    func clean() {
        try? FileManager.default.removeItem(at: root)
        UserDefaults.standard.removePersistentDomain(forName: root.lastPathComponent)
    }

    func code(_ host: String, device: String = "dev_0000000001") -> NiruxCloud.PairingCode {
        .init(server: URL(string: "https://\(host)")!, device: device, secret: Data(repeating: 3, count: 32).base64URL,
              token: .init(clientID: "phones", clientSecret: host))
    }

    @discardableResult
    func installLegacy() throws -> Data {
        struct Legacy: Encodable {
            let phone: NiruxCloud.PairedPhone
            let keyData: Data
        }
        let old = Legacy(phone: .init(code("a.invalid")), keyData: P256.Signing.PrivateKey().rawRepresentation)
        let bytes = try JSONEncoder().encode(old)
        data = bytes
        return bytes
    }

    func launch() -> Phone {
        let store = Phone.Storage(load: { [self] in
            guard let data else { return PhonePairings() }
            return try PhonePairings(reading: data, restore: P256.Signing.PrivateKey.init(rawRepresentation:))
        }, save: { [self] pairs in
            if failWrites { throw CocoaError(.fileWriteNoPermission) }
            data = try JSONEncoder().encode(pairs)
        }, make: {
            let key = P256.Signing.PrivateKey()
            return (key, key.rawRepresentation)
        }, restore: { [self] data in
            if data == locked { throw CocoaError(.fileReadNoPermission) }
            return try P256.Signing.PrivateKey(rawRepresentation: data)
        }, liveGrant: { [self] in grants[$0] }, saveGrant: { [self] id, grant in
            if failWrites { throw CocoaError(.fileWriteNoPermission) }
            grants[id] = grant
        })
        let files = NoteFiles(root: root, defaults: UserDefaults(suiteName: root.lastPathComponent)!, protection: [])
        return Phone(store: store, noteFiles: files, deviceName: "iPhone", transport: { [self] in try await respond($0) },
                     checkOwner: { [self] _ in await withCheckedContinuation { owner = $0 } })
    }

    func open(_ phone: Phone) throws -> TaskList {
        let list = try XCTUnwrap(phone.active)
        list.notes.restore(list.link.phone, in: phone.noteFiles)
        return list
    }

    func scanB(_ phone: Phone) {
        phone.notice = nil
        phone.scan()
        XCTAssertTrue(phone.scanned(code("b.invalid").url.absoluteString))
    }

    func addB(_ phone: Phone) async throws {
        scanB(phone)
        try await waitUntil("second pairing") { phone.stage == .ready }
        XCTAssertEqual(phone.pairings.saved.count, 2)
        XCTAssertEqual(phone.active?.link.phone.server.host, "b.invalid")
    }

    func twoLists() async throws -> (Phone, TaskList, TaskList, NiruxCloud.TaskSummary) {
        try installLegacy()
        let phone = launch()
        let a = try open(phone)
        try await addB(phone)
        let b = try open(phone)
        await b.load()
        XCTAssertTrue(phone.select(a.link.pairingID))
        await a.load()
        return (phone, a, b, try XCTUnwrap(a.tasks.first))
    }

    private func pause(_ call: Call) async {
        guard hold == call else { return }
        hold = nil
        await withCheckedContinuation { held = $0 }
    }

    func release() {
        held?.resume()
        held = nil
    }

    func requestApproval(_ list: TaskList, task: NiruxCloud.TaskSummary, wait: NiruxCloud.Wait) async throws -> Task<Bool, Never> {
        let request = try XCTUnwrap(list.requests(task).first { $0.wait == wait })
        let answer = Task { await list.answer(request, allow: true) }
        try await waitUntil("owner prompt") { self.owner != nil }
        return answer
    }

    func confirm() {
        owner?.resume(returning: .confirmed)
        owner = nil
    }

    private func respond(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        requests.append(url)
        let host = try XCTUnwrap(url.host)
        guard host != offline else { throw URLError(.notConnectedToInternet) }
        func response(_ body: String, _ status: Int = 200) -> (Data, URLResponse) {
            (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        if request.httpMethod == "DELETE" {
            deleted.append(host)
            return response(#"{"id":"dev_0000000001","state":"revoked","createdAt":"x","expiresAt":"x"}"#)
        }
        if request.httpMethod == "PUT" {
            uploads.append(host)
            await pause(.upload)
            if expire == .upload {
                expire = nil
                return response(#"{"error":"sign this device in again"}"#, 401)
            }
            return response("")
        }
        switch url.lastPathComponent {
        case "claim":
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: String])
            let point = try XCTUnwrap(body["publicKey"].flatMap(Data.init(base64URL:)))
            let code = NiruxCloud.Pairing.code(publicKey: point)
            return response(#"{"state":"\#(claim)","code":"\#(code)"}"#)
        case "challenge":
            await pause(.challenge)
            return response(#"{"challenge":"test","expiresAt":"x"}"#)
        case "token":
            await pause(.token)
            return response(#"{"token":"\#(host)","expiresAt":"2099-12-10T11:00:00.000Z"}"#)
        case "tasks":
            if hold == .revocation && host == "a.invalid" {
                await pause(.revocation)
                return response(#"{"error":"device not found"}"#, 404)
            }
            return response(#"[{"id":"\#(task)","title":"Same task","owner":"cloud","wanted":"cloud","status":"working"}]"#)
        case "journal":
            await pause(.journal)
            guard url.query == "after=0" else { return response("[]") }
            return response(#"""
            [{"seq":1,"type":"message","data":{"from":"agent","text":"Which one?"}},{"seq":2,"type":"wait.opened","data":{"wait":"w"}},
             {"seq":3,"type":"permission.requested","data":{"requestId":"p","tool":"Bash","summary":"git push"}}]
            """#)
        case "commands":
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + host)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
            var message = try XCTUnwrap(body["body"] as? [String: Any])
            commandKeys.append(try XCTUnwrap(body["idempotencyKey"] as? String))
            if hold == .revocation {
                await pause(.revocation)
                return response(#"{"error":"device not found"}"#, 404)
            }
            await pause(.command)
            if expire == .command {
                expire = nil
                return response(#"{"error":"sign this device in again"}"#, 401)
            }
            commands.append(host + " " + (message["text"] as? String ?? "permission"))
            let permission = message["type"] as? String == "permission.answer"
            if !permission { message["from"] = "user" }
            let type = permission ? "permission.answered" : "message"
            let data = try JSONSerialization.data(withJSONObject: ["seq": 3, "type": type, "data": message])
            return response(String(decoding: data, as: UTF8.self))
        default: throw URLError(.badURL)
        }
    }
}
