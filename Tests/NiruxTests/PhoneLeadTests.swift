import CryptoKit
import Observation
import os
import NiruxCore
import XCTest
@testable import NiruxPhoneModel

@MainActor
final class PhoneLeadTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let task = "task_fiction00001"
    private let device = "dev_fiction00001"
    private let generation = "abcd0000-0000-4000-8000-000000000002"

    private func phone(_ cloud: LeadFixture, device: String = "dev_fiction00001") throws -> TaskList {
        let phone = NiruxCloud.PairedPhone(.init(
            server: URL(string: "https://studio.example.invalid")!, device: device, secret: "unused",
            token: .init(clientID: "test", clientSecret: "test")
        ))
        let token = try JSONDecoder().decode(NiruxCloud.DeviceToken.self, from: Data(#"{"token":"test","expiresAt":"2099-12-10T11:00:00.000Z"}"#.utf8))
        let key = P256.Signing.PrivateKey()
        cloud.pairings = PhonePairings()
        try cloud.pairings.add(.init(phone: phone, keyData: key.rawRepresentation, key: key))
        let clock = cloud.clock
        let link = PhoneLink(phone, key: key, token: token, transport: { request in
            try await cloud.answer(request)
        }, now: { clock.withLock { $0 } })
        let list = TaskList(link: link, checkOwner: { _ in
            cloud.ownerChecks += 1
            if cloud.holdOwner { return await withCheckedContinuation { cloud.owner = $0 } }
            return .cancelled
        }) { _ in }
        list.notes.restore(phone, in: NoteFiles(root: root, defaults: UserDefaults(suiteName: root.lastPathComponent)!, protection: []))
        addTeardownBlock { [root] in try? FileManager.default.removeItem(at: root) }
        return list
    }

    func testASharedLeadIsAwayWithItsMac() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        await list.load()
        let lead = try XCTUnwrap(list.tasks.first)
        XCTAssertTrue(lead.requiresLeadAccess && !list.isAway(lead))
        cloud.card["away"] = true
        await list.load()
        XCTAssertTrue(list.isAway(lead))
    }

    func testMacUsesTheServerExamplesForCreationClaimValidationAndWithdrawal() async throws {
        let cloud = try LeadFixture()
        let mac = NiruxCloudClient(
            server: URL(string: "https://studio.example.invalid")!, token: .init(clientID: "test", clientSecret: "test"),
            transport: { request in try await cloud.mac(request) }
        )
        let launch = try XCTUnwrap(cloud.fixture["post"] as? [String: Any])
        let secret = try XCTUnwrap(launch["secret"] as? String)
        let line = try XCTUnwrap(UUID(uuidString: launch["line"] as? String ?? ""))
        let target = try XCTUnwrap(UUID(uuidString: launch["target"] as? String ?? ""))
        let launchRequest = NiruxCloud.LeadStart(
            secret: secret, device: device, space: .init(id: "studio", name: "Studio", order: 0), id: "lead-studio",
            generation: try XCTUnwrap(UUID(uuidString: generation)), line: line, agent: .codex, target: target
        )
        let row = try await mac.startLead(launchRequest)
        let lowerDigest = SHA256.hash(data: Data(secret.lowercased().utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertNotEqual(row.leadConversationV1?.source, lowerDigest)
        cloud.wrongSource = lowerDigest
        do {
            _ = try await mac.startLead(launchRequest)
            XCTFail("Changing the case of the source secret must break the binding")
        } catch NiruxCloudClient.Failure.unreadable {}
        cloud.wrongSource = nil
        let scope = try XCTUnwrap(NiruxCloud.LeadScope(row, device: device))
        let bound = mac.forLead(scope, secret: secret) {}
        let head = try await bound.directMail(task, line: line, offering: .init(target: target, mode: .send)).head
        let message = try XCTUnwrap(head)
        let granted = try await bound.takeDirect(message, in: task, line: line)
        XCTAssertTrue(granted)
        let current = try await bound.checkDirect(message, in: task, line: line)
        XCTAssertTrue(current)
        let wrong = try XCTUnwrap(cloud.fixture["wrongTarget"] as? [String: String])
        let other = try XCTUnwrap(wrong["target"].flatMap(UUID.init(uuidString:)))
        let stale = NiruxCloud.DirectMessage(id: message.id, to: .init(target: other, mode: .send), text: message.text, images: message.images)
        do {
            _ = try await bound.checkDirect(stale, in: task, line: line)
            XCTFail("An old target cannot authorize delivery")
        } catch NiruxCloudClient.Failure.answered(409, "conversation unavailable") {}
        cloud.checkStatus = 202
        do {
            _ = try await bound.checkDirect(message, in: task, line: line)
            XCTFail("Only 200 confirms a claim")
        } catch NiruxCloudClient.Failure.unreadable {}
        cloud.checkStatus = 200
        try await bound.finishDirect(.init(message.id, .delivered), in: task, line: line)
        for previous in [6, 9] {
            let entries = try await bound.journal(task, after: previous)
            let response = try XCTUnwrap(entries.first)
            XCTAssertEqual(response.seq, previous + 1)
            let answer = try await bound.checkAnswer(response.seq, in: task, line: line, target: target)
            XCTAssertTrue(answer)
        }
        cloud.checkStatus = 409
        let entries = try await bound.journal(task, after: 6)
        do {
            _ = try await bound.checkAnswer(try XCTUnwrap(entries.first).seq, in: task, line: line, target: target)
            XCTFail("A closed wait cannot be checked again")
        } catch NiruxCloudClient.Failure.answered(409, "conversation unavailable") {}
        do {
            _ = try await bound.wholeJournal("task_fiction00002")
            XCTFail("Another journal inherited the grant")
        } catch is CancellationError {}
        do {
            try await bound.request(scope.task, side: .cloud)
            XCTFail("Handoff is unavailable on the dedicated API")
        } catch is CancellationError {}
        try await mac.revokeLead(scope.access.generation, secret: secret)
    }

    func testAStaleNotificationCanNeitherPreviewNorAnswerALead() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        cloud.rows = cloud.leads
        let ring = try XCTUnwrap(cloud.pairings.ring([
            "taskId": task, "wait": "question-1", "opened": 6, "pairing": list.link.pairingID
        ]))
        let preview = try await list.link.preview(ring, current: { true })
        XCTAssertNil(preview)
        let result = try await list.link.answer(.message("Yes", answers: ring.wait), ring: ring, current: { true })
        XCTAssertEqual(result, .closed)
        XCTAssertTrue(cloud.headers.isEmpty)
    }

    func testReadableLeadWithAStopCannotOpenALiveScreen() async throws {
        let cloud = try LeadFixture()
        let seen = Date.now.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        cloud.leads[0]["directInterruptV1"] = ["turn": UUID().uuidString, "seenAt": seen]
        let list = try phone(cloud)
        await list.load()
        let row = try XCTUnwrap(list.tasks.first { $0.id == task })
        let visit = try XCTUnwrap(list.notes.readings.visit(task))
        XCTAssertNotNil(list.readableTask(row, visit: visit))
        XCTAssertNotNil(row.directInterruptV1)
        list.screenFeed = ScreenProbe().feed
        XCTAssertNil(list.screenScope(for: row, visit: visit))
    }

    func testAStopOfTheLeadGoesThroughItsOwnRoute() async throws {
        let (cloud, list, offer) = try await staleLeadStop("codex")
        try cloud.removeAgyLeadSupport()
        await list.stopTurn(offer, in: task)
        XCTAssertEqual(cloud.leadQueriesAtStop, ["agy=1", nil])
        XCTAssertEqual(cloud.writes, ["direct"])
        XCTAssertEqual(list.stops[task]?.state, .stopped)
    }

    func testAntigravityStopRefreshesTheLeadWithAgyOptIn() async throws {
        let (cloud, list, offer) = try await staleLeadStop("agy")
        await list.stopTurn(offer, in: task)
        XCTAssertEqual(cloud.leadQueriesAtStop, ["agy=1", "agy=1"])
        XCTAssertEqual(cloud.writes, ["direct"])
        XCTAssertEqual(list.stops[task]?.state, .stopped)
    }

    func testAntigravityStopIsWithheldWhenTheServerLosesSupport() async throws {
        let (cloud, list, offer) = try await staleLeadStop("agy")
        try cloud.removeAgyLeadSupport()
        let result = await list.stopTurn(offer, in: task)
        XCTAssertEqual(cloud.leadQueries, ["agy=1", nil])
        XCTAssertTrue(cloud.writes.isEmpty)
        guard case .failed = result else { return XCTFail("The previous offer must no longer authorize Stop") }
    }

    private func staleLeadStop(_ agent: String) async throws -> (LeadFixture, TaskList, NiruxCloud.DirectTurn) {
        let cloud = try LeadFixture()
        let turn = UUID(), seenAt = Date.now.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        cloud.leads[0]["agent"] = agent
        cloud.leads[0]["directInterruptV1"] = ["turn": turn.uuidString, "seenAt": seenAt]
        let list = try phone(cloud)
        await list.load()
        let offer = try XCTUnwrap(list.stopOffer(task, status: .working, history: ThreadHistory([])))
        XCTAssertEqual(offer.turn, turn)
        XCTAssertEqual(cloud.leadQueries, ["agy=1"])
        list.readAt = .distantPast
        return (cloud, list, offer)
    }

    func testOneStarUsesTheDedicatedJournalForRepliesPhotosAndFreeMessages() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        await list.load()
        let home = list.home(.all, matching: "")
        XCTAssertEqual(home.agents.count, 1)
        XCTAssertTrue(home.groups.isEmpty)
        let agent = try XCTUnwrap(home.agents.first)
        XCTAssertTrue(agent.isLead)
        let row = try XCTUnwrap(agent.task)
        XCTAssertEqual(row.role?.kind, .lead)
        let binding = try XCTUnwrap(list.binding(for: agent.id))
        XCTAssertEqual(list.task(for: binding), row)
        let question = try XCTUnwrap(list.digests[task]?.question)
        XCTAssertTrue(list.needsYou(row))
        let photo = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .png, bytes: Data([1])))
        list.notes.value.edit("Review this image", in: task)
        list.notes.attach([photo], in: task, wait: nil)
        let target = try XCTUnwrap(list.destination(task))
        let message = NiruxCloud.DirectMessage(id: UUID(), to: target, text: "Review this image", images: [photo.id])
        XCTAssertNil(list.enqueue(message, in: task))
        try await waitUntil("the phone received the direct receipt") { list.sendingDirect.isEmpty }
        XCTAssertEqual(list.notes.value.letters.first?.phase, .recorded(.queued))
        XCTAssertFalse(list.isAnswered(question, in: row))
        let refused = await list.reply("/clear", pictures: [], to: row, target: .wait(question)) { [question] }
        XCTAssertNotNil(refused)
        let request = try XCTUnwrap(list.requests(row).first)
        let wrongKind = await list.answer(request, allow: true)
        XCTAssertFalse(wrongKind)
        let accepted = await list.reply("Yes", pictures: [], to: row, target: .wait(question)) { [question] }
        XCTAssertNil(accepted)
        XCTAssertTrue(list.isAnswered(question, in: row))
        XCTAssertEqual(cloud.writes, ["images", "direct", "commands"])
        XCTAssertTrue(cloud.headers.allSatisfy { $0 == generation })
        XCTAssertNil(NiruxCloud.ringing(of: question.id, in: row, journal: list.journal(of: row)))
        list.setSelected(false)
        list.setSelected(true)
        await list.load()
        XCTAssertNil(list.task(for: binding))
        XCTAssertEqual(list.home(.all, matching: "").agents.first?.id, agent.id)
    }

    func testOrdinaryListWrongPairingCapabilityAndAmbiguitiesNeverOpenAJournal() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        let lead = cloud.leads[0]
        cloud.capability = "legacyProtocol"
        cloud.rows = [lead]
        await list.load()
        cloud.capability = "malformedProtocol"
        await list.load()
        XCTAssertEqual(cloud.leadReads, 0)
        cloud.capability = "protocol"
        await list.load()
        cloud.rows = []
        cloud.leads = [lead, lead]
        await list.load()
        cloud.leads = [lead]
        let other = try phone(cloud, device: "dev_fiction00002")
        await other.load()
        XCTAssertTrue(other.tasks.isEmpty)
        cloud.showCard = false
        for key in ["role", "space", "leadConversationV1"] {
            cloud.leads = [lead.filter { $0.key != key }]
            await list.load()
        }
        var invalid = lead
        invalid["directMessagesV1"] = ["mode": "resume", "target": UUID().uuidString]
        cloud.leads = [invalid]
        await list.load()
        XCTAssertTrue(cloud.headers.isEmpty)
        XCTAssertTrue(list.tasks.isEmpty)
    }

    func testOnlyProtocolSevenWithAllThreeFlagsCanDiscoverConversations() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        let valid = try XCTUnwrap(cloud.fixture["protocol"] as? [String: Any])
        for key in ["phones", "directMessagesV1", "leadConversationV1"] {
            for bad: Any? in [nil, false, "true", 1] {
                var response = valid
                response[key] = bad
                cloud.protocolBody = response
                await list.load()
                XCTAssertTrue(list.tasks.isEmpty)
                XCTAssertEqual(list.cards.count, 1)
            }
        }
        for version in [6, 8] {
            cloud.protocolBody = valid.merging(["version": version]) { _, new in new }
            await list.load()
        }
        XCTAssertEqual(cloud.leadReads, 0)
        XCTAssertTrue(cloud.headers.isEmpty)
    }

    func testPersonalAntigravityAndCodexLeadsHaveSeparateGrantsOnOnePhone() async throws {
        let cloud = try LeadFixture()
        let personalID = "task_personal00001"
        let target = UUID().uuidString
        let grant = UUID().uuidString.lowercased()
        let space: [String: Any] = ["id": "personal", "name": "Personal", "order": 1]
        var row = cloud.leads[0]
        var access = try XCTUnwrap(row["leadConversationV1"] as? [String: String])
        access["generation"] = grant
        access["target"] = target
        access["id"] = "lead-personal"
        row["id"] = personalID
        row["agent"] = "agy"
        row["space"] = space
        row["leadConversationV1"] = access
        row["directMessagesV1"] = ["mode": "send", "target": target, "seenAt": "2026-12-16T13:00:00.000Z"]
        cloud.leads.append(row)
        var card = cloud.card
        card["space"] = space
        card["id"] = "lead-personal"
        cloud.moreCards = [card]
        let list = try phone(cloud)
        let features = try XCTUnwrap(cloud.fixture["protocol"] as? [String: Any])
        for flag: Any? in [nil, false, "true", 1] {
            cloud.protocolBody = features
            cloud.protocolBody?["agyLeadConversationV1"] = flag
            await list.load()
            XCTAssertEqual(list.tasks.map(\.id), [task])
            XCTAssertEqual(list.cards.map(\.space.id), ["personal"])
            XCTAssertNil(list.destination(personalID))
            XCTAssertNil(cloud.leadQueries.last ?? nil)
        }
        let codex = try XCTUnwrap(list.leadBinding(for: task))
        cloud.protocolBody = features
        cloud.protocolBody?["agyThreadsV1"] = nil
        await list.load()
        XCTAssertEqual(cloud.leadQueries.last, "agy=1")
        let stars = list.home(.all, matching: "").agents
        XCTAssertEqual(stars.count, 2)
        XCTAssertEqual(Set(stars.compactMap { $0.task?.agent }), ["agy", "codex"])
        XCTAssertTrue(list.cards.isEmpty)
        let personal = try XCTUnwrap(list.leadBinding(for: personalID))
        let lead = try XCTUnwrap(list.task(for: personal))
        XCTAssertEqual(lead.agentName, "Antigravity")
        let wait = try XCTUnwrap(list.digests[personalID]?.question)
        let photo = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .png, bytes: Data([1])))
        let sent = await list.reply("My notebook", pictures: [photo], to: lead, target: .wait(wait)) { [wait] }
        XCTAssertNil(sent)
        XCTAssertTrue(list.isAnswered(wait, in: lead))
        XCTAssertFalse(list.isAnswered(wait, in: try XCTUnwrap(list.task(for: codex))))
        let direct = try XCTUnwrap(list.destination(personalID))
        XCTAssertEqual(direct.target.uuidString, target)
        let message = NiruxCloud.DirectMessage(id: UUID(), to: direct, text: "Next page", images: [])
        list.notes.value.edit(message.text, in: personalID)
        XCTAssertNil(list.enqueue(message, in: personalID))
        try await waitUntil("Antigravity direct receipt") { list.sendingDirect.isEmpty }
        XCTAssertEqual(cloud.writes, ["images", "commands", "direct"])
        XCTAssertEqual(cloud.writeGrants, [grant, grant, grant])
        let other = try phone(cloud, device: "dev_fiction00002")
        await other.load()
        XCTAssertTrue(other.tasks.isEmpty)
        XCTAssertEqual(other.cards.count, 2)
        XCTAssertNil(other.task(for: personal))
        XCTAssertNil(other.destination(personalID))
        cloud.leads.removeLast()
        await list.load()
        XCTAssertNil(list.task(for: personal))
        XCTAssertNil(list.destination(personalID))
        XCTAssertTrue(list.journal(of: lead).isEmpty)
        XCTAssertFalse(list.canAnswer(lead, wait: wait, command: .message("Again", answers: wait.id)))
        XCTAssertEqual(list.cards.map(\.space.id), ["personal"])
        XCTAssertNotNil(list.task(for: codex))
        XCTAssertNotNil(list.destination(task))
    }

    func testOnlyTheMatchingCardIsHiddenAcrossTwoPhonesAndNamesakeSpaces() async throws {
        let selected = try LeadFixture()
        let other = try LeadFixture()
        let phones = try XCTUnwrap(selected.fixture["devices"] as? [[String: Any]])
        let allowed = try phone(selected, device: XCTUnwrap(phones.first?["id"] as? String))
        let observer = try phone(other, device: XCTUnwrap(phones.last?["id"] as? String))
        other.leads = []
        var namesake = selected.card
        namesake["space"] = ["id": "garden", "name": "Studio", "order": 1]
        var differentSource = selected.card
        differentSource["source"] = String(repeating: "a", count: 64)
        var differentID = selected.card
        differentID["id"] = "lead-other"
        selected.moreCards = [namesake, differentSource, differentID]
        other.moreCards = selected.moreCards
        await allowed.load()
        await observer.load()
        let rows = allowed.home(.all, matching: "").agents
        let cards = observer.home(.all, matching: "").agents
        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(rows.compactMap(\.task).map(\.id), [task])
        XCTAssertEqual(allowed.cards.count, 3)
        XCTAssertEqual(allowed.cards.first?.space.id, "garden")
        XCTAssertEqual(Set(rows.map(\.displayID)).count, 4)
        XCTAssertEqual(Set(rows.map(\.displayID)), Set(cards.map(\.displayID)))
        XCTAssertTrue(cards.allSatisfy { $0.task == nil })
        XCTAssertTrue(other.headers.isEmpty)
        let binding = try XCTUnwrap(allowed.leadBinding(for: task))
        XCTAssertNil(observer.task(for: binding))
        let original = try XCTUnwrap(allowed.task(for: binding))
        let wait = try XCTUnwrap(allowed.digests[task]?.question)
        XCTAssertFalse(observer.canAnswer(original, wait: wait, command: .message("Yes", answers: wait.id)))
        selected.leads = try XCTUnwrap(selected.fixture["afterRevocation"] as? [[String: Any]])
        await allowed.load()
        XCTAssertEqual(allowed.cards, observer.cards)
        XCTAssertNil(allowed.task(for: binding))
        XCTAssertTrue(allowed.journal(of: original).isEmpty)
        XCTAssertFalse(allowed.canAnswer(original, wait: wait, command: .message("Yes", answers: wait.id)))
        selected.showCard = false
        await allowed.load()
        XCTAssertEqual(allowed.cards.count, 3)
        XCTAssertTrue(selected.writes.isEmpty)
    }

    func testLossOfReadAccessLeavesOnlyAnIndependentlyPublishedCard() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        await list.load()
        let binding = try XCTUnwrap(list.leadBinding(for: task))
        cloud.denyJournal = true
        await list.load()
        XCTAssertNil(list.task(for: binding))
        XCTAssertTrue(list.tasks.isEmpty)
        XCTAssertNil(list.digests[task])
        XCTAssertEqual(list.cards.count, 1)
        XCTAssertNil(list.cards.first?.taskId)
        let reads = cloud.headers.count
        cloud.denyJournal = false
        cloud.showCard = false
        await list.load()
        XCTAssertEqual(cloud.headers.count, reads)
        XCTAssertTrue(list.cards.isEmpty)
        XCTAssertTrue(list.tasks.isEmpty)
    }

    func testDedicatedListingWorksWithoutPresenceOrTheOrdinaryList() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        cloud.protocolBody = ["version": 7, "phones": true, "directMessagesV1": true, "leadConversationV1": true]
        cloud.showCard = false
        await list.load()
        let home = list.home(.all, matching: "")
        XCTAssertEqual(home.agents.count, 1)
        XCTAssertEqual(home.agents.first?.task?.space?.id, "studio")
        let binding = try XCTUnwrap(list.leadBinding(for: task))
        XCTAssertEqual(binding.space, "studio")
        cloud.noTasks = true
        await list.load()
        XCTAssertTrue(list.incomplete)
        XCTAssertNotNil(list.task(for: binding))
        XCTAssertNotNil(list.destination(task))
        XCTAssertEqual(list.home(.all, matching: "").agents.first?.displayID, home.agents.first?.displayID)
        let old = cloud.leads
        cloud.leads = []
        await list.load()
        XCTAssertNil(list.task(for: binding))
        cloud.leads = old
        await list.load()
        XCTAssertTrue(list.tasks.isEmpty)
    }

    func testStoppedLeadRemainsReadableAlongsideAnOldTaskUntilRevoked() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        cloud.leads[0]["status"] = "stopped"
        cloud.leads[0]["directMessagesV1"] = nil
        let paper = "task_0123456789"
        cloud.rows = [[
            "id": paper, "title": "Papier", "agent": "codex", "status": "stopped", "owner": "mac", "wanted": "mac",
            "space": ["id": "studio", "name": "Studio", "order": 0]
        ]]
        await list.load()
        let home = list.home(.all, matching: "")
        XCTAssertEqual(home.history.flatMap(\.tasks).map(\.id), [paper])
        XCTAssertEqual(home.agents.count, 1)
        let lead = try XCTUnwrap(home.agents.first?.task)
        XCTAssertEqual(lead.id, task)
        XCTAssertTrue(list.currentLead(lead))
        XCTAssertEqual(list.journal(of: lead).last?.seq, 6)
        XCTAssertNil(list.destination(lead.id))
        XCTAssertTrue(list.requests(lead).isEmpty)
        XCTAssertNil(list.page(in: home, selected: nil))
        XCTAssertEqual(cloud.headers, [generation, generation])
        cloud.leads = []
        await list.load()
        let remaining = list.home(.all, matching: "")
        XCTAssertEqual(remaining.agents.count, 1)
        XCTAssertNil(remaining.agents.first?.task)
        XCTAssertEqual(remaining.agents.first?.displayID, home.agents.first?.displayID)
        XCTAssertNil(list.leadBinding(for: task))
        XCTAssertTrue(list.journal(of: lead).isEmpty)
        XCTAssertEqual(remaining.historyCount, 1)
        XCTAssertEqual(cloud.headers, [generation, generation])
        XCTAssertTrue(cloud.writes.isEmpty)
    }

    func testReadingFollowsLeadAccessAcrossOfferExpiryButNeverAcrossVisits() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        await list.load()
        let row = try XCTUnwrap(list.tasks.first)
        let request = try XCTUnwrap(list.requests(row).first)
        let readings = list.notes.readings
        let visit = try XCTUnwrap(readings.visit(task))
        let activation = try XCTUnwrap(list.notes.activation)
        let binding = try XCTUnwrap(list.leadBinding(for: task))
        let route = SessionRoute(id: task, binding: binding)
        let mark = ThreadMark(line: .journal(5), offset: 94, through: 6)
        readings.remember(mark, in: task, visit: visit)
        let offered = cloud.leads
        XCTAssertNil(list.switchSpace(to: nil, leaving: route))
        cloud.leads[0]["directMessagesV1"] = nil
        await list.load()
        XCTAssertEqual(request.availability(in: list), .readOnly)
        XCTAssertTrue(list.notes.isActive(activation, in: task, visit: request.visit))
        XCTAssertNotNil(list.readableTask(row, visit: visit))
        XCTAssertEqual(list.switchSpace(to: "studio", leaving: nil), route)
        XCTAssertEqual(readings.mark(task), mark)

        cloud.leads = offered
        await list.load()
        XCTAssertEqual(request.availability(in: list), .open)
        XCTAssertNotNil(list.readableTask(row, visit: visit))
        XCTAssertEqual(readings.mark(task), mark)

        XCTAssertNil(list.switchSpace(to: nil, leaving: route))
        list.withdrawLead(task)
        XCTAssertNil(list.readableTask(row, visit: visit))
        XCTAssertNil(readings.mark(task))
        await list.load()
        let next = try XCTUnwrap(readings.visit(task))
        XCTAssertNil(list.switchSpace(to: "studio", leaving: nil))
        XCTAssertNil(list.task(for: binding))
        XCTAssertNotEqual(next, visit)
        XCTAssertNil(list.readableTask(row, visit: visit))
        let restored = try XCTUnwrap(list.readableTask(row, visit: next))
        let fresh = try XCTUnwrap(list.requests(restored).first)
        XCTAssertEqual(fresh.id, request.id)
        XCTAssertFalse(list.notes.isActive(activation, in: task, visit: request.visit))
        XCTAssertTrue(list.notes.isActive(activation, in: task, visit: fresh.visit))
        XCTAssertNil(request.current(in: list))
        XCTAssertEqual(request.availability(in: list), .closed)
        XCTAssertFalse(request.availability(in: list).canSend("Mat", photos: .init()))
        XCTAssertNotNil(fresh.current(in: list))
        XCTAssertEqual(fresh.availability(in: list), .open)
        readings.remember(mark, in: task, visit: visit)
        XCTAssertNil(readings.mark(task))
        XCTAssertTrue(cloud.writes.isEmpty)
    }

    func testAnOpenLeadReplyTracksTheCurrentOffer() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        await list.load()
        let lead = try XCTUnwrap(list.tasks.first)
        let request = try XCTUnwrap(list.requests(lead).first)
        let wait = request.wait
        XCTAssertEqual(request.availability(in: list), .open)
        list.notes.value.edit("Oui", in: task, wait: wait.id)
        XCTAssertTrue(list.asks(wait, in: lead, among: list.waits(lead)))

        let offered = cloud.leads
        cloud.leads[0]["directMessagesV1"] = nil
        await list.load()
        XCTAssertTrue(list.currentLead(lead))
        XCTAssertEqual(list.digests[task]?.question, wait)
        XCTAssertFalse(list.asks(wait, in: lead, among: list.waits(lead)))
        XCTAssertEqual(request.availability(in: list), .readOnly)
        XCTAssertFalse(request.availability(in: list).canSend("Oui", photos: list.notes.draftPhotos(task, wait: wait.id)))
        let refusal = await list.reply("Oui", pictures: [], to: lead, target: .wait(wait)) { list.waits(lead) }
        XCTAssertNotNil(refusal)

        cloud.leads = offered
        await list.load()
        XCTAssertTrue(list.asks(wait, in: lead, among: list.waits(lead)))
        XCTAssertEqual(request.availability(in: list), .open)
        XCTAssertEqual(list.notes.value.text(task, wait: wait.id), "Oui")
        XCTAssertTrue(cloud.writes.isEmpty)

        cloud.leads = []
        await list.load()
        XCTAssertFalse(list.asks(wait, in: lead, among: [wait]))
        XCTAssertEqual(request.availability(in: list), .closed)
    }

    func testRenewedOfferDoesNotReopenAQuestionClosedWhileReadOnly() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        await list.load()
        let row = try XCTUnwrap(list.tasks.first)
        let request = try XCTUnwrap(list.requests(row).first)
        let wait = request.wait.id
        let photo = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([1])))
        list.notes.value.edit("Oui", in: task, wait: wait)
        list.notes.attach([photo], in: task, wait: wait)
        let offered = cloud.leads
        cloud.leads[0]["directMessagesV1"] = nil
        await list.load()
        XCTAssertEqual(request.availability(in: list), .readOnly)

        let journal = list.journal(of: row)
        let close = NiruxCloud.Entry(seq: try XCTUnwrap(journal.last).seq + 1, data: .waitClosed(wait, by: nil))
        list.takeJournal(journal + [close], for: task, visit: list.visits[task])
        XCTAssertEqual(request.availability(in: list), .closed)
        cloud.leads = offered
        await list.load()
        XCTAssertNotNil(list.destination(task))
        XCTAssertNotNil(request.current(in: list))
        XCTAssertEqual(request.availability(in: list), .closed)
        XCTAssertEqual(list.notes.value.text(task, wait: wait), "Oui")
        XCTAssertEqual(list.notes.value.pictures(task, wait: wait), [photo.id])
        XCTAssertTrue(cloud.writes.isEmpty)
    }

    func testOpenReplyObservesOfferExpiryWithoutAnotherLoad() async throws {
        let cloud = try LeadFixture()
        cloud.clock.withLock { $0.addTimeInterval(119.99) }
        let list = try phone(cloud)
        await list.load()
        let lead = try XCTUnwrap(list.tasks.first)
        let wait = try XCTUnwrap(list.requests(lead).first?.wait)
        let journal = list.journal(of: lead)
        list.notes.value.edit("Oui", in: task, wait: wait.id)

        let changed = OSAllocatedUnfairLock(initialState: false)
        let open = withObservationTracking {
            list.asks(wait, in: lead, among: list.waits(lead))
        } onChange: {
            changed.withLock { $0 = true }
        }
        XCTAssertTrue(open)
        cloud.clock.withLock { $0.addTimeInterval(0.01) }
        try await waitUntil("Reply observes the expired Lead offer", timeout: 5) { changed.withLock { $0 } }
        XCTAssertFalse(list.asks(wait, in: lead, among: list.waits(lead)))
        XCTAssertTrue(list.currentLead(lead))
        XCTAssertEqual(list.journal(of: lead), journal)
        XCTAssertEqual(list.notes.value.text(task, wait: wait.id), "Oui")
        XCTAssertEqual(cloud.leadReads, 1)
        XCTAssertTrue(cloud.writes.isEmpty)
    }

    func testTwoMinuteOfferExpiresWithoutClosingTheThreadOrReplayingDrafts() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        await list.load()
        let row = try XCTUnwrap(list.tasks.first)
        let binding = try XCTUnwrap(list.leadBinding(for: task))
        let wait = try XCTUnwrap(list.digests[task]?.question)
        let initial = list.journal(of: row)
        cloud.clock.withLock { $0.addTimeInterval(119.99) }
        let target = try XCTUnwrap(list.destination(task))
        let message = NiruxCloud.DirectMessage(id: UUID(), to: target, text: "Wait for me", images: [])
        list.notes.value.edit(message.text, in: task)
        cloud.clock.withLock { $0.addTimeInterval(0.01) }
        XCTAssertNil(list.destination(task))
        XCTAssertNotNil(list.enqueue(message, in: task))
        let failure = await list.reply("Yes", pictures: [], to: row, target: .wait(wait)) { [wait] }
        XCTAssertNotNil(failure)
        await list.load()
        XCTAssertEqual(list.journal(of: row), initial)
        XCTAssertNotNil(list.task(for: binding))
        XCTAssertTrue(list.requests(row).isEmpty)
        cloud.leads[0]["directMessagesV1"] = nil
        await list.load()
        XCTAssertNotNil(list.task(for: binding))
        XCTAssertEqual(list.notes.value.text(task), message.text)
        cloud.leads[0]["directMessagesV1"] = ["mode": "send", "target": target.target.uuidString, "seenAt": "2026-12-16T13:02:00.000Z"]
        await list.load()
        XCTAssertNotNil(list.destination(task))
        XCTAssertNotNil(list.task(for: binding))
        XCTAssertTrue(cloud.writes.isEmpty)
    }

    func testAnOfferThatExpiresDuringUploadLeavesAnUnsentDraft() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        await list.load()
        let target = try XCTUnwrap(list.destination(task))
        let image = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .png, bytes: Data([1])))
        let message = NiruxCloud.DirectMessage(id: UUID(), to: target, text: "Use it", images: [image.id])
        list.notes.value.edit(message.text, in: task)
        list.notes.attach([image], in: task, wait: nil)
        cloud.holdImage = true
        XCTAssertNil(list.enqueue(message, in: task))
        try await waitUntil("upload before offer expires") { cloud.held != nil }
        cloud.clock.withLock { $0.addTimeInterval(120) }
        cloud.held?.resume()
        try await waitUntil("draft held after upload") { list.sendingDirect.isEmpty }
        cloud.holdImage = false
        cloud.leads[0]["directMessagesV1"] = ["mode": "send", "target": target.target.uuidString, "seenAt": "2026-12-16T13:02:00.000Z"]
        await list.load()
        XCTAssertNotNil(list.destination(task))
        XCTAssertTrue(list.notes.value.letters.isEmpty)
        let draft = try XCTUnwrap(list.notes.value.recoveredDrafts.first)
        XCTAssertEqual(draft.text, message.text)
        XCTAssertEqual(draft.images, [image.id])
        XCTAssertTrue(list.sendingDirect.isEmpty)
        XCTAssertEqual(cloud.writes, ["images"])
    }

    func testServerWithdrawalOfAnOfferNeedsAFreshListingBeforeSendingAgain() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        await list.load()
        let binding = try XCTUnwrap(list.leadBinding(for: task))
        let target = try XCTUnwrap(list.destination(task))
        let message = NiruxCloud.DirectMessage(id: UUID(), to: target, text: "Once", images: [])
        list.notes.value.edit(message.text, in: task)
        cloud.refuseDirect = true
        XCTAssertNil(list.enqueue(message, in: task))
        try await waitUntil("withdrawn offer") { list.sendingDirect.isEmpty }
        XCTAssertNil(list.destination(task))
        XCTAssertNotNil(list.task(for: binding))
        XCTAssertTrue(list.notes.value.letters.isEmpty)
        let draft = try XCTUnwrap(list.notes.value.recoveredDrafts.first)
        XCTAssertEqual(draft.task, task)
        XCTAssertEqual(draft.id, message.id)
        XCTAssertEqual(draft.text, message.text)
        XCTAssertEqual(draft.address.target, target.target)
        cloud.refuseDirect = false
        await list.load()
        XCTAssertNotNil(list.destination(task))
        XCTAssertEqual(list.notes.value.recoveredDrafts, [draft])
        XCTAssertTrue(list.sendingDirect.isEmpty)
        XCTAssertEqual(cloud.writes, ["direct"])
    }

    func testAReceiptLostAfterSubmissionStaysUnconfirmedUntilTheJournalProvesIt() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        await list.load()
        let target = try XCTUnwrap(list.destination(task))
        let message = NiruxCloud.DirectMessage(id: UUID(), to: target, text: "Once", images: [])
        list.notes.value.edit(message.text, in: task)
        cloud.loseReceipt = true
        XCTAssertNil(list.enqueue(message, in: task))
        try await waitUntil("unconfirmed direct send") { list.sendingDirect.isEmpty }
        XCTAssertEqual(list.notes.value.letters.first?.phase, .unconfirmed)
        list.setSelected(false)
        cloud.loseReceipt = false
        let restored = TaskList(link: list.link) { _ in }
        restored.notes.restore(list.link.phone, in: NoteFiles(root: root, defaults: UserDefaults(suiteName: root.lastPathComponent)!, protection: []))
        XCTAssertEqual(restored.notes.value.letters.first?.phase, .unconfirmed)
        await restored.load()
        XCTAssertNotNil(restored.destination(task))
        restored.retryDirect(message.id)
        XCTAssertTrue(restored.sendingDirect.isEmpty)
        XCTAssertNil(restored.notes.value.nextLetter(task))
        restored.reconcileDirect(task, journal: [.init(seq: 7, data: .direct(message))])
        XCTAssertEqual(restored.notes.value.letters.first?.phase, .recorded(.queued))
        XCTAssertEqual(cloud.writes, ["direct"])
    }

    func testAMessageStillQueuedWhenItsThreadClosesStaysInDraftsAndIsNeverSentAgain() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        await list.load()
        let target = try XCTUnwrap(list.destination(task))
        let image = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .png, bytes: Data([1])))
        let message = NiruxCloud.DirectMessage(id: UUID(), to: target, text: "Book Friday", images: [image.id])
        list.notes.value.edit(message.text, in: task)
        list.notes.attach([image], in: task, wait: nil)
        XCTAssertNil(list.enqueue(message, in: task))
        try await waitUntil("queued on the server") { list.sendingDirect.isEmpty }
        XCTAssertEqual(list.notes.value.letters.first?.phase, .recorded(.queued))
        XCTAssertEqual(list.draftCount, 0)

        let sent = cloud.writes
        cloud.leads = []
        await list.load()
        list.setSelected(false)
        let restored = TaskList(link: list.link) { _ in }
        restored.notes.restore(list.link.phone, in: NoteFiles(root: root, defaults: UserDefaults(suiteName: root.lastPathComponent)!, protection: []))
        await restored.load()
        restored.flushOutbox()
        let left = try XCTUnwrap(restored.home(.drafts, matching: "").leftovers.first)
        XCTAssertEqual(left.text, message.text)
        XCTAssertEqual(left.delivery, .queued)
        XCTAssertEqual(restored.notes.pictures(left.images), [image])
        XCTAssertEqual(restored.draftCount, 1)
        XCTAssertTrue(restored.sendingDirect.isEmpty)
        XCTAssertEqual(cloud.writes, sent)
        XCTAssertTrue(restored.notes.commit { $0.discard(left) })
        XCTAssertEqual(restored.draftCount, 0)
    }

    func testAReplyKeptFromAClosedThreadSaysWhetherItMayHaveArrived() async throws {
        enum Send { case lost, refused, photoFailed, answeredElsewhere, answeredWithPhoto }
        let cases: [([Send], PhoneNotes.Leftover.Delivery)] = [
            ([], .unsent), ([.refused], .unsent), ([.photoFailed], .unsent), ([.answeredElsewhere], .unsent), ([.lost], .unconfirmed), ([.lost, .refused], .unconfirmed),
            ([.lost, .answeredElsewhere], .unsent), ([.lost, .answeredWithPhoto], .unconfirmed)
        ]
        for (sends, delivery) in cases {
            try? FileManager.default.removeItem(at: root)
            let cloud = try LeadFixture()
            let list = try phone(cloud)
            await list.load()
            let image = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .png, bytes: Data([1])))
            list.notes.value.edit("Friday", in: task, wait: "question-1")
            for send in sends {
                let row = try XCTUnwrap(list.tasks.first)
                let question = try XCTUnwrap(list.digests[task]?.question)
                cloud.loseReceipt = send == .lost
                cloud.refuseDirect = send == .refused
                cloud.failImage = send == .photoFailed
                cloud.earlierAnswer = send == .answeredElsewhere ? "Monday" : nil
                cloud.earlierPhoto = send == .answeredWithPhoto ? image.id : nil
                let reads = cloud.journalReads
                let failure = await list.reply("Friday", pictures: send == .photoFailed ? [image] : [], to: row, target: .wait(question)) { [question] }
                XCTAssertNotNil(failure)
                if send == .answeredElsewhere || send == .answeredWithPhoto {
                    // A recorded answer starts its own refresh, even when it differs from ours.
                    try await waitUntil("the receipt's journal refresh") { cloud.journalReads > reads }
                } else {
                    await list.load()
                }
            }
            XCTAssertEqual(cloud.writes, sends.map { $0 == .photoFailed ? "images" : "commands" })

            list.setSelected(false)
            cloud.leads = []
            let restored = TaskList(link: list.link) { _ in }
            restored.notes.restore(list.link.phone, in: NoteFiles(root: root, defaults: UserDefaults(suiteName: root.lastPathComponent)!, protection: []))
            await restored.load()
            let left = try XCTUnwrap(restored.home(.drafts, matching: "").leftovers.first)
            XCTAssertEqual(left.text, "Friday")
            XCTAssertEqual(left.delivery, delivery, "\(sends)")
            XCTAssertEqual(cloud.writes.count, sends.count)
            restored.notes.finishSaving()
        }
    }

    func testAReplyTheServerRecordedLeavesNoMark() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        await list.load()
        let row = try XCTUnwrap(list.tasks.first)
        let question = try XCTUnwrap(list.digests[task]?.question)
        list.notes.value.edit("Friday", in: task, wait: question.id)
        let failure = await list.reply("Friday", pictures: [], to: row, target: .wait(question)) { [question] }
        XCTAssertNil(failure)
        list.notes.clearSubmitted(.init(after: 6, wait: question.id, text: "Friday", images: []), in: task)
        XCTAssertFalse(list.notes.value.hasDraft(task))
        XCTAssertNil(list.notes.value.sentReply(to: question.id, in: task))
    }

    func testAReplyThatCantBeSavedFirstIsNotSent() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        await list.load()
        let row = try XCTUnwrap(list.tasks.first)
        let question = try XCTUnwrap(list.digests[task]?.question)
        list.notes.value.edit("Friday", in: task, wait: question.id)
        list.notes.finishSaving()
        let folder = NoteFiles(root: root, defaults: UserDefaults(suiteName: root.lastPathComponent)!, protection: []).directory.path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
        let failure = await list.reply("Friday", pictures: [], to: row, target: .wait(question)) { [question] }
        XCTAssertNotNil(failure)
        XCTAssertEqual(cloud.writes, [])
        XCTAssertNil(list.notes.value.sentReply(to: question.id, in: task))
        XCTAssertEqual(list.notes.value.text(task, wait: question.id), "Friday")
    }

    func testRevocationAndReassociationKeepDraftsIsolatedFromTheNextGeneration() async throws {
        let cloud = try LeadFixture()
        cloud.showCard = false
        let list = try phone(cloud)
        await list.load()
        let binding = try XCTUnwrap(list.leadBinding(for: task))
        let target = try XCTUnwrap(list.destination(task))
        list.notes.value.edit("First only", in: task)
        let message = NiruxCloud.DirectMessage(id: UUID(), to: target, text: "First only", images: [])
        XCTAssertTrue(list.notes.value.stage(message, in: task))
        let image = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .png, bytes: Data([1])))
        list.notes.value.edit("Only this question", in: task, wait: "question-1")
        list.notes.attach([image], in: task, wait: "question-1")
        let first = cloud.leads[0]
        cloud.leads = []
        await list.load()
        XCTAssertNil(list.task(for: binding))
        XCTAssertTrue(list.notes.value.letters.isEmpty)
        XCTAssertEqual(list.notes.value.recoveredDrafts.first?.text, "First only")
        XCTAssertEqual(list.notes.value.text(task, wait: "question-1"), "Only this question")
        XCTAssertEqual(list.notes.value.pictures(task, wait: "question-1"), [image.id])
        XCTAssertTrue(list.notes.missing([image.id]).isEmpty)
        XCTAssertEqual(list.notes.value.leftovers.map(\.text), ["Only this question", "First only"])
        XCTAssertEqual(list.draftCount, 2)
        XCTAssertEqual(list.home(.drafts, matching: "").count, 2)
        XCTAssertEqual(list.home(.drafts, matching: "lead first").leftovers.map(\.text), ["First only"])
        XCTAssertTrue(list.home(.all, matching: "").leftovers.isEmpty)
        cloud.leads = [first]
        await list.load()
        XCTAssertNil(list.destination(task))
        XCTAssertEqual(list.draftCount, 2)
        var changed = first
        var access = try XCTUnwrap(first["leadConversationV1"] as? [String: String])
        access["generation"] = UUID().uuidString
        changed["leadConversationV1"] = access
        cloud.leads = [changed]
        await list.load()
        XCTAssertNil(list.destination(task))
        XCTAssertNil(list.digests[task])
        let newID = "task_fiction00002"
        let newTarget = UUID().uuidString
        access["target"] = newTarget
        changed["leadConversationV1"] = access
        changed["id"] = newID
        changed["directMessagesV1"] = ["mode": "send", "target": newTarget, "seenAt": "2026-12-16T13:00:00.000Z"]
        cloud.leads = [changed]
        await list.load()
        XCTAssertNotNil(list.destination(newID))
        XCTAssertEqual(list.leadBinding(for: newID)?.agentID, binding.agentID)
        XCTAssertNil(list.task(for: binding))
        XCTAssertFalse(list.notes.value.hasDraft(newID))
        XCTAssertFalse(list.notes.value.owns(image.id, in: newID))
        XCTAssertTrue(cloud.writes.isEmpty)
    }

    func testReturningToThePairingDuringAnUploadCannotCompleteTheOldReply() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        await list.load()
        let row = try XCTUnwrap(list.tasks.first)
        let question = try XCTUnwrap(list.digests[task]?.question)
        let image = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .png, bytes: Data([1])))
        list.notes.value.edit("Use it", in: task, wait: question.id)
        list.notes.attach([image], in: task, wait: question.id)
        cloud.holdImage = true
        let sent = Task { await list.reply("Use it", pictures: [image], to: row, target: .wait(question)) { [question] } }
        try await waitUntil("image upload held") { cloud.held != nil }
        list.setSelected(false)
        list.setSelected(true)
        await list.load()
        cloud.held?.resume()
        let failure = await sent.value
        XCTAssertNotNil(failure)
        XCTAssertEqual(cloud.writes, ["images"])
        XCTAssertEqual(list.notes.value.text(task, wait: question.id), "Use it")
        XCTAssertTrue(list.notes.value.owns(image.id, in: task))
        XCTAssertFalse(list.notes.value.owns(image.id, in: "other"))
    }

    func testAQuestionReplacedDuringUploadCannotTakeTheOldReply() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        await list.load()
        let row = try XCTUnwrap(list.tasks.first)
        let request = try XCTUnwrap(list.requests(row).first)
        let route = try XCTUnwrap(SessionRoute(request, writes: true, in: list))
        let image = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .png, bytes: Data([1])))
        list.notes.value.edit("Use it", in: task, wait: request.wait.id)
        list.notes.attach([image], in: task, wait: request.wait.id)
        cloud.holdImage = true
        let sent = Task { await list.reply("Use it", pictures: [image], to: row, target: .wait(request.wait)) { list.waits(row) } }
        try await waitUntil("image upload held") { cloud.held != nil }
        list.remember(.reply(request.wait), in: task)
        XCTAssertNil(list.switchSpace(to: nil, leaving: route))
        let journal = list.journal(of: row)
        let last = try XCTUnwrap(journal.last).seq
        list.takeJournal(journal + [
            .init(seq: last + 1, data: .waitClosed(request.wait.id, by: nil)), .init(seq: last + 2, data: .waitOpened("question-2"))
        ], for: task, visit: list.visits[task])
        XCTAssertEqual(list.switchSpace(to: "studio", leaving: nil)?.question(in: list), request.wait)
        XCTAssertNotEqual(request.availability(in: list), .open)
        cloud.held?.resume()
        let failure = await sent.value
        XCTAssertNotNil(failure)
        XCTAssertEqual(cloud.writes, ["images"])
        XCTAssertEqual(list.notes.value.text(task, wait: request.wait.id), "Use it")
        XCTAssertEqual(list.notes.value.pictures(task, wait: request.wait.id), [image.id])
        XCTAssertFalse(list.notes.value.draftReplies(task).contains("question-2"))
    }

    func testAReplyRouteFollowsTheOfferAndEndsWithItsVisit() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        await list.load()
        let row = try XCTUnwrap(list.tasks.first)
        let request = try XCTUnwrap(list.requests(row).first)
        let route = try XCTUnwrap(SessionRoute(request, writes: true, in: list))
        XCTAssertEqual(route.question(in: list), request.wait)
        list.notes.value.edit("Oui", in: task, wait: request.wait.id)
        XCTAssertEqual(list.draftedQuestion(in: task), request.wait)

        cloud.clock.withLock { $0.addTimeInterval(121) }
        await list.load()
        XCTAssertTrue(route.isCurrent(in: list))
        XCTAssertEqual(route.question(in: list), request.wait)
        XCTAssertEqual(request.availability(in: list), .readOnly)
        XCTAssertNil(SessionRoute(request, writes: true, in: list))
        XCTAssertNil(list.draftedQuestion(in: task))
        let offered = cloud.leads
        var offer = try XCTUnwrap(offered[0]["directMessagesV1"] as? [String: Any])
        offer["seenAt"] = cloud.clock.withLock { $0 }.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        cloud.leads[0]["directMessagesV1"] = offer
        await list.load()
        XCTAssertEqual(route.question(in: list), request.wait)

        list.withdrawLead(task)
        await list.load()
        XCTAssertNotNil(list.readableTask(row, visit: list.notes.readings.visit(task)))
        XCTAssertFalse(route.isCurrent(in: list))
        XCTAssertNil(route.question(in: list))
        XCTAssertNil(list.restorableSpace(route))

        cloud.leads = []
        await list.load()
        let profile = try XCTUnwrap(list.home(.all, matching: "").portraits.first)
        XCTAssertTrue(profile.isLead)
        XCTAssertNil(profile.task)
        let card = SessionRoute(profile, in: list)
        XCTAssertNotNil(list.card(for: card))
        XCTAssertNil(card.question(in: list))
        XCTAssertNil(list.space(of: route))
        XCTAssertTrue(cloud.writes.isEmpty)
    }

    func testTheOpeningMustMatchBeforeTheOutboxCanSend() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        await list.load()
        let original = try XCTUnwrap(list.destination(task))
        let staged = NiruxCloud.DirectMessage(id: UUID(), to: original, text: "Studio only", images: [])
        list.notes.value.edit(staged.text, in: task)
        XCTAssertTrue(list.notes.value.stage(staged, in: task))
        list.setSelected(false)
        list.setSelected(true)
        cloud.journalSpace = "garden"
        await list.load()
        XCTAssertNil(list.destination(task))
        XCTAssertNil(list.digests[task])
        XCTAssertTrue(cloud.writes.isEmpty)
        XCTAssertTrue(list.sendingDirect.isEmpty)
    }

    func testAnOfferIsRequiredAndOnlyAnOpenAgentQuestionCanTakeAReply() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        for (author, text, closed) in [("user", "Why?", false), ("agent", "> Continue?", false),
                                       ("agent", "Ready.", false), ("agent", "Continue?", true)] {
            cloud.author = author
            cloud.words = text
            cloud.closed = closed
            await list.load()
            let row = try XCTUnwrap(list.tasks.first)
            XCTAssertTrue(list.requests(row).isEmpty)
            if let wait = list.waits(row).first {
                let error = await list.reply("Yes", pictures: [], to: row, target: .wait(wait)) { [wait] }
                XCTAssertNotNil(error)
            }
            list.setSelected(false)
            list.setSelected(true)
        }
        cloud.closed = false
        cloud.leads[0]["directMessagesV1"] = nil
        await list.load()
        let row = try XCTUnwrap(list.tasks.first)
        let wait = try XCTUnwrap(list.digests[task]?.question)
        XCTAssertTrue(list.requests(row).isEmpty)
        let error = await list.reply("Yes", pictures: [], to: row, target: .wait(wait)) { [wait] }
        XCTAssertNotNil(error)
        XCTAssertTrue(cloud.writes.isEmpty)
    }

    func testPermissionNeedsTheOwnerAndRejectsText() async throws {
        let cloud = try LeadFixture()
        cloud.permission = true
        let list = try phone(cloud)
        await list.load()
        let row = try XCTUnwrap(list.tasks.first)
        let wait = try XCTUnwrap(list.waits(row).first)
        let error = await list.reply("Yes", pictures: [], to: row, target: .wait(wait)) { [wait] }
        XCTAssertNotNil(error)
        let request = try XCTUnwrap(list.requests(row).first)
        let accepted = await list.answer(request, allow: true)
        XCTAssertFalse(accepted)
        XCTAssertEqual(cloud.ownerChecks, 1)
        XCTAssertTrue(cloud.writes.isEmpty)
        let denied = await list.answer(request, allow: false)
        XCTAssertTrue(denied)
        XCTAssertEqual(cloud.writes, ["commands"])
        XCTAssertEqual(cloud.ownerChecks, 1)
    }

    func testDelayedPermissionCannotBorrowANewVisitEvenWithTheSameWait() async throws {
        let cloud = try LeadFixture()
        cloud.permission = true
        let list = try phone(cloud)
        await list.load()
        let row = try XCTUnwrap(list.tasks.first)
        let old = try XCTUnwrap(list.requests(row).first)
        XCTAssertTrue(old.canDecide(in: list))
        old.decide(true, in: list)
        list.withdrawLead(task)
        await list.load()
        let fresh = try XCTUnwrap(list.requests(row).first)
        XCTAssertEqual(old.wait, fresh.wait)
        XCTAssertNotEqual(old.visit, fresh.visit)
        XCTAssertNil(old.current(in: list))
        XCTAssertFalse(old.canDecide(in: list))
        for allow in [true, false] {
            let accepted = await list.answer(old, allow: allow)
            XCTAssertFalse(accepted)
        }
        XCTAssertEqual(cloud.ownerChecks, 0)
        XCTAssertTrue(cloud.writes.isEmpty)
        XCTAssertTrue(fresh.canDecide(in: list))
        let denied = await list.answer(fresh, allow: false)
        XCTAssertTrue(denied)
        XCTAssertEqual(cloud.writes, ["commands"])
    }

    func testOwnerConfirmationCannotCrossLeadWithdrawalOrOfferExpiry() async throws {
        for withdraw in [false, true] {
            let cloud = try LeadFixture()
            cloud.permission = true
            cloud.holdOwner = true
            let list = try phone(cloud)
            await list.load()
            let row = try XCTUnwrap(list.tasks.first)
            let request = try XCTUnwrap(list.requests(row).first)
            let approval = Task { await list.answer(request, allow: true) }
            try await waitUntil("Lead owner check") { cloud.owner != nil }
            if withdraw {
                list.withdrawLead(task)
                await list.load()
                let fresh = try XCTUnwrap(list.requests(row).first)
                XCTAssertNotEqual(fresh.visit, request.visit)
                XCTAssertTrue(fresh.canDecide(in: list))
            } else {
                cloud.clock.withLock { $0.addTimeInterval(120) }
                XCTAssertNotNil(request.current(in: list))
            }
            XCTAssertFalse(request.canDecide(in: list))
            cloud.owner?.resume(returning: .confirmed)
            let accepted = await approval.value
            XCTAssertFalse(accepted)
            XCTAssertEqual(cloud.ownerChecks, 1)
            XCTAssertTrue(cloud.writes.isEmpty)
            XCTAssertNil(list.refusal(request.wait, in: row))
            XCTAssertTrue(list.permissionConflicts.isEmpty)
        }
    }

    func testNoThreadClosesWhileAPhotoIsTaken() async throws {
        let cloud = try LeadFixture()
        cloud.showCard = false
        let list = try phone(cloud)
        await list.load()
        let visit = try XCTUnwrap(list.notes.readings.visit(task))
        cloud.hold = true
        let underWay = Task { await list.load() }
        try await waitUntil("journal held") { cloud.held != nil }
        list.setTakingPhoto(true)
        (cloud.hold, cloud.noJournal) = (false, true)
        cloud.held?.resume()
        await underWay.value
        XCTAssertEqual(list.notes.readings.visit(task), visit)
        let live = LiveTask(id: task, journal: [])
        let following = Task { await live.follow(through: list, activation: list.notes.activation) }
        try await waitUntil("lost read") { live.trouble != nil }
        XCTAssertEqual(list.notes.readings.visit(task), visit)
        cloud.noJournal = false
        try await waitUntil("thread read again") { live.trouble == nil }
        following.cancel()
        await following.value
        cloud.leads.removeAll()
        await list.load()
        XCTAssertEqual(list.notes.readings.visit(task), visit)
        list.setTakingPhoto(false)
        try await waitUntil("list read after the photo") { list.tasks.isEmpty }
    }

    func testLostAccessDuringAReadCannotRestoreAnOldThread() async throws {
        let cloud = try LeadFixture()
        let list = try phone(cloud)
        cloud.hold = true
        let old = Task { await list.load() }
        try await waitUntil("first journal held") { cloud.held != nil }
        cloud.leads.removeAll()
        await list.load()
        cloud.held?.resume()
        await old.value
        XCTAssertTrue(list.tasks.isEmpty)
        XCTAssertNil(list.digests[task])
        XCTAssertNil(list.destination(task))
    }
}

@MainActor
private final class LeadFixture {
    let fixture: [String: Any]
    var pairings = PhonePairings()
    let clock: OSAllocatedUnfairLock<Date>
    var wrongSource: String?
    var checkStatus = 200
    var protocolBody: [String: Any]?
    var moreCards: [[String: Any]] = []
    var denyJournal = false
    var noTasks = false
    var noJournal = false
    var loseReceipt = false
    var refuseDirect = false
    var capability = "protocol"
    var leads: [[String: Any]]
    var card: [String: Any]
    var rows: [[String: Any]] = []
    var showCard = true
    private(set) var journalReads = 0
    var leadReads: Int { leadQueries.count }
    var leadQueries: [String?] = []
    var leadQueriesAtStop: [String?] = []
    var writeGrants: [String] = []
    var headers: [String?] = []
    var writes: [String] = []
    var hold = false
    var holdImage = false
    var failImage = false
    var earlierAnswer: String?
    var earlierPhoto: UUID?
    var permission = false
    var closed = false
    var ownerChecks = 0
    var holdOwner = false
    var owner: CheckedContinuation<OwnerCheck, Never>?
    var journalSpace: String?
    var author = "agent"
    var words = "Use the blue one?"
    var held: CheckedContinuation<Void, Never>?

    init() throws {
        clock = .init(initialState: try Date("2026-12-16T13:00:00.000Z", strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/lead-conversation.json")
        fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        leads = try XCTUnwrap(fixture["listed"] as? [[String: Any]])
        let presence = try XCTUnwrap(fixture["presence"] as? [String: Any])
        card = try XCTUnwrap((presence["agents"] as? [[String: Any]])?.first)
    }

    func removeAgyLeadSupport() throws {
        protocolBody = try XCTUnwrap(fixture["protocol"] as? [String: Any])
        protocolBody?["agyLeadConversationV1"] = nil
    }

    func mac(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let body = try request.httpBody.map { try JSONSerialization.jsonObject(with: $0) as? NSDictionary } ?? nil
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let pair: (String, String)
        switch (request.httpMethod, url.path) {
        case ("POST", "/leads"): pair = ("post", "created")
        case ("POST", "/tasks/task_fiction00001/direct/mac"):
            let action = try XCTUnwrap(body?["type"] as? String)
            let key = try XCTUnwrap(["poll": "pollHead", "take": "grant", "check": "checkResponse", "finish": "finished"][action])
            let wrong = try XCTUnwrap(fixture["wrongTarget"] as? [String: String])
            pair = action == "check" && body?["target"] as? String == wrong["target"] ? ("wrongTarget", "refused") : (action, key)
        case ("GET", "/tasks/task_fiction00001/journal"):
            let entry = try XCTUnwrap(["after=6": "answerEntry", "after=9": "permissionEntry"][url.query ?? ""])
            pair = ("journal", entry)
        case ("POST", "/tasks/task_fiction00001/commands/check"): pair = ("commandCheck", "checkResponse")
        case ("DELETE", "/leads/abcd0000-0000-4000-8000-000000000002"): pair = ("revoke", "afterRevocation")
        default:
            XCTFail("Unexpected Mac request to \(url.path)")
            throw URLError(.badURL)
        }
        let headers = fixture[pair.0 == "revoke" ? "revokeHeaders" : "macHeaders"] as? [String: String]
        for (name, value) in try XCTUnwrap(headers) where pair.0 != "post" {
            XCTAssertEqual(request.value(forHTTPHeaderField: name), value)
        }
        if pair.0 == "revoke" || pair.0 == "journal" {
            XCTAssertNil(body)
        } else {
            var example = try XCTUnwrap(fixture[pair.0] as? [String: Any])
            if pair.0 == "commandCheck", let entry = fixture["permissionEntry"] as? [String: Any],
               body?["seq"] as? Int == entry["seq"] as? Int { example["seq"] = entry["seq"] }
            let expected = try JSONSerialization.data(withJSONObject: example, options: .sortedKeys)
            let actual = try JSONSerialization.data(withJSONObject: try XCTUnwrap(body), options: .sortedKeys)
            if pair.0 == "post" {
                XCTAssertEqual(actual, expected)
            } else {
                XCTAssertEqual(String(decoding: actual, as: UTF8.self).lowercased(), String(decoding: expected, as: UTF8.self).lowercased())
            }
        }
        var status = pair.0 == "revoke" ? 204 : pair.0 == "post" ? 201 : 200
        if pair.1 == "checkResponse" { status = checkStatus }
        if pair.1 == "refused" { status = try XCTUnwrap(fixture["refusedStatus"] as? Int) }
        var result = try XCTUnwrap(fixture[status == 409 ? "refused" : pair.1])
        if pair.0 == "journal" { result = [result] }
        if pair.0 == "post", let wrongSource {
            var row = try XCTUnwrap(result as? [String: Any])
            var access = try XCTUnwrap(row["leadConversationV1"] as? [String: String])
            access["source"] = wrongSource
            row["leadConversationV1"] = access
            result = row
        }
        let data = status == 204 ? Data() : try JSONSerialization.data(withJSONObject: result)
        return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    func answer(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        func json(_ data: Any) throws -> (Data, URLResponse) { (try JSONSerialization.data(withJSONObject: data), response) }
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Nirux-Source"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test")
        switch url.path {
        case "/protocol":
            if let protocolBody { return try json(protocolBody) }
            return try json(try XCTUnwrap(fixture[capability]))
        case "/tasks":
            if noTasks { throw URLError(.badServerResponse) }
            XCTAssertEqual(url.query, "presence=1&away=1")
            return try json(["tasks": rows, "agents": (showCard ? [card] : []) + moreCards])
        case "/leads":
            XCTAssertEqual(request.httpMethod, "GET")
            leadQueries.append(url.query)
            if protocolBody == nil { XCTAssertEqual(url.query, "agy=1") }
            XCTAssertNil(request.httpBody)
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Nirux-Lead"))
            return try json(leads)
        default: break
        }
        headers.append(request.value(forHTTPHeaderField: "X-Nirux-Lead"))
        let requested = url.pathComponents[2]
        let row = try XCTUnwrap(leads.first { $0["id"] as? String == requested })
        let access = try XCTUnwrap(row["leadConversationV1"] as? [String: String])
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Nirux-Lead"), access["generation"]?.lowercased())
        if request.httpMethod != "GET" { writeGrants.append(try XCTUnwrap(request.value(forHTTPHeaderField: "X-Nirux-Lead"))) }
        if url.path.contains("/images/") {
            writes.append("images")
            if failImage { throw URLError(.networkConnectionLost) }
            if holdImage { await withCheckedContinuation { held = $0 } }
            return (Data(), response)
        }
        if url.lastPathComponent == "journal" {
            journalReads += 1
            if denyJournal {
                let body = try JSONSerialization.data(withJSONObject: try XCTUnwrap(fixture["refused"]))
                return (body, HTTPURLResponse(url: url, statusCode: 409, httpVersion: nil, headerFields: nil)!)
            }
            if hold { await withCheckedContinuation { held = $0 } }
            if noJournal { throw URLError(.networkConnectionLost) }
            guard url.query == "after=0" else { return try json([]) }
            let spaceID = journalSpace ?? (row["space"] as? [String: Any])?["id"] as? String ?? "studio"
            var page: [[String: Any]] = [
                ["seq": 1, "type": "task.created", "data": [:]],
                ["seq": 2, "type": "task.space", "data": ["space": ["id": spaceID, "name": "Studio", "order": 0]]],
                ["seq": 3, "type": "task.role", "data": ["role": ["kind": "lead"]]],
                ["seq": 4, "type": "side.speaks", "data": ["side": "mac", "protocol": 7]],
                ["seq": 5, "type": "message", "data": ["from": author, "text": words]],
                ["seq": 6, "type": "wait.opened", "data": ["wait": "question-1"]]
            ]
            if permission {
                page[5] = ["seq": 6, "type": "permission.requested", "data": ["requestId": "permission-1", "tool": "Bash", "summary": "git push"]]
            }
            if closed { page.append(["seq": 7, "type": "wait.closed", "data": ["wait": "question-1"]]) }
            return try json(page)
        }
        writes.append(url.lastPathComponent)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        if loseReceipt { throw URLError(.networkConnectionLost) }
        if refuseDirect { return (Data(), HTTPURLResponse(url: url, statusCode: 409, httpVersion: nil, headerFields: nil)!) }
        if url.lastPathComponent == "direct" {
            if body["type"] as? String == "interrupt" {
                leadQueriesAtStop = leadQueries
                return try json(["id": try XCTUnwrap(body["id"]), "state": "interrupted"])
            }
            let message = try XCTUnwrap(body["message"] as? [String: Any])
            return try json(["id": try XCTUnwrap(message["id"]), "state": "queued"])
        }
        XCTAssertEqual(url.lastPathComponent, "commands")
        var data = try XCTUnwrap(body["body"] as? [String: Any])
        if permission {
            XCTAssertEqual(data.removeValue(forKey: "type") as? String, "permission.answer")
            XCTAssertEqual(data["requestId"] as? String, "permission-1")
            XCTAssertEqual(data["allow"] as? Bool, false)
            return try json(["seq": 7, "type": "permission.answered", "data": data])
        }
        XCTAssertEqual(data.removeValue(forKey: "type") as? String, "message")
        XCTAssertEqual(data["answers"] as? String, "question-1")
        data["from"] = "user"
        if let earlierAnswer { data["text"] = earlierAnswer }
        if let earlierPhoto { data["images"] = [earlierPhoto.uuidString] }
        return try json(["seq": 7, "type": "message", "data": data])
    }
}
