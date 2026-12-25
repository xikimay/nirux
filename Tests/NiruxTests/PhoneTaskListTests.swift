import CryptoKit
import NiruxCore
import XCTest
@testable import NiruxPhoneModel

@MainActor
final class PhoneTaskListTests: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let server = TaskServer()

    private func files() -> NoteFiles {
        // Why: macOS can deny complete protection even in a writable temporary directory.
        NoteFiles(root: root, defaults: UserDefaults(suiteName: root.lastPathComponent)!, protection: [])
    }

    func list(
        device: String = "one", host: String = "example.invalid", storage: NoteFiles? = nil,
        key: P256.Signing.PrivateKey = .init(), gone: @escaping (String?) -> Void = { _ in }
    ) throws -> TaskList {
        let phone = NiruxCloud.PairedPhone(.init(
            server: URL(string: "https://\(host)")!, device: device, secret: "unused",
            token: .init(clientID: "test", clientSecret: "test")
        ))
        let token = try JSONDecoder().decode(NiruxCloud.DeviceToken.self, from: Data(#"{"token":"test","expiresAt":"2099-12-10T11:00:00.000Z"}"#.utf8))
        let link = PhoneLink(phone, key: key, token: token, transport: { [server] in try await server.answer($0) })
        let list = TaskList(link: link, gone: gone)
        list.notes.restore(phone, in: storage ?? files())
        return list
    }

    func row(_ id: String, space: String, order: Int, name: String? = nil, status: String = "working", role: String? = nil) -> String {
        let field = role.map { #","role":\#($0)"# } ?? ""
        return #"""
        {"id":"\#(id)","title":"\#(id)","owner":"mac","wanted":"mac","agent":"codex","status":"\#(status)",
        "space":{"id":"\#(space)","name":"\#(name ?? space)","order":\#(order)}\#(field)}
        """#
    }

    func testFourAgentsAndNineSessionsOnlySurfaceTheQuestionAndPermission() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        let rows = (0..<13).map { index in
            row("item\(index)", space: index < 7 ? "A" : "B", order: index < 7 ? 0 : 1,
                status: index == 0 ? "needs-you" : "idle", role: index < 4 ? #"{"kind":"agent"}"# : nil)
                .replacingOccurrences(of: "codex", with: index < 4 ? "claude" : "codex")
        }
        let messages = ["Tout est prêt.", "Merci !", "Bien reçu.", "Done.", "Quel papier préfères-tu ?"]
        var pages: [String: String] = [:]
        for index in 0..<13 {
            let text = index < messages.count ? messages[index] : "Rapport envoyé."
            pages["item\(index)"] = #"""
            [{"seq":1,"type":"message","data":{"from":"agent","text":"\#(text)"}},
             {"seq":2,"type":"wait.opened","data":{"wait":"turn-1234567890123"}}]
            """#
        }
        pages["item5"] = #"[{"seq":1,"type":"permission.requested","data":{"requestId":"p","tool":"Read","summary":"notes.md"}}]"#
        await server.list(.presence(rows, []))
        await server.serve(pages)
        await list.load()
        let home = list.home(.all, matching: "")
        XCTAssertEqual(home.agents.count, 4)
        XCTAssertEqual(home.groups.flatMap(\.tasks).count, 9)
        XCTAssertEqual(list.home(.needsYou, matching: "").ordered.map(\.id), ["item4", "item5"])
        XCTAssertEqual(list.page(in: home, selected: nil)?.total, 2)
        XCTAssertEqual(list.activity(try XCTUnwrap(home.agents.first)), .idle)
        list.space = "A"
        XCTAssertEqual(list.home(.all, matching: "").ordered.count, 7)
        XCTAssertEqual(list.home(.all, matching: "item12").ordered.map(\.id), ["item12"])
        list.space = nil
        await server.serve(["item4": #"[{"seq":3,"type":"message","data":{"from":"user","text":"A","answers":"turn-1234567890123"}}]"#])
        await list.load()
        XCTAssertEqual(list.home(.needsYou, matching: "").ordered.map(\.id), ["item5"])
    }

    private static let questionJournal = #"""
    [{"seq":1,"type":"message","data":{"from":"agent","text":"Which one?"}},
     {"seq":2,"type":"wait.opened","data":{"wait":"turn-1"}}]
    """#

    func testHidingTheLastRequestLeavesTheQuestionOpen() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        await server.serve(["a": Self.questionJournal])
        await list.load()
        let task = try XCTUnwrap(list.tasks.first)
        let question = try XCTUnwrap(list.requests(task).first?.wait)
        list.setHidden(true, for: question, in: task)
        XCTAssertTrue(list.home(.needsYou, matching: "").isEmpty)
        XCTAssertTrue(list.asks(question, in: task, among: list.waits(task)))
        list.setHidden(false, for: question, in: task)
        XCTAssertEqual(list.requests(task).map(\.wait), [question])
        let commands = await server.commands
        XCTAssertEqual(commands, 0)
    }

    func testHiddenOccurrenceAndStaleListCannotHideTheNextQuestionOrAnotherTask() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        await server.serve(["a": Self.questionJournal, "b": Self.questionJournal])
        await list.load()
        let task = try XCTUnwrap(list.tasks.first)
        let old = try XCTUnwrap(list.digests["a"]?.question)
        XCTAssertNil(list.destination(task.id))
        XCTAssertTrue(list.asks(old, in: task, among: list.waits(task)))
        list.setHidden(true, for: old, in: task)
        XCTAssertEqual(list.home(.needsYou, matching: "").ordered.map(\.id), ["b"])
        XCTAssertNil(list.page(in: list.home(.all, matching: "A on your Mac"), selected: nil))
        let previous = list.journal(of: task)
        list.takeJournal(previous + [
            .init(seq: 3, data: .message(from: .agent, text: "Which one?", answers: nil)),
            .init(seq: 4, data: .waitOpened(old.id))
        ], for: task.id)
        list.takeJournal(previous, for: task.id)
        list.setHidden(true, for: old, in: task)
        XCTAssertEqual(list.requests(task).map(\.wait.opened), [4])
        XCTAssertFalse(list.asks(old, in: task, among: list.waits(task)))
        await server.list(.offline)
        await list.load()
        XCTAssertTrue(list.home(.needsYou, matching: "").isEmpty)
        XCTAssertEqual(list.home(.all, matching: "").taskCount, 2)
        let count = await server.commands
        XCTAssertEqual(count, 0)
    }

    func testPartialListKeepsReadableSessionsAndNeverExposesADuplicateLead() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        await server.list(.presence([
            row("Private", space: "A", order: 0), row("Private", space: "A", order: 0, role: #"{"kind":"lead"}"#),
            row("Public", space: "A", order: 0), #"{"id":"bad","owner":"future"}"#
        ], []))
        await list.load()
        XCTAssertTrue(list.incomplete)
        XCTAssertEqual(list.home(.all, matching: "").ordered.map(\.id), ["Public"])
        let read = await server.read
        XCTAssertEqual(read, ["Public"])
    }

    func testFourJournalsAndAntigravityListFivePromotedSessionsWithoutInventingATask() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        let rows = (1...4).map { index in
            row("t\(index)", space: "s", order: 0, role: #"{"kind":"agent"}"#).replacingOccurrences(of: "codex", with: "claude")
        }
        let agents = (1...4).map { card("w\($0)", cli: "claude", task: "t\($0)") }
        await server.list(.rows(rows))
        await list.load()
        XCTAssertEqual(list.home(.all, matching: "").agents.count, 4)
        await server.list(.presence(rows, []))
        await list.load()
        XCTAssertTrue(list.cards.isEmpty)
        XCTAssertEqual(list.home(.all, matching: "").agents.count, 4)
        await server.list(.presence(rows, agents + [card("w5", cli: "agy", status: "needs-you")]))
        await list.load()
        let home = list.home(.all, matching: "")
        XCTAssertEqual(home.agents.count, 5)
        XCTAssertTrue(home.groups.isEmpty)
        XCTAssertEqual(home.ordered.map(\.id), ["t1", "t2", "t3", "t4"])
        XCTAssertEqual(home.ordered.map(\.title), ["w1", "w2", "w3", "w4"])
        let iris = try XCTUnwrap(home.agents.first)
        XCTAssertEqual(iris.agentName, "Antigravity")
        XCTAssertEqual(iris.character, .init(shape: .shield, light: .coral))
        XCTAssertEqual(list.activity(iris), .asking)
        XCTAssertNil(list.page(in: home, selected: nil))
        XCTAssertEqual(list.home(.needsYou, matching: "antigravity").agents.map(\.id), [iris.id])
        let read = await server.read
        XCTAssertEqual(read, Set(home.ordered.map(\.id)))
        await server.list(.presence([], [card("w5", cli: "grok", title: "Renamed", status: "stopped", shape: "drop")]))
        await list.load()
        let changed = try XCTUnwrap(list.home(.all, matching: "renamed grok").agents.first)
        XCTAssertEqual(changed.id, iris.id)
        XCTAssertEqual(changed.character?.shape, .drop)
        XCTAssertEqual(list.activity(changed), .stopped)
        XCTAssertEqual(list.spaces.map(\.id), ["s"])
        XCTAssertTrue(list.digests.isEmpty)
        await server.list(.presence(rows, []))
        await list.load()
        XCTAssertTrue(list.cards.isEmpty)
        XCTAssertTrue(list.home(.all, matching: "Renamed").isEmpty)
        XCTAssertEqual(list.home(.all, matching: "").agents.count, 4)
    }

    func testAnAwayMacKeepsItsAgentsAndTheirThreads() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        let seen = #""away":true,"seenAt":"2026-12-23T13:00:00.000Z","source":"#
        func away(_ card: String) -> String { card.replacingOccurrences(of: #""source":"#, with: seen) }
        let address = #""directMessagesV1":{"target":"\#(UUID())","mode":"send","seenAt":"2026-12-19T13:00:00.000Z"},"role""#
        let rows = ["one", "two", "off"].map {
            row($0, space: "s", order: 0, status: $0 == "off" ? "stopped" : "working", role: #"{"kind":"agent"}"#)
                .replacingOccurrences(of: #""role""#, with: address)
        }
        let agents = [card("w1", cli: "codex", task: "one"), card("w2", cli: "codex", task: "two"), card("w3", cli: "codex", task: "off"),
                      card("w4", cli: "agy", status: "needs-you"), card("w5", cli: "agy", status: "stopped")]
        await server.serve(["one": Self.questionJournal])
        await server.list(.presence(rows, agents.map(away)))
        await list.load()
        func states() -> [String: TaskList.Activity] {
            Dictionary(uniqueKeysWithValues: list.home(.all, matching: "").agents.map { ($0.title, list.activity($0)) })
        }
        XCTAssertEqual(states(), ["w1": .asking, "w2": .away, "w3": .stopped, "w4": .away, "w5": .stopped], "a question still takes its answer")
        XCTAssertFalse(list.incomplete)
        await server.list(.presence(rows, [away(agents[0])] + agents.dropFirst()))
        await list.load()
        XCTAssertEqual(states(), ["w1": .asking, "w2": .working, "w3": .stopped, "w4": .asking, "w5": .stopped], "another Mac is heard")
        XCTAssertNil(list.silence)
    }

    func testASessionAtWorkOnAMacNotHeardIsNotWorking() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        let heard = Date.now.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        func session(_ id: String, _ status: String, seenAt: String) -> String {
            #"""
            {"id":"\#(id)","title":"\#(id)","owner":"mac","wanted":"mac","agent":"codex","status":"\#(status)",
            "directMessagesV1":{"target":"\#(UUID())","mode":"send","seenAt":"\#(seenAt)"}}
            """#
        }
        let old = "2026-12-19T13:00:00.000Z"
        await server.list(.rows([
            session("heard", "working", seenAt: heard), session("lost", "working", seenAt: old), session("idle", "idle", seenAt: old)
        ]))
        await list.load()
        let states = Dictionary(uniqueKeysWithValues: list.tasks.map { ($0.id, list.activity($0)) })
        XCTAssertEqual(states, ["heard": .working, "lost": .away, "idle": .idle])
    }

    func testLeadMakesSixWithoutGivingThePhoneAnotherTask() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let phone = try list()
        let rows = (1...4).map { index in
            row("t\(index)", space: "s", order: 0, role: #"{"kind":"agent"}"#).replacingOccurrences(of: "codex", with: "claude")
        }
        let five = (1...4).map { card("w\($0)", cli: "claude", task: "t\($0)") } + [card("w5", cli: "agy")]
        let lead = #"{"source":"mac","id":"lead-123","title":"Lead","space":{"id":"s","name":"Studio","order":0}}"#
        let id = "agent:mac:lead-123"
        for enabled in [false, true, false] {
            await server.list(.presence(rows, enabled ? five + [lead] : five))
            await phone.load()
            let home = phone.home(.all, matching: "")
            XCTAssertEqual(home.agents.count, enabled ? 6 : 5)
            XCTAssertEqual(home.agents.filter(\.isLead).map(\.id), enabled ? [id] : [])
            XCTAssertEqual(home.ordered.map(\.id), ["t1", "t2", "t3", "t4"])
            XCTAssertEqual(phone.home(.all, matching: "Studio Lead").agents.count, enabled ? 1 : 0)
            XCTAssertTrue(phone.home(.needsYou, matching: "Lead").isEmpty)
            XCTAssertTrue(phone.home(.followed, matching: "Lead").isEmpty)
            XCTAssertNil(phone.binding(for: id))
            XCTAssertNil(phone.destination(id))
            XCTAssertNil(phone.page(in: home, selected: nil))
            XCTAssertNil(phone.digests[id])
        }
        let read = await server.read
        XCTAssertEqual(read, ["t1", "t2", "t3", "t4"])
        let sends = await server.commands
        let direct = await server.directRequests
        XCTAssertEqual(sends, 0)
        XCTAssertTrue(direct.isEmpty)
    }

    func testLeadIdentityCannotAcquireActivityOrALinkOnReassociation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let phone = try list()
        let id = "agent:mac:lead-123"
        let ordinary = card("w", cli: "codex", task: "one", title: "Lead")
        let task = row("one", space: "s", order: 0)
        let forged = card("lead-123", cli: "codex", task: "one", title: "Private draft", status: "needs-you")
        await server.list(.presence([task], [ordinary, forged]))
        await phone.load()
        let profile = try XCTUnwrap(phone.cards.first)
        XCTAssertEqual(profile.id, id)
        XCTAssertEqual(profile.title, "Lead")
        XCTAssertTrue(profile.isLead)
        XCTAssertNil(profile.taskId)
        XCTAssertNil(profile.status)
        XCTAssertNil(profile.cli)
        XCTAssertNil(profile.character)
        XCTAssertNil(phone.binding(for: id))
        XCTAssertNil(phone.destination(id))
        XCTAssertTrue(phone.home(.all, matching: "private").isEmpty)
        XCTAssertTrue(phone.home(.needsYou, matching: "").isEmpty)
        XCTAssertEqual(phone.binding(for: "agent:mac:w")?.taskID, "one", "a title alone does not identify a Lead")
        let otherSpace = row("other", space: "b", order: 1)
        await server.list(.presence([task, otherSpace], [forged]))
        await phone.load()
        XCTAssertNil(phone.binding(for: id))
        XCTAssertNil(phone.destination(id))
        phone.space = "b"
        XCTAssertTrue(phone.home(.all, matching: "").agents.isEmpty)
        phone.space = "s"
        XCTAssertEqual(phone.home(.all, matching: "").agents.map(\.id), [id])
        await server.list(.presence([task], []))
        await phone.load()
        XCTAssertTrue(phone.cards.isEmpty, "expired presence")
        await server.list(.presence([], [forged]))
        await phone.load()
        phone.setSelected(false)
        XCTAssertTrue(phone.cards.isEmpty)
        phone.setSelected(true)
        await phone.load()
        XCTAssertEqual(phone.cards.map(\.id), [id])
        await server.list(.revoked)
        await phone.load()
        XCTAssertTrue(phone.cards.isEmpty)
    }

    func testPresenceIsScopedToItsSourceAndNeverGuessesAJournal() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        let task = row("one", space: "s", order: 0)
        let lead = row("secret", space: "s", order: 0, role: #"{"kind":"lead"}"#)
        let first = card("w", cli: "codex", task: "one")
        let second = card("w", cli: "future", source: "other")
        await server.list(.presence([task, lead], [first, second, card("lead", cli: "codex", task: "secret")]))
        await list.load()
        let agents = list.home(.all, matching: "").agents
        XCTAssertEqual(Set(agents.map(\.id)).count, 2)
        XCTAssertEqual(agents.compactMap(\.task).map(\.id), ["one"])
        XCTAssertEqual(list.cards.first?.agentName, "Unknown CLI")
        XCTAssertNil(list.binding(for: "agent:other:w"))
        XCTAssertNil(list.binding(for: "agent:mac:lead"))
        let read = await server.read
        XCTAssertEqual(read, ["one"])
        list.notes.value.edit("draft", in: "one")
        await server.list(.presence([task], [first, card("two", cli: "codex", task: "one")]))
        await list.load()
        XCTAssertEqual(list.notes.value.text("one"), "draft")
        XCTAssertEqual(list.cards.count, 2)
        XCTAssertNil(list.binding(for: "agent:mac:w"))
        XCTAssertTrue(list.tasks.isEmpty)
        await server.list(.presence([task], [card("w", cli: "claude", task: "one")]))
        await list.load()
        XCTAssertEqual(list.cards.count, 1)
        XCTAssertTrue(list.tasks.isEmpty)
        await server.list(.presence([task], [card("w", cli: "codex", task: "missing")]))
        await list.load()
        XCTAssertEqual(list.cards.count, 1)
        XCTAssertEqual(list.home(.all, matching: "").groups.first?.tasks.first?.id, "one")
    }

    func testAnAntigravityAgentOpensItsThreadAndShowsItsTerminalDialog() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        let agents = [("nova", "agy"), ("other", "grok")]
        let rows = agents.map { row($0.0, space: "s", order: 0, status: "needs-you").replacingOccurrences(of: "codex", with: $0.1) }
        await server.serve(["nova": #"""
        [{"seq":1,"type":"task.status","data":{"status":"needs-you"}},{"seq":2,"type":"message","data":{"from":"agent","text":"Done."}}]
        """#])
        await server.list(.presence(rows, agents.map { card("w-\($0.0)", cli: $0.1, task: $0.0) }))
        await list.load()
        XCTAssertEqual(list.tasks.map(\.id), ["nova"])
        XCTAssertEqual(list.cards.map(\.cli), ["grok"])
        XCTAssertEqual(list.home(.needsYou, matching: "").agents.compactMap(\.task).map(\.id), ["nova"])
    }

    func testAListCutAndEitherUnpairCannotLeaveOrRestoreCachedAgents() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for remote in [false, true] {
            let list = try list()
            let task = row("one", space: "s", order: 0)
            let shown = TaskServer.Listing.presence([task], [card("w", cli: "codex", task: "one"), card("two", cli: "agy")])
            await server.list(shown)
            await list.load()
            list.notes.value.edit("draft", in: "one")
            await server.list(.offline)
            await list.load()
            XCTAssertNotNil(list.failure)
            XCTAssertTrue(list.home(.all, matching: "").isEmpty)
            XCTAssertTrue(list.digests.isEmpty)
            await server.list(.partial)
            await list.load()
            XCTAssertEqual(list.notes.value.text("one"), "draft")
            await server.list(.presence([#"{"id":"one","owner":"future"}"#], []))
            await list.load()
            XCTAssertEqual(list.notes.value.text("one"), "draft")
            await server.list(shown)
            await list.load()
            XCTAssertEqual(list.home(.all, matching: "").agents.count, 2)
            if remote {
                await server.list(.revoked)
                await list.load()
            } else {
                list.forget()
            }
            await server.list(shown)
            await list.load()
            XCTAssertTrue(list.home(.all, matching: "").isEmpty)
            XCTAssertTrue(list.digests.isEmpty)
            XCTAssertEqual(list.notes.value.text("one"), "")
        }
    }

    func testRestoredClaudeProfilesKeepTheSameThreadsAndOnlyTheirExistingRequests() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let phone = try list()
        let ids = ["one", "two", "three", "four"]
        let rows = ids.map {
            row($0, space: "s", order: 0, status: "idle", role: #"{"kind":"agent"}"#).replacingOccurrences(of: "codex", with: "claude")
        }
        let question = #"{"seq":2,"type":"wait.opened","data":{"wait":"turn-10000"}}"#
        let permission = #"{"seq":2,"type":"permission.requested","data":{"requestId":"p","tool":"Bash","summary":"git push"}}"#
        let requestsByID = ["one": [question], "two": [permission]]
        var pages = [String: String]()
        for id in ids {
            let message = #"{"seq":1,"type":"message","data":{"from":"agent","text":"\#(id)"}}"#
            pages[id] = "[" + ([message] + requestsByID[id, default: []]).joined(separator: ",") + "]"
        }
        await server.serve(pages)
        await server.list(.presence(rows, []))
        await phone.load()
        func state(_ task: NiruxCloud.TaskSummary) -> ThreadState {
            ThreadState(owner: task.owner, status: TaskList.status(task), waits: phone.waits(task), target: phone.destination(task.id),
                        dialogOnMac: false) {
                phone.isAnswered($0, in: task)
            }
        }
        let original = Dictionary(uniqueKeysWithValues: phone.tasks.map { ($0.id, state($0)) })
        let requests = Set(phone.tasks.flatMap { phone.requests($0) }.map(\.id))
        let profiles = ids.map { card("w-\($0)", cli: "claude", task: $0) } + [card("w-five", cli: "agy")]
        await server.list(.presence(rows, profiles))
        await phone.load()
        let home = phone.home(.all, matching: "")
        XCTAssertEqual(home.agents.count, 5)
        XCTAssertEqual(phone.cards.map(\.cli), ["agy"])
        XCTAssertEqual(Set(home.ordered.flatMap { phone.requests($0) }.map(\.id)), requests)
        for id in ids {
            let binding = try XCTUnwrap(phone.binding(for: "agent:mac:w-\(id)"))
            let task = try XCTUnwrap(phone.task(for: binding))
            XCTAssertEqual(task.id, id)
            let journal = phone.journal(of: task)
            let lines = ThreadHistory(journal).lines(NiruxCloud.Moment.timeline(journal), including: [])
            XCTAssertEqual(lines.first?.moment, .said(seq: 1, by: .agent, text: id))
            XCTAssertEqual(state(task), original[id])
            XCTAssertNil(state(task).free)
        }
        let binding = try XCTUnwrap(phone.binding(for: "agent:mac:w-one"))
        let first = try XCTUnwrap(phone.task(for: binding))
        let reply = try XCTUnwrap(state(first).reply)
        let second = try XCTUnwrap(phone.tasks.first { $0.id == "two" })
        let approvalRequest = try XCTUnwrap(phone.requests(second).first)
        let approval = approvalRequest.wait
        XCTAssertTrue(approval.pushesOrMerges)
        let other = NiruxCloud.DirectMessage(id: UUID(), to: .init(target: UUID(), mode: .send), text: "Other", images: [])
        XCTAssertNotNil(phone.enqueue(other, in: first.id))
        pages["one"] = #"[{"seq":3,"type":"wait.closed","data":{"wait":"turn-10000"}}]"#
        pages["two"] = #"[{"seq":3,"type":"permission.answered","data":{"requestId":"p","allow":false}}]"#
        await server.serve(pages)
        await phone.load()
        XCTAssertEqual(state(first).input, .readOnly)
        let refusal = await phone.reply("Late", pictures: [], to: first, target: .wait(reply)) { phone.waits(first) }
        XCTAssertNotNil(refusal)
        guard !phone.asks(approval, in: second, among: phone.waits(second)) else { return XCTFail("Permission still open") }
        let accepted = await phone.answer(approvalRequest, allow: true)
        XCTAssertFalse(accepted)
        phone.forget()
        XCTAssertNil(phone.task(for: binding))
        XCTAssertTrue(phone.journal(of: first).isEmpty)
        let commands = await server.commands
        let sent = await server.directRequests
        XCTAssertEqual(commands, 0)
        XCTAssertTrue(sent.isEmpty)
    }

    func testAgentBindingExpiresWithoutTransferringTheThreadAcrossPairingsOrTasks() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let target = UUID()
        let agent = "agent:mac:w"
        let first = row("one", space: "s", order: 0, status: "stopped").replacingOccurrences(
            of: #""agent":"codex""#, with: #""agent":"codex","directMessagesV1":{"target":"\#(target)","mode":"resume"}"#
        )
        let linked = TaskServer.Listing.presence([first], [card("w", cli: "codex", task: "one", status: "stopped")])
        await server.list(linked)
        let phone = try list()
        await phone.load()
        let original = try XCTUnwrap(phone.binding(for: agent))
        XCTAssertEqual(original.taskID, "one")
        let current = try XCTUnwrap(phone.task(for: original))
        XCTAssertEqual(current.directMessagesV1?.target, target)
        XCTAssertEqual(phone.destination(current.id)?.mode, .resume)
        for other in [try list(device: "another"), try list(host: "other.invalid")] {
            await other.load()
            XCTAssertNil(other.task(for: original))
            XCTAssertNotEqual(other.binding(for: agent), original)
        }
        let image = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([1])))
        phone.toggleFollow(current)
        phone.notes.value.edit("original draft", in: "one")
        phone.notes.attach([image], in: "one", wait: nil)
        await server.list(.partial)
        await phone.load()
        XCTAssertNil(phone.binding(for: agent))
        XCTAssertNil(phone.task(for: original))
        XCTAssertNil(phone.destination("one"))
        phone.notes.finishSaving()
        let reopened = try list()
        await server.list(linked)
        await reopened.load()
        XCTAssertEqual(reopened.binding(for: agent), original)
        XCTAssertTrue(reopened.notes.value.follows("one"))
        XCTAssertEqual(reopened.notes.value.text("one"), "original draft")
        XCTAssertEqual(reopened.notes.pictures(reopened.notes.value.pictures("one")), [image])
        let second = row("two", space: "s", order: 0)
        await server.list(.presence([first, second], [card("w", cli: "codex", task: "two")]))
        await reopened.load()
        let updated = try XCTUnwrap(reopened.binding(for: agent))
        XCTAssertEqual(updated.taskID, "two")
        XCTAssertNil(reopened.task(for: original))
        XCTAssertEqual(reopened.task(for: updated)?.id, "two")
        XCTAssertNil(reopened.destination("two"))
        XCTAssertFalse(reopened.notes.value.follows("two"))
        XCTAssertFalse(reopened.notes.value.hasDraft("two"))
        XCTAssertTrue(reopened.notes.value.pictures("two").isEmpty)
        let oldMessage = NiruxCloud.DirectMessage(id: UUID(), to: try XCTUnwrap(current.directMessagesV1), text: "original draft", images: [image.id])
        XCTAssertNotNil(reopened.enqueue(oldMessage, in: "two"))
        XCTAssertTrue(reopened.notes.value.letters.isEmpty)
        await server.list(.presence([first, second], []))
        await reopened.load()
        XCTAssertNil(reopened.binding(for: agent))
        XCTAssertNil(reopened.task(for: updated))
        XCTAssertEqual(reopened.tasks.map(\.id), ["one", "two"])
        await server.list(linked)
        await reopened.load()
        reopened.forget()
        XCTAssertNil(reopened.binding(for: agent))
        XCTAssertNil(reopened.task(for: original))
    }

    func card(
        _ id: String, cli: String, task: String? = nil, source: String = "mac", title: String? = nil, status: String = "idle", shape: String = "shield"
    ) -> String {
        let link = task.map { #","taskId":"\#($0)""# } ?? ""
        return #"""
        {"source":"\#(source)","id":"\#(id)","title":"\#(title ?? id)","cli":"\#(cli)","status":"\#(status)",
        "space":{"id":"s","name":"Studio","order":0},"character":{"shape":"\#(shape)","light":"coral"}\#(link)}
        """#
    }

    private func listDirectTask(_ target: UUID) async {
        let row = #"{"id":"a","title":"A","owner":"mac","wanted":"mac","agent":"codex","directMessagesV1":{"target":"\#(target)","mode":"send"}}"#
        await server.list(.rows([row]))
    }

    func testDirectRetryAfterLosingTheReceiptKeepsTheOrderAndTheSameKeysAcrossRelaunch() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let target = UUID()
        await listDirectTask(target)
        let first = try list()
        await first.load()
        let address = try XCTUnwrap(first.destination("a"))
        let photo = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([1])))
        first.notes.attach([photo], in: "a", wait: "waiting")
        let letters = [UUID(), UUID()]
        await server.failOnce(letters[0], with: .lostReceipt)
        for id in letters {
            first.notes.value.edit("Same message", in: "a")
            let message = NiruxCloud.DirectMessage(id: id, to: address, text: "Same message", images: [])
            XCTAssertNil(first.enqueue(message, in: "a"))
            XCTAssertNotNil(first.enqueue(message, in: "a"))
        }
        try await waitUntil("lost receipt") { first.sendingDirect.isEmpty }
        first.notes.finishSaving()
        let other = try list(device: "another")
        XCTAssertTrue(other.notes.value.letters.isEmpty)
        let second = try list()
        XCTAssertEqual(second.notes.pictures(second.notes.value.pictures("a", wait: "waiting")), [photo])
        XCTAssertEqual(second.notes.value.letters.map(\.id), letters)
        await second.load()
        try await waitUntil("resent with one stable key") { second.sendingDirect.isEmpty }
        let requests = await server.directRequests
        XCTAssertEqual(requests, [letters[0]] + letters)
        XCTAssertEqual(second.notes.value.letters.map(\.phase), [.recorded(.queued), .recorded(.queued)])
        second.cancelDirect(letters[0])
        try await waitUntil("cancellation confirmed") { second.sendingDirect.isEmpty }
        XCTAssertEqual(second.notes.value.letters.first?.phase, .recorded(.cancelled))
        second.notes.erase()
        XCTAssertTrue(try list().notes.value.imageIDs.isEmpty)
    }

    func testLateFirstOKCannotConfirmTheFailedSecondOK() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let target = UUID()
        await listDirectTask(target)
        await server.serve(["a": "[]"])
        let list = try list()
        defer { list.notes.finishSaving() }
        await list.load()
        let task = try XCTUnwrap(list.tasks.first)
        let address = try XCTUnwrap(list.destination(task.id))
        let first = UUID(), second = UUID()
        await server.failOnce(second, with: .refused)
        for id in [first, second] {
            list.notes.value.edit("OK", in: task.id)
            let message = NiruxCloud.DirectMessage(id: id, to: address, text: "OK", images: [])
            XCTAssertNil(list.enqueue(message, in: task.id))
        }
        try await waitUntil("second OK rejected") { list.sendingDirect.isEmpty }
        let failed = try XCTUnwrap(list.notes.value.letters.last)
        XCTAssertEqual(failed.id, second)
        guard case .failed = failed.phase else { return XCTFail("Expected a recoverable failure") }
        list.notes.value.edit("Next draft", in: task.id)
        await server.serve(["a": #"""
        [{"seq":1,"type":"direct.message","data":{"id":"\#(first)","target":"\#(target)","mode":"send","text":"OK","images":[]}},
         {"seq":2,"type":"direct.receipt","data":{"id":"\#(first)","state":"delivered"}},
         {"seq":3,"type":"wait.opened","data":{"wait":"q"}}]
        """#])
        await list.load()
        XCTAssertEqual(list.notes.value.letters, [failed])
        let journal = list.journal(of: task)
        let lines = ThreadHistory(journal).lines(NiruxCloud.Moment.timeline(journal), including: list.notes.value.letters)
        XCTAssertEqual(lines.map(\.id), [.direct(first), .direct(second)])
        XCTAssertEqual(lines.map(\.phase), [.recorded(.delivered), failed.phase])
        let question = try XCTUnwrap(list.waits(task).first)
        list.notes.value.edit("Reply", in: task.id, wait: question.id)
        await server.serve(["a": #"[{"seq":4,"type":"wait.closed","data":{"wait":"q"}}]"#])
        await list.load()
        XCTAssertTrue(list.waits(task).isEmpty)
        XCTAssertEqual(list.notes.value.letters, [failed])
        list.retryDirect(second)
        try await waitUntil("explicit retry confirmed") { list.sendingDirect.isEmpty }
        let attempts = await server.directRequests
        XCTAssertEqual(attempts, [first, second, second])
        XCTAssertEqual(list.notes.value.letters.map(\.phase), [.recorded(.queued)])
        XCTAssertEqual(list.notes.value.text(task.id), "Next draft")
        XCTAssertEqual(list.notes.value.text(task.id, wait: question.id), "Reply")
    }

    func testReplyPhotosFollowTheQuestionAcrossCardThreadAndRelaunch() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try list()
        let photo = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([1])))
        let other = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([2])))
        first.notes.attach([photo], in: "a", wait: "q")
        first.notes.attach([other], in: "a", wait: nil)
        first.notes.attach([other], in: "b", wait: "q")
        first.notes.finishSaving()
        let restored = try list()
        let notes = restored.notes
        defer { notes.finishSaving() }
        XCTAssertEqual(notes.value.draftReplies("a"), ["q"])
        let draft = notes.draftPhotos("a", wait: "q")
        XCTAssertEqual(draft.pictures, [photo])
        XCTAssertTrue(draft.canSend(""))
        XCTAssertFalse(notes.draftPhotos("a", wait: "q", preparation: .init(loading: true)).canSend("caption"))
        XCTAssertTrue(notes.draftPhotos("a", wait: "next").pictures.isEmpty)
        let submission = ThreadSubmission(after: 0, wait: "q", text: "", images: [photo.id])
        let missing = UUID()
        notes.attach([photo], in: "a", wait: "q", missing: [missing])
        notes.clearSubmitted(submission, in: "a")
        let incomplete = notes.draftPhotos("a", wait: "q")
        XCTAssertEqual(incomplete.missing, [missing])
        XCTAssertFalse(incomplete.canSend("caption"))
        notes.attach([photo], in: "a", wait: "q")
        notes.value.edit("new caption", in: "a", wait: "q")
        notes.clearSubmitted(submission, in: "a")
        XCTAssertEqual(notes.draftPhotos("a", wait: "q").pictures, [photo])
        notes.clearSubmitted(.init(after: 0, wait: "q", text: "new caption", images: [photo.id]), in: "a")
        notes.finishSaving()
        let final = try list().notes
        XCTAssertTrue(final.value.draftReplies("a").isEmpty)
        XCTAssertTrue(final.pictures([photo.id]).isEmpty)
        XCTAssertEqual(final.draftPhotos("a", wait: nil).pictures, [other])
        XCTAssertEqual(final.draftPhotos("b", wait: "q").pictures, [other])
    }

    func testReadingBelongsToOneContinuousVisitAndNeverGrantsAccess() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        let readings = list.notes.readings
        let paper = row("one", space: "s", order: 0)
        let first = card("w", cli: "codex", task: "one")
        let second = card("z", cli: "codex", task: "one")
        await server.list(.presence([paper], [first]))
        await list.load()
        let visit = try XCTUnwrap(readings.visit("one"))
        let mark = ThreadMark(line: .journal(67), offset: 812, through: 73)
        readings.remember(mark, in: "one", visit: visit)
        readings.remember(nil, in: "one", visit: nil)
        await list.load()
        XCTAssertEqual(readings.mark("one"), mark)
        XCTAssertNil(readings.mark("other"))

        await server.list(.presence([paper], [second]))
        await list.load()
        XCTAssertNil(readings.mark("one"))
        XCTAssertNotEqual(visit, readings.visit("one"))
        readings.remember(mark, in: "one", visit: visit)
        XCTAssertNil(readings.mark("one"))
        readings.remember(mark, in: "one", visit: readings.visit("one"))
        await server.list(.offline)
        await list.load()
        XCTAssertNil(readings.visit("one"))
        XCTAssertNil(readings.mark("one"))

        await server.list(.rows([paper]))
        await list.load()
        let ordinary = try XCTUnwrap(readings.visit("one"))
        readings.remember(mark, in: "one", visit: ordinary)
        await server.list(.rows([]))
        await list.load()
        await server.list(.rows([paper]))
        await list.load()
        XCTAssertNil(readings.mark("one"))
        XCTAssertNotEqual(ordinary, readings.visit("one"))

        readings.remember(mark, in: "one", visit: readings.visit("one"))
        list.setSelected(false)
        XCTAssertNil(readings.mark("one"))
        list.setSelected(true)
        await list.load()
        XCTAssertNil(readings.mark("one"))
        readings.remember(mark, in: "one", visit: readings.visit("one"))
        list.forget()
        XCTAssertNil(readings.visit("one"))
        XCTAssertNil(readings.mark("one"))
        let calls = await server.commands
        XCTAssertEqual(calls, 0)
    }

    func testReplyFromFollowedTaskThatStopsWithWaitStillInJournal() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        defer { list.notes.finishSaving() }
        await server.list(.rows([row("a", space: "s", order: 0, status: "needs-you")]))
        let opened = #"[{"seq":1,"type":"message","data":{"from":"agent","text":"Quel papier ?"}},{"seq":2,"type":"wait.opened","data":{"wait":"q"}}]"#
        await server.serve(["a": opened])
        await list.load()
        let current = try XCTUnwrap(list.tasks.first)
        let request = try XCTUnwrap(list.requests(current).first)
        list.toggleFollow(current)
        list.notes.value.edit("Mat", in: "a", wait: "q")
        XCTAssertTrue(request.availability(in: list).canSend("Mat", photos: .init()))
        await server.list(.rows([row("a", space: "s", order: 0, status: "stopped")]))
        await server.serve(["a": "[]"])
        await list.load()
        let stopped = try XCTUnwrap(list.tasks.first)
        XCTAssertEqual(stopped.status, "stopped")
        XCTAssertTrue(list.requests(stopped).isEmpty)
        XCTAssertEqual(request.availability(in: list), .closed)
        XCTAssertFalse(request.availability(in: list).canSend("Mat", photos: .init()))
        XCTAssertEqual(list.notes.value.text("a", wait: "q"), "Mat")
        let calls = await server.commands
        XCTAssertEqual(calls, 0)
    }

    func testNothingIsSentOnceTheSessionIsAskedBackOrStopped() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        defer { list.notes.finishSaving() }
        func row(_ wanted: String, _ status: String) -> String {
            #"{"id":"b","title":"b","owner":"cloud","wanted":"\#(wanted)","agent":"claude","status":"\#(status)"}"#
        }
        await server.list(.rows([row("cloud", "idle")]))
        await server.serve(["b": #"[{"seq":1,"type":"message","data":{"from":"agent","text":"Quel papier ?"}},{"seq":2,"type":"wait.opened","data":{"wait":"q"}}]"#])
        await list.load()
        let task = try XCTUnwrap(list.tasks.first)
        let question = try XCTUnwrap(list.waits(task).first)
        for (wanted, status, closing) in [("mac", "idle", ThreadState.Closing.goingBack), ("cloud", "stopped", .over)] {
            await server.list(.rows([row(wanted, status)]))
            await list.load()
            for target: TaskList.ReplyTarget in [.message, .wait(question)] {
                let failure = await list.reply("Mat", pictures: [], to: task, target: target) { [question] }
                XCTAssertEqual(failure, closing.reason)
            }
        }
        let sent = await server.commands
        XCTAssertEqual(sent, 0)
    }

    func testOpenSheetOnlyEnablesTheOriginalReadableQuestion() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        defer { list.notes.finishSaving() }
        let opened = #"""
        [{"seq":1,"type":"message","data":{"from":"agent","text":"Quel papier ?"}},
         {"seq":2,"type":"wait.opened","data":{"wait":"q"}}]
        """#
        await server.serve(["a": opened])
        await list.load()
        let task = try XCTUnwrap(list.tasks.first)
        let request = try XCTUnwrap(list.requests(task).first)
        let photo = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([1])))
        list.notes.value.edit("Mat", in: task.id, wait: "q")
        list.notes.attach([photo], in: task.id, wait: "q")
        func canSend() -> Bool {
            request.availability(in: list).canSend(
                list.notes.value.text(task.id, wait: "q"), photos: list.notes.draftPhotos(task.id, wait: "q")
            )
        }
        XCTAssertTrue(canSend())
        await server.list(.offline)
        await list.load()
        XCTAssertEqual(request.availability(in: list), .checking)
        XCTAssertFalse(canSend())
        await server.list(.all)
        await list.load()
        XCTAssertTrue(canSend())
        let journal = list.journal(of: task)
        list.takeJournal(journal + [.init(seq: 3, data: .message(from: .user, text: "Blanc", answers: "q"))], for: task.id)
        XCTAssertEqual(request.availability(in: list), .answered)
        XCTAssertFalse(canSend())
        list.takeJournal(list.journal(of: task) + [
            .init(seq: 4, data: .waitClosed("q", by: 3)),
            .init(seq: 5, data: .message(from: .agent, text: "Quelle encre ?", answers: nil)),
            .init(seq: 6, data: .waitOpened("q2"))
        ], for: task.id)
        XCTAssertEqual(list.requests(task).first?.wait.id, "q2")
        XCTAssertEqual(request.availability(in: list), .closed)
        XCTAssertFalse(canSend())
        XCTAssertEqual(list.notes.value.text(task.id, wait: "q"), "Mat")
        XCTAssertEqual(list.notes.draftPhotos(task.id, wait: "q").pictures, [photo])
        XCTAssertTrue(list.notes.value.text(task.id, wait: "q2").isEmpty)
        XCTAssertTrue(list.notes.value.pictures(task.id, wait: "q2").isEmpty)
        let count = await server.commands
        XCTAssertEqual(count, 0)
    }

    func testPhotoReplyGoesOnceAndCannotClearANewerDraft() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        defer { list.notes.finishSaving() }
        let opened = #"{"seq":1,"type":"message","data":{"from":"agent","text":"Quel papier ?"}},{"seq":2,"type":"wait.opened","data":{"wait":"q"}}"#
        await server.serve(["a": "[\(opened)]"])
        await list.load()
        let task = try XCTUnwrap(list.tasks.first)
        let wait = try XCTUnwrap(list.requests(task).first?.wait)
        let photo = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([1])))
        let submission = ThreadSubmission(after: 2, wait: wait.id, text: " Mat ", images: [photo.id])
        list.notes.value.edit(submission.text, in: task.id, wait: wait.id)
        list.notes.attach([photo], in: task.id, wait: wait.id)
        let receipt = #"""
        {"seq":3,"type":"message","data":{"from":"user","text":"Mat","answers":"q","images":["\#(photo.id)"]}}
        """#
        await server.record(receipt, status: 200, then: "[\(opened),\(receipt)]")
        func send() async -> String? {
            await list.reply(submission.message, pictures: [photo], to: task, target: .wait(wait)) { list.waits(task) }
        }
        let result = await send()
        XCTAssertNil(result)
        let repeatResult = await send()
        XCTAssertNotNil(repeatResult)
        let count = await server.commands
        XCTAssertEqual(count, 1)
        list.notes.value.edit("Mat, 170 g", in: task.id, wait: wait.id)
        list.notes.clearSubmitted(submission, in: task.id)
        XCTAssertEqual(list.notes.value.text(task.id, wait: wait.id), "Mat, 170 g")
        XCTAssertEqual(list.notes.draftPhotos(task.id, wait: wait.id).pictures, [photo])
    }

    func testReplacementQuestionCannotTakeAnInProgressReplyOrDirectDraft() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let target = UUID()
        await listDirectTask(target)
        await server.serve(["a": #"[{"seq":1,"type":"wait.opened","data":{"wait":"first"}}]"#])
        let list = try list()
        defer { list.notes.finishSaving() }
        await list.load()
        let task = try XCTUnwrap(list.tasks.first)
        let question = try XCTUnwrap(list.waits(task).first)
        func state(_ selection: ThreadState.Input?) -> ThreadState {
            ThreadState(owner: task.owner, status: .working, waits: list.waits(task),
                        target: list.destination(task.id), selection: selection, dialogOnMac: false) { list.isAnswered($0, in: task) }
        }
        let direct = state(nil).input
        XCTAssertEqual(direct, .direct(.init(target: target, mode: .send)))
        list.notes.value.edit("Free message", in: task.id)
        let reply = state(.reply(question))
        XCTAssertTrue(reply.available)
        list.notes.value.edit("OK", in: task.id, wait: question.id)
        let photo = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([1])))
        list.notes.attach([photo], in: task.id, wait: question.id)
        await server.serve(["a": #"""
        [{"seq":2,"type":"wait.closed","data":{"wait":"first"}},
         {"seq":3,"type":"wait.opened","data":{"wait":"second"}}]
        """#])
        await list.load()
        let pinned = state(reply.input)
        XCTAssertEqual(pinned.question?.id, "second")
        XCTAssertEqual(pinned.reply?.id, question.id)
        XCTAssertFalse(pinned.available)
        XCTAssertEqual(state(direct).input, direct)
        XCTAssertTrue(state(direct).available)
        let refusal = await list.reply("OK", pictures: [photo], to: task, target: .wait(question)) { list.waits(task) }
        XCTAssertNotNil(refusal)
        XCTAssertEqual(list.notes.value.text(task.id, wait: "first"), "OK")
        XCTAssertEqual(list.notes.value.pictures(task.id, wait: "first"), [photo.id])
        XCTAssertTrue(list.notes.value.text(task.id, wait: "second").isEmpty)
        XCTAssertTrue(list.notes.value.pictures(task.id, wait: "second").isEmpty)
        XCTAssertEqual(list.notes.value.text(task.id), "Free message")
        let replies = await server.commands
        let sends = await server.directRequests
        XCTAssertEqual(replies, 0)
        XCTAssertTrue(sends.isEmpty)
    }

    func testBenchmarkTaskGroups() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["NIRUX_PERF_BENCH"] == "1")
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        let rows = (0..<500).map { i in
            row("Task \(i)", space: "space\(i % 8)", order: i % 8, status: "stopped",
                role: i.isMultiple(of: 5) ? #"{"kind":"agent"}"# : nil)
        }
        await server.list(.rows(rows))
        await list.load()
        for (space, total, agents) in [(nil as String?, 500, 100), ("space3", 63, 12)] {
            list.space = space
            XCTAssertEqual(list.home(.all, matching: "").agents.count, agents)
            benchmark("iPhone · Home · 500 tasks · \(space ?? "all")", expected: total) {
                let home = list.home(.all, matching: "")
                return home.agents.count + home.taskCount + home.historyCount
            }
        }
    }

    func testSpaceSelectionFallsBackToAllAndSearchSpansSpaces() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        let agent = #"{"kind":"agent"}"#
        let outside = row("Outside", space: "other", order: 1, role: agent)
        await server.list(.rows([
            row("Work", space: "s", order: 0, name: "Old"), outside,
            row("Quiet", space: "s", order: 0, name: "Renamed", status: "idle", role: agent)
        ]))
        await list.load()
        list.space = "s"
        XCTAssertEqual(list.shownSpace?.name, "Renamed")
        XCTAssertEqual(list.home(.all, matching: "  ").ordered.map(\.id), ["Quiet", "Work"])
        XCTAssertEqual(list.home(.all, matching: "outside").agents.map(\.id), ["Outside"])
        XCTAssertEqual(list.space, "s")

        await server.list(.rows([row("New", space: "other", order: 1), outside]))
        await list.load()
        XCTAssertNil(list.shownSpace)
        XCTAssertEqual(list.home(.all, matching: "").ordered.map(\.id), ["Outside", "New"])
    }

    func testAgentsAcrossSpacesComeBeforeEvenAnOrdinaryQuestionAndPageInListOrder() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        defer { list.notes.finishSaving() }
        let agent = #"{"kind":"agent","character":{"shape":"drop","light":"sky"}}"#
        let ask = #"[{"seq":1,"type":"message","data":{"from":"agent","text":"Which one?"}},{"seq":2,"type":"wait.opened","data":{"wait":"same"}}]"#
        let ordinary = row("Agent", space: "First", order: 0, status: "needs-you")
        let idle = row("Quiet", space: "First", order: 0, status: "idle", role: agent)
        let active = row("Reading", space: "Middle", order: 1, role: agent)
        let last = row("Milo", space: "Last", order: 2, role: agent)
        await server.list(.rows([last, active, row("Work", space: "First", order: 0), idle, ordinary, last]))
        await server.serve(["Agent": ask, "Milo": ask])
        await list.load()

        let home = list.home(.all, matching: "")
        XCTAssertEqual(home.agents.map(\.id), ["Milo", "Reading", "Quiet"])
        XCTAssertEqual(home.agents.map(\.space?.name), ["Last", "Middle", "First"])
        XCTAssertEqual(home.ordered.map(\.id), ["Milo", "Reading", "Quiet", "Agent", "Work"])
        let milo = try XCTUnwrap(home.agents.first?.task)
        XCTAssertEqual(list.activity(milo), .asking, "an unanswered wait wins over a working status")
        XCTAssertEqual(milo.role?.character, AgentCharacter(shape: .drop, light: .sky))
        let page = try XCTUnwrap(list.page(in: home, selected: nil))
        XCTAssertEqual(page.request.id, Asked(task: "Milo", wait: "same", opened: 2))
        XCTAssertEqual(page.next?.id, Asked(task: "Agent", wait: "same", opened: 2))
        XCTAssertEqual(list.home(.needsYou, matching: "").ordered.map(\.id), ["Milo", "Agent"])
        XCTAssertTrue(list.home(.followed, matching: "").isEmpty)
        list.toggleFollow(milo)
        list.toggleFollow(try XCTUnwrap(home.groups.first?.tasks.first))
        XCTAssertEqual(list.home(.followed, matching: "").ordered.map(\.id), ["Milo", "Agent"])
        list.space = "First"
        XCTAssertEqual(list.home(.all, matching: "  ").ordered.map(\.id), ["Quiet", "Agent", "Work"])
        XCTAssertEqual(list.home(.followed, matching: "").ordered.map(\.id), ["Agent"])
        XCTAssertEqual(list.home(.needsYou, matching: "last codex").agents.map(\.id), ["Milo"])
        XCTAssertEqual(list.space, "First")
        XCTAssertEqual(list.home(.needsYou, matching: "").ordered.map(\.id), ["Agent"])
    }

    func testChangingRolesAndSpaceOrderKeepsTheSelectedQuestionFollowsAndDraftsByID() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        defer { list.notes.finishSaving() }
        let agent = #"{"kind":"agent","character":{"shape":"future","light":"mint"}}"#
        let first = row("First", space: "A", order: 0)
        let second = row("Second", space: "B", order: 1)
        let lead = row("Private", space: "Hidden", order: 2, role: #"{"kind":"lead"}"#)
        let ask = #"[{"seq":1,"type":"message","data":{"from":"agent","text":"Which one?"}},{"seq":2,"type":"wait.opened","data":{"wait":"w"}}]"#
        await server.serve(["First": ask, "Second": ask])
        await server.list(.rows([second, first, lead]))
        await list.load()
        let old = list.home(.all, matching: "")
        XCTAssertTrue(old.agents.isEmpty)
        XCTAssertEqual(old.ordered.map(\.id), ["First", "Second"])
        XCTAssertEqual(list.spaces.map(\.name), ["A", "B"])
        XCTAssertTrue(list.found("Private").isEmpty)
        let read = await server.read
        XCTAssertFalse(read.contains("Private"))
        let selected = try XCTUnwrap(list.page(in: old, selected: nil)?.next?.id)
        list.toggleFollow(try XCTUnwrap(old.ordered.last))
        list.notes.value.edit("Later", in: "Second", wait: "w")

        let kept = row("Second", space: "B", order: 1, role: agent)
        await server.list(.rows([first, kept]))
        await list.load()
        let promoted = list.home(.all, matching: "")
        XCTAssertEqual(promoted.agents.map(\.id), ["Second"])
        XCTAssertNil(promoted.agents.first?.character)
        XCTAssertEqual(list.page(in: promoted, selected: selected)?.number, 1)
        XCTAssertEqual(list.home(.followed, matching: "").agents.map(\.id), ["Second"])

        let other = row("First", space: "A", order: 2, role: #"{"kind":"agent"}"#)
        await server.list(.rows([other, kept]))
        await list.load()
        XCTAssertEqual(list.home(.all, matching: "").agents.map(\.id), ["Second", "First"])
        await server.list(.rows([second, other]))
        await list.load()
        let demoted = list.home(.all, matching: "")
        XCTAssertEqual(demoted.ordered.map(\.id), ["First", "Second"])
        XCTAssertEqual(demoted.agents.map(\.id), ["First"])
        XCTAssertEqual(list.page(in: demoted, selected: selected)?.number, 2)
        XCTAssertEqual(list.home(.followed, matching: "").groups.first?.tasks.map(\.id), ["Second"])
        XCTAssertEqual(list.notes.value.text("Second", wait: "w"), "Later")
    }

    func testOnlyUnansweredRequestsCallForAttentionAndMissingStatesStayUnknown() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        let agent = #"{"kind":"agent"}"#
        let answered = #"""
        [{"seq":1,"type":"wait.opened","data":{"wait":"w"}},
         {"seq":2,"type":"message","data":{"from":"user","text":"ok","answers":"w"}}]
        """#
        await server.serve(["Receipt": answered])
        await server.list(.rows([
            row("Receipt", space: "A", order: 0, status: "needs-you", role: agent),
            row("Stopped", space: "A", order: 0, status: "stopped", role: agent),
            row("Question", space: "B", order: 1, status: "needs-you", role: agent),
            #"{"id":"unknown","title":"Cloud","owner":"cloud","wanted":"cloud","role":{"kind":"agent"}}"#,
            #"{"id":"v6","title":"Milo","owner":"mac","wanted":"mac","agent":"claude","status":"working"}"#
        ]))
        await list.load()
        let home = list.home(.all, matching: "")
        XCTAssertEqual(home.agents.map { list.activity($0) }, [.asking, .received, .stopped, .unknown])
        XCTAssertEqual(home.groups.flatMap(\.tasks).map(\.id), ["v6"])
        XCTAssertEqual(list.home(.needsYou, matching: "").ordered.map(\.id), ["Question"])
        XCTAssertEqual(list.found("").filter { list.needsYou($0) }.map(\.id), ["Question"])
    }

    func testTheRecordedPermissionSurvivesPagingAndImmediateClosureUntilAcknowledged() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let permission = #"{"seq":1,"type":"permission.requested","data":{"requestId":"p1","tool":"Bash","summary":"swift test"}}"#
        let question = #"{"seq":2,"type":"message","data":{"from":"agent","text":"Which one?"}},{"seq":3,"type":"wait.opened","data":{"wait":"w1"}}"#
        let closed = #"{"seq":5,"type":"wait.closed","data":{"wait":"p1","by":4}}"#
        for status in [200, 409] {
            for (chosen, recorded) in [(false, true), (true, false), (true, true), (false, false)] {
                let list = try list()
                await server.serve(["a": "[\(permission),\(question)]"])
                await list.load()
                let home = list.home(.all, matching: "")
                let request = try XCTUnwrap(list.page(in: home, selected: nil)?.request)
                XCTAssertEqual(request.id, Asked(task: "a", wait: "p1", opened: 1))
                let result = #"{"seq":4,"type":"permission.answered","data":{"requestId":"p1","allow":\#(recorded)}}"#
                let decision = recorded ? "Allow" : "Deny"
                let refusal = #"{"error":"\#(decision) was already recorded"}"#
                await server.record(status == 200 ? result : refusal, status: status, then: "[\(permission),\(question),\(result),\(closed)]")
                let accepted = await list.answer(request, allow: chosen)
                XCTAssertEqual(accepted, chosen == recorded)
                XCTAssertTrue(list.isAnswered(request.wait, in: request.task))
                let repeated = await list.answer(request, allow: chosen)
                XCTAssertFalse(repeated)
                XCTAssertEqual(list.page(in: home, selected: request.id)?.request.wait.id, "w1")
                try await waitUntil("the permission closed and the refresh cleared its refusal") {
                    list.waits(request.task).map(\.id) == ["w1"] && list.refusal(request.wait, in: request.task) == nil
                }
                XCTAssertEqual(list.page(in: home, selected: request.id)?.total, 1)
                if chosen != recorded {
                    let conflict = try XCTUnwrap(list.permissionConflicts.first)
                    XCTAssertEqual(conflict.id, request.id)
                    XCTAssertEqual(conflict.title, "A")
                    XCTAssertEqual(conflict.summary, "swift test")
                    XCTAssertEqual(conflict.chosen, chosen)
                    XCTAssertEqual(conflict.recorded, recorded)
                    list.acknowledge(conflict)
                }
                XCTAssertTrue(list.permissionConflicts.isEmpty)
                let sent = await server.commands
                XCTAssertEqual(sent, 1)
            }
        }
    }

    func testAGenericConflictDoesNotInventAPermissionDecision() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        let journal = #"[{"seq":1,"type":"permission.requested","data":{"requestId":"p1","tool":"Bash","summary":"swift test"}}]"#
        await server.serve(["a": journal])
        await list.load()
        let request = try XCTUnwrap(list.page(in: list.home(.all, matching: ""), selected: nil)?.request)
        await server.record(#"{"error":"this permission request is no longer open"}"#, status: 409, then: journal)
        let accepted = await list.answer(request, allow: false)
        XCTAssertFalse(accepted)
        XCTAssertFalse(list.isAnswered(request.wait, in: request.task))
        XCTAssertNotNil(list.refusal(request.wait, in: request.task))
        XCTAssertTrue(list.permissionConflicts.isEmpty)
        let sent = await server.commands
        XCTAssertEqual(sent, 1)
    }

    func testCloudRetryKeepsItsKeyAcrossAQuestionAndRetiresItAfterAcknowledgement() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([1])))
        for (text, pictures) in [("Plan", [photo]), ("Plan", []), ("", [photo])] {
            let list = try list()
            defer { list.notes.finishSaving() }
            await server.serve(["b": "[]"])
            await list.load()
            let task = try XCTUnwrap(list.tasks.first { $0.id == "b" })
            list.notes.value.edit(text, in: task.id)
            list.notes.attach(pictures, in: task.id, wait: nil)
            let before = await server.messageKeys.count
            let lost = await list.reply(text, pictures: pictures, to: task, target: .message) { [] }
            XCTAssertEqual(lost, "Delivery unconfirmed. " + list.reading(URLError(.networkConnectionLost)))

            await server.list(.partial)
            await list.load()
            XCTAssertTrue(list.tasks.isEmpty)
            await server.list(.all)
            await server.serve(["b": #"[{"seq":1,"type":"wait.opened","data":{"wait":"q"}}]"#])
            await list.load()
            let question = try XCTUnwrap(list.waits(task).first)
            XCTAssertEqual(list.notes.value.text(task.id, wait: question.id), "")
            await server.serve(["b": #"[{"seq":2,"type":"wait.closed","data":{"wait":"q"}}]"#])
            await list.load()
            XCTAssertTrue(list.waits(task).isEmpty)
            XCTAssertEqual(list.notes.value.text(task.id), text)
            XCTAssertEqual(list.notes.draftPhotos(task.id, wait: nil).pictures, pictures)
            let attempts = await server.messageKeys.count
            XCTAssertEqual(attempts, before + 1)

            let retry = await list.reply(text, pictures: pictures, to: task, target: .message) { [] }
            XCTAssertNil(retry)
            let next = await list.reply(text, pictures: pictures, to: task, target: .message) { [] }
            XCTAssertNotNil(next)
            let keys = await Array(server.messageKeys.dropFirst(before))
            guard keys.count == 3 else { return XCTFail("Expected three explicit attempts") }
            XCTAssertEqual(keys[0], keys[1])
            XCTAssertNotEqual(keys[0], NiruxCloud.answerKey(task: task.id, wait: question.id))
            XCTAssertNotEqual(keys[1], keys[2])
        }
    }

    func testCloudMessageDistinguishesAMissingReceiptFromRefusalAndUnpairing() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var removed = false
        let list = try list { _ in removed = true }
        await list.load()
        let task = try XCTUnwrap(list.tasks.first { $0.id == "b" })
        list.notes.value.edit("Plan", in: task.id)
        func send() async -> String? {
            await list.reply("Plan", pictures: [], to: task, target: .message) { [] }
        }
        for status in [200, 504] {
            await server.record("", status: status, then: "[]")
            let missing = await send()
            XCTAssertTrue(try XCTUnwrap(missing).hasPrefix("Delivery unconfirmed. "))
        }
        let stop = await list.send(.stop, to: task, key: UUID())
        XCTAssertTrue(try XCTUnwrap(stop).hasPrefix("It didn’t go. "))
        await server.record(#"{"error":"task stopped"}"#, status: 409, then: "[]")
        let refused = await send()
        XCTAssertEqual(refused, "It didn’t go. " + list.reading(NiruxCloudClient.Failure.answered(status: 409, reason: "task stopped")))
        XCTAssertEqual(list.notes.value.text(task.id), "Plan")
        XCTAssertFalse(removed)
        await server.record(#"{"error":"device not found"}"#, status: 404, then: "[]")
        let unpaired = await send()
        XCTAssertEqual(unpaired, "Your Mac removed this iPhone.")
        XCTAssertTrue(removed)
        XCTAssertTrue(list.tasks.isEmpty)
        XCTAssertFalse(list.notes.value.hasDraft(task.id))
    }

    func testAFailedSendKeepsItsWarningUntilItsDraftChangesOrGoes() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        defer { list.notes.finishSaving() }
        let opened = #"{"seq":1,"type":"wait.opened","data":{"wait":"q"}}"#
        await server.record(#"{"error":"down"}"#, status: 500, then: "[\(opened)]")
        await list.load()
        let task = try XCTUnwrap(list.tasks.first { $0.id == "a" })
        let wait = try XCTUnwrap(list.waits(task).first)
        let photos = try (1...2).map { try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([$0]))) }
        var warning: String? { list.notes.sendFailure(in: task.id, to: wait) }
        func send(_ text: String, _ pictures: [NiruxCloud.Picture] = [], meanwhile: String? = nil) async throws -> String {
            list.notes.value.edit(text, in: task.id, wait: wait.id)
            list.notes.attach(pictures, in: task.id, wait: wait.id)
            let failure = await list.reply(text.trimmingCharacters(in: .whitespaces), pictures: pictures, to: task, target: .wait(wait)) {
                if let meanwhile { list.notes.value.edit(meanwhile, in: task.id, wait: wait.id) }
                return list.waits(task)
            }
            return try XCTUnwrap(failure)
        }

        let failure = try await send(" Friday ")
        XCTAssertEqual(warning, failure)
        await list.load()
        list.notes.value.edit("Friday", in: task.id)
        XCTAssertEqual(warning, failure, "another draft and a new reading of the list")
        XCTAssertNil(list.notes.sendFailure(in: task.id, to: nil), "another draft")
        let reopened = NiruxCloud.Wait(id: wait.id, ask: wait.ask, answered: false, opened: wait.opened + 3)
        XCTAssertNil(list.notes.sendFailure(in: task.id, to: reopened), "the same question, asked again")

        list.notes.value.edit(" Friday", in: task.id, wait: wait.id)
        XCTAssertNil(warning, "edited")
        list.notes.value.edit(" Friday ", in: task.id, wait: wait.id)
        XCTAssertNil(warning, "edited back")

        let photoFailure = try await send("", [photos[0]])
        XCTAssertEqual(warning, photoFailure)
        list.notes.attach([photos[1]], in: task.id, wait: wait.id)
        XCTAssertNil(warning, "another photo")

        _ = try await send("Friday", meanwhile: "Monday")
        XCTAssertNil(warning, "edited while it was sent")

        let again = try await send("Friday")
        XCTAssertEqual(warning, again)
        let receipt = #"{"seq":2,"type":"message","data":{"from":"user","text":"Friday","answers":"q"}}"#
        await server.record(receipt, status: 200, then: "[\(opened),\(receipt)]")
        let sent = await list.reply("Friday", pictures: [], to: task, target: .wait(wait)) { list.waits(task) }
        XCTAssertNil(sent)
        XCTAssertNil(warning, "sent")
    }

    func testARefusedDirectMessageKeepsItsWarningUntilItsTextChanges() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        await listDirectTask(UUID())
        let list = try list()
        defer { list.notes.finishSaving() }
        await list.load()
        let task = try XCTUnwrap(list.tasks.first)
        let address = try XCTUnwrap(list.destination(task.id))
        list.notes.value.edit("/clear", in: task.id)
        let refusal = list.enqueue(.init(id: UUID(), to: address, text: "/clear", images: []), in: task.id)
        XCTAssertNotNil(refusal)
        XCTAssertEqual(list.notes.sendFailure(in: task.id, to: nil), refusal)
        list.notes.value.edit("clear", in: task.id)
        XCTAssertNil(list.notes.sendFailure(in: task.id, to: nil))
    }

    func testCloudEditsAndCompleteRemovalChangeTheRetryKey() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        defer { list.notes.finishSaving() }
        await list.load()
        let task = try XCTUnwrap(list.tasks.first { $0.id == "b" })
        let photo = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([1])))
        for (text, pictures) in [("Plan", [photo]), ("Plan B", [photo]), ("Plan B", [])] {
            let lost = await list.reply(text, pictures: pictures, to: task, target: .message) { [] }
            XCTAssertNotNil(lost)
        }
        await server.list(.rows([]))
        await list.load()
        await server.list(.all)
        await list.load()
        let afterRemoval = await list.reply("Plan B", pictures: [], to: task, target: .message) { [] }
        XCTAssertNotNil(afterRemoval)
        let keys = await server.messageKeys
        XCTAssertEqual(Set(keys).count, 4)
    }

    func testRequestCardKeepsTheTaskAndWaitTogetherThroughFilteringAndAnswersFromElsewhere() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        let ask = #"{"seq":1,"type":"message","data":{"from":"agent","text":"Which one?"}},{"seq":2,"type":"wait.opened","data":{"wait":"w"}}"#
        let permission = #"{"seq":3,"type":"permission.requested","data":{"requestId":"p","tool":"Bash","summary":"git push"}}"#
        let done = #"{"seq":4,"type":"message","data":{"from":"user","text":"ok","answers":"w"}}"#
        let denied = #"{"seq":5,"type":"permission.answered","data":{"requestId":"p","allow":false}}"#
        await server.serve(["a": "[\(ask),\(permission)]", "b": "[\(ask)]"])
        await list.load()
        let home = list.home(.all, matching: "")
        let first = try XCTUnwrap(list.page(in: home, selected: nil))
        XCTAssertEqual(first.total, 3)
        XCTAssertEqual(first.request.id, Asked(task: "a", wait: "w", opened: 2))
        let second = try XCTUnwrap(list.page(in: home, selected: first.next?.id))
        XCTAssertEqual(second.number, 2)
        XCTAssertTrue(second.request.wait.pushesOrMerges)
        let third = try XCTUnwrap(list.page(in: home, selected: second.next?.id))
        XCTAssertEqual(third.request.id, Asked(task: "b", wait: "w", opened: 2))
        XCTAssertEqual(third.next?.id, first.request.id)
        let reordered = TaskList.Home(agents: [], groups: [.init(space: nil, tasks: list.tasks.reversed())], history: [])
        XCTAssertEqual(list.page(in: reordered, selected: third.request.id)?.number, 1)
        list.toggleFollow(third.request.task)
        defer { list.notes.finishSaving() }
        let followed = list.home(.followed, matching: "")
        let only = try XCTUnwrap(list.page(in: followed, selected: first.request.id))
        XCTAssertEqual(only.request.id, third.request.id)
        XCTAssertNil(only.next)
        await server.serve(["a": "[\(ask),\(permission),\(done)]", "b": "[\(ask),\(done)]"])
        await list.load()
        let last = try XCTUnwrap(list.page(in: home, selected: third.request.id))
        XCTAssertEqual(last.total, 1)
        XCTAssertEqual(last.request.id, second.request.id)
        await server.serve(["a": "[\(ask),\(permission),\(done),\(denied)]", "b": "[\(ask),\(done)]"])
        await list.load()
        XCTAssertNil(list.page(in: home, selected: last.request.id))
        XCTAssertTrue(list.home(.needsYou, matching: "").isEmpty)
        XCTAssertEqual(list.activity(last.request.task), .received)
    }

    func testAnUnreadableTaskKeepsBothDraftsAndItsFollowAcrossRelaunchUntilACompleteListDropsIt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try list()
        await first.load()
        first.toggleFollow(try XCTUnwrap(first.tasks.first))
        first.notes.value.edit("composer", in: "a")
        first.notes.value.edit("sheet", in: "a", wait: "w")
        let saved = first.notes.value
        await server.list(.unknownOwner)
        await first.load()
        XCTAssertEqual(first.tasks.map(\.id), ["b"])
        first.notes.finishSaving()
        let next = try list()
        XCTAssertEqual(next.notes.value, saved)
        await server.list(.all)
        await next.load()
        XCTAssertEqual(next.notes.value, saved)
        await server.list(.removed)
        await next.load()
        next.notes.finishSaving()
        XCTAssertEqual(try list().notes.value, PhoneNotes())
    }

    func testTheFirstSuccessfulReadOfAStoppedTaskSetsItsStartingPosition() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try list()
        await server.stop()
        await first.load()
        let task = try XCTUnwrap(first.tasks.first)
        first.toggleFollow(task)
        await server.history(nil)
        await first.load()
        XCTAssertNotNil(first.failure)
        first.notes.finishSaving()
        let next = try list()
        defer { next.notes.finishSaving() }
        await server.history(2)
        await next.load()
        XCTAssertEqual(next.journal(of: task).count, 2)
        XCTAssertFalse(next.hasNews(task))
        await server.history(3)
        await next.load()
        XCTAssertTrue(next.hasNews(task))
    }

    func testAFollowBeforeTheTaskStopsKeepsItsLastMessageUnread() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try list()
        defer { first.notes.finishSaving() }
        await first.load()
        let task = try XCTUnwrap(first.tasks.first)
        first.toggleFollow(task)
        await server.stop()
        await server.history(3)
        await first.load()
        XCTAssertTrue(first.hasNews(task))
    }

    func testAnUnpairRetriesOnlyItsOwnFileAfterLosingTheListAndRelaunching() async throws {
        defer {
            UserDefaults.standard.removePersistentDomain(forName: root.lastPathComponent)
            try? FileManager.default.removeItem(at: root)
        }
        let other = try list(device: "two")
        other.notes.value.edit("preserve", in: "b")
        other.notes.finishSaving()
        for remote in [false, true] {
            let storage = files()
            var removed = false
            var paired: TaskList? = try list(storage: storage) { _ in removed = true }
            weak var old = paired
            let file = storage.file(for: try XCTUnwrap(paired?.link.phone))
            paired?.notes.value.edit("private", in: "a")
            paired?.notes.finishSaving()
            let directory = storage.directory.path
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory) }
            if remote {
                await server.list(.revoked)
                await paired?.load()
                XCTAssertTrue(removed)
            } else {
                paired?.notes.erase()
            }
            paired = nil
            XCTAssertNil(old)
            XCTAssertTrue(storage.needsCleanup)
            let restarted = files()
            XCTAssertTrue(restarted.needsCleanup)
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory)
            if remote { restarted.retry() }
            XCTAssertFalse(files().needsCleanup)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            XCTAssertEqual(try list(device: "two").notes.value.text("b"), "preserve")
        }
    }

    func testAnUnreadableFileIsNeverOverwrittenAndEitherUnpairRemovesOnlyThatPairing() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let other = try list(device: "two")
        other.notes.value.edit("keep", in: "a")
        other.notes.finishSaving()
        for remote in [false, true] {
            let first = try list()
            first.notes.value.edit("private", in: "a")
            first.notes.finishSaving()
            let folder = root.appending(path: "TaskNotes")
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            let file = try XCTUnwrap(files.first { (try? String(contentsOf: $0, encoding: .utf8))?.contains("private") == true })
            let broken = Data(#"{"positions":"unknown","drafts":{"a":{"":"private"}}}"#.utf8)
            try broken.write(to: file)
            var removed = false
            let again = try list { _ in removed = true }
            XCTAssertNotNil(again.notes.failure)
            again.notes.value.edit("new", in: "a")
            again.notes.finishSaving()
            XCTAssertEqual(try Data(contentsOf: file), broken)
            if remote {
                await server.list(.revoked)
                await again.load()
                XCTAssertTrue(removed)
            } else {
                again.notes.erase()
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            XCTAssertEqual(try list(device: "two").notes.value.text("a"), "keep")
        }
    }
}

actor TaskServer {
    enum Listing: Equatable { case all, unknownOwner, removed, revoked, offline, partial, rows([String]), presence([String], [String]) }
    private(set) var messageKeys: [UUID] = []
    private(set) var read: Set<String> = []
    private var listing = Listing.all
    private var stopped = false
    private var count: Int? = 2
    private var journals: [String: String] = [:]

    private var recorded: (text: String, status: Int)?
    private(set) var commands = 0
    private(set) var directRequests: [UUID] = []

    enum DirectFailure { case lostReceipt, refused }
    private var directFailures: [UUID: DirectFailure] = [:]

    func failOnce(_ id: UUID, with failure: DirectFailure) { directFailures[id] = failure }

    func record(_ answer: String, status: Int, then journal: String) {
        recorded = (answer, status)
        commands = 0
        journals["a"] = journal
    }

    func serve(_ pages: [String: String]) { journals = pages }

    func list(_ listing: Listing) { self.listing = listing }
    func stop() { stopped = true }
    func history(_ count: Int?) { self.count = count }

    func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        func response(_ text: String, _ status: Int = 200) -> (Data, URLResponse) {
            (Data(text.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        if request.httpMethod == "PUT", url.deletingLastPathComponent().lastPathComponent == "images" { return response("") }
        switch url.lastPathComponent {
        case "direct":
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
            let message = body["message"] as? [String: Any]
            let id = try XCTUnwrap((message ?? body)["id"] as? String)
            if message != nil {
                let key = try XCTUnwrap(UUID(uuidString: id))
                directRequests.append(key)
                switch directFailures.removeValue(forKey: key) {
                case .lostReceipt: throw URLError(.networkConnectionLost)
                case .refused: return response(#"{"error":"rejected"}"#, 409)
                case nil: break
                }
            }
            let state = message == nil ? "cancelled" : "queued"
            return response(#"{"id":"\#(id)","state":"\#(state)"}"#)
        case "commands":
            commands += 1
            if recorded == nil {
                let post = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
                let key = try XCTUnwrap((post["idempotencyKey"] as? String).flatMap(UUID.init(uuidString:)))
                let first = !messageKeys.contains(key)
                messageKeys.append(key)
                if first { throw URLError(.networkConnectionLost) }
                var message = try XCTUnwrap(post["body"] as? [String: Any])
                message["from"] = "user"
                let data = try JSONSerialization.data(withJSONObject: ["seq": 3, "type": "message", "data": message])
                return response(String(decoding: data, as: UTF8.self))
            }
            let result = try XCTUnwrap(recorded)
            return response(result.text, result.status)
        case "tasks":
            if listing == .partial { return response(#"{"tasks":[],"agents":[],"complete":false}"#) }
            if listing == .offline { throw URLError(.notConnectedToInternet) }
            if case .presence(let tasks, let agents) = listing {
                XCTAssertEqual(url.query, "presence=1&away=1")
                return response(#"{"tasks":[\#(tasks.joined(separator: ","))],"agents":[\#(agents.joined(separator: ","))]}"#)
            }
            if case .rows(let rows) = listing { return response("[" + rows.joined(separator: ",") + "]") }
            if listing == .revoked { return response(#"{"error":"device not found"}"#, 404) }
            let owner = listing == .unknownOwner ? "future" : "mac"
            let status = stopped ? "stopped" : "working"
            let a = #"{"id":"a","title":"A","owner":"\#(owner)","wanted":"mac","status":"\#(status)"}"#
            let b = #"{"id":"b","title":"B","owner":"cloud","wanted":"cloud","status":"working"}"#
            return response(listing == .removed ? "[\(b)]" : "[\(a),\(b)]")
        case "journal":
            read.insert(url.deletingLastPathComponent().lastPathComponent)
            if let page = journals[url.deletingLastPathComponent().lastPathComponent] { return response(page) }
            guard url.path.contains("/a/") else { return response("[]") }
            guard let count else { throw URLError(.notConnectedToInternet) }
            let messages = (1...count).map { #"{"seq":\#($0),"type":"message","data":{"from":"agent","text":"Hello"}}"# }
            return response("[" + messages.joined(separator: ",") + "]")
        default: throw URLError(.badURL)
        }
    }
}
