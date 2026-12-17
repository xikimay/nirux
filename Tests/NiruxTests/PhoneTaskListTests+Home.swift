import NiruxCore
import XCTest
@testable import NiruxPhoneModel

extension PhoneTaskListTests {
    func testSwitchResumesOnlyTheThreadLeftInThatSpaceOnThisPairing() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try list()
        let other = try list(device: "second")
        defer {
            first.notes.finishSaving()
            other.notes.finishSaving()
        }
        let paper = row("paper", space: "s", order: 0, name: "Création")
        let studio = row("studio", space: "g", order: 1, name: "Studio")
            .replacingOccurrences(of: #""title":"studio""#, with: #""title":"paper""#)
        await server.list(.rows([paper, studio]))
        await first.load()
        let route = SessionRoute(id: "paper")
        let homonym = SessionRoute(id: "studio")
        first.space = "s"
        first.notes.value.edit("Mat", in: route.id)
        XCTAssertEqual(first.found("paper").map(\.id), ["paper", "studio"])
        XCTAssertNil(first.switchSpace(to: "g", leaving: route))
        first.setSelected(false)
        await other.load()
        XCTAssertNil(other.switchSpace(to: "s", leaving: nil))
        XCTAssertFalse(other.notes.value.hasDraft(route.id))
        XCTAssertNil(first.switchSpace(to: "s", leaving: nil))
        first.setSelected(true)
        await first.load()
        XCTAssertEqual(first.switchSpace(to: "s", leaving: homonym), route)
        XCTAssertEqual(first.shownSpace?.name, "Création")
        XCTAssertEqual(first.notes.value.text(route.id), "Mat")
        XCTAssertEqual(first.switchSpace(to: "g", leaving: nil), homonym)
        XCTAssertNil(first.switchSpace(to: "s", leaving: nil), "Back returned to the list")
        XCTAssertNil(first.switchSpace(to: "s", leaving: route))
        XCTAssertNil(first.switchSpace(to: "g", leaving: route))
        first.notes.finishSaving()
        let cold = try list()
        await cold.load()
        XCTAssertEqual(cold.space, "g")
        XCTAssertNil(cold.switchSpace(to: "s", leaving: nil))
        cold.notes.finishSaving()
        first.didOpen(route)
        XCTAssertNil(first.switchSpace(to: "s", leaving: nil), "A search or ring supersedes the remembered thread")
    }

    func testSwitchDropsRemovedMovedUncertainAndRevokedDestinations() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let phone = try list()
        let paper = row("paper", space: "s", order: 0)
        let other = row("other", space: "g", order: 1)
        let route = SessionRoute(id: "paper")
        for change: TaskServer.Listing in [
            .rows([other]), .rows([row("paper", space: "g", order: 1), other]),
            .presence([paper, other], [card("w", cli: "codex", task: "paper")]), .partial, .offline, .revoked
        ] {
            await server.list(.rows([paper, other]))
            await phone.load()
            XCTAssertNil(phone.switchSpace(to: "g", leaving: route))
            await server.list(change)
            await phone.load()
            await server.list(.rows([paper, other]))
            await phone.load()
            XCTAssertNil(phone.switchSpace(to: "s", leaving: nil))
        }
        XCTAssertTrue(phone.tasks.isEmpty)
        XCTAssertNil(phone.notes.activation)
    }

    func testShelfKeepsPortraitsStableAndRechecksAgentBindingsOnReturn() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let phone = try list()
        defer { phone.notes.finishSaving() }
        let rows = [row("first", space: "s", order: 0), row("second", space: "s", order: 0), row("other", space: "g", order: 1)]
        let lead = card("lead-profile", cli: "codex")
        let profiles = [card("w", cli: "codex", task: "first"), card("x", cli: "codex", task: "second"), lead]
        await server.list(.presence(rows, profiles))
        await phone.load()
        let shelf = phone.home(.all, matching: "").portraits
        XCTAssertEqual(shelf.map(\.title), ["Lead", "w", "x"])
        let profile = SessionRoute(shelf[0], in: phone)
        let bound = SessionRoute(shelf[1], in: phone)
        XCTAssertNil(profile.binding)
        XCTAssertNotNil(bound.binding)
        XCTAssertNil(phone.switchSpace(to: "g", leaving: profile))
        XCTAssertNil(phone.switchSpace(to: "s", leaving: nil))
        XCTAssertNil(phone.switchSpace(to: "g", leaving: bound))
        await server.serve(["second": #"[{"seq":1,"type":"permission.requested","data":{"requestId":"x","tool":"Read","summary":"poster.txt"}}]"#])
        await phone.load()
        XCTAssertEqual(phone.switchSpace(to: "s", leaving: nil), bound)
        XCTAssertEqual(phone.home(.all, matching: "").portraits.map(\.id), shelf.map(\.id))
        XCTAssertEqual(phone.home(.needsYou, matching: "").agents.map(\.title), ["x"])
        XCTAssertEqual(phone.home(.followed, matching: "").requestCount, 1)
        XCTAssertNil(phone.switchSpace(to: "g", leaving: bound))
        await server.list(.presence(rows, [card("y", cli: "codex", task: "first"), lead]))
        await phone.load()
        XCTAssertNil(phone.space(of: bound))
        XCTAssertNil(phone.switchSpace(to: "s", leaving: nil))
        await server.list(.presence(rows, profiles))
        await phone.load()
        XCTAssertNil(phone.switchSpace(to: "s", leaving: nil))
    }

    func testPreviewSeparatesOnlyRealQuestionsFromChangesAndPermissions() {
        typealias Entry = NiruxCloud.Entry
        func preview(_ journal: [Entry]) -> SessionPreview {
            SessionPreview(journal: journal, question: NiruxCloud.Digest(journal).question)
        }
        func said(_ n: Int, _ text: String) -> Entry {
            Entry(seq: n, data: .message(from: .agent, text: text, answers: nil))
        }
        let wait = Entry(seq: 3, data: .waitOpened("question"))
        let permission = Entry(seq: 4, data: .permissionRequested(wait: "p", tool: "Print", summary: "Print PDF?"))
        let change = "Le format passe en A3."
        let question = "Quel papier préfères-tu ?"
        for messages in [
            [said(1, change), said(2, question)],
            [said(1, change + " " + question)],
            [said(1, change + "\n" + question)],
            [said(1, "**" + change + "**\n" + question + "\n- Mat\n- Brillant")]
        ] {
            let item = preview(messages + [wait, permission])
            XCTAssertEqual(item.change, .message(change))
            XCTAssertEqual(item.question, question)
        }
        XCTAssertNil(preview([said(1, "Merci !"), wait]).question)
        XCTAssertNil(preview([permission]).question)
        XCTAssertNil(preview([said(1, question)]).question)
        XCTAssertNil(preview([]).change)
        let step = NiruxCloud.Step.tool("Read", target: "poster.txt")
        XCTAssertEqual(preview([said(1, change), Entry(seq: 2, data: .steps([step], skipped: 0))]).change, .step(step))
    }
}

extension PhoneTaskListTests {
    func testHomeAtScaleUsesExistingJournalsAndCountsNewsIndependentlyOfFilters() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let phone = try list()
        defer { phone.notes.finishSaving() }
        phone.space = "s"
        for (total, count) in [(36, 6), (100, 12)] {
            let tasks = (0..<total).map { row("print\($0)", space: "s", order: 0, status: "idle") }
            let history = (0..<11).map { row("archive\($0)", space: "s", order: 0, status: "stopped") }
            let spaces = (1...30).map { row("other\($0)", space: "other\($0)", order: $0, status: "stopped") }
            let agents = (0..<count).map { card("w\($0)", cli: "codex") }
            let page = #"[{"seq":1,"type":"message","data":{"from":"agent","text":"Les marges sont alignées."}}]"#
            await server.serve(Dictionary(uniqueKeysWithValues: (0..<total).map { ("print\($0)", page) }))
            await server.list(.presence(tasks + history + spaces, agents))
            await phone.load()
            let paper = try XCTUnwrap(phone.tasks.first)
            if !phone.notes.value.follows(paper.id) { phone.toggleFollow(paper) }
            let next = (phone.journal(of: paper).last?.seq ?? 0) + 1
            let change = NiruxCloud.Entry(seq: next, data: .message(from: .agent, text: "A3", answers: nil))
            phone.takeJournal(phone.journal(of: paper) + [change], for: paper.id)
            let home = phone.home(.all, matching: "")
            XCTAssertEqual(home.taskCount, total)
            XCTAssertEqual(home.historyCount, 11)
            XCTAssertEqual(home.portraits.count, count)
            XCTAssertEqual(home.newsCount, 1)
            XCTAssertEqual(phone.home(.needsYou, matching: "").newsCount, 1)
            XCTAssertEqual(phone.home(.followed, matching: "").ordered, [paper])
            XCTAssertEqual(phone.home(.all, matching: "other").historyCount, 30)
            let reads = await server.read
            XCTAssertEqual(reads, Set(home.ordered.map(\.id)))
            if ProcessInfo.processInfo.environment["NIRUX_PERF_BENCH"] == "1" {
                benchmark("iPhone · Sessions · \(total) current · \(count) agents", expected: total) {
                    let page = phone.home(.all, matching: "")
                    return page.ordered.map { task in
                        SessionPreview(journal: phone.journal(of: task), question: phone.digests[task.id]?.question)
                    }.count
                }
            }
            phone.notes.value.read(paper.id, through: next)
            XCTAssertEqual(phone.home(.all, matching: "").newsCount, 0)
        }
    }
}
