import NiruxCore
import XCTest
@testable import NiruxPhoneModel

extension PhoneTaskListTests {
    func testReplyRouteAndPhotoStayWithTheOriginalQuestionAcrossSpaces() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let phone = try list()
        defer { phone.notes.finishSaving() }
        let creation = row("paper", space: "s", order: 0, name: "Création")
        let studio = row("other", space: "g", order: 1, name: "Studio")
            .replacingOccurrences(of: #""title":"other""#, with: #""title":"paper""#)
        let question = #"""
        [{"seq":1,"type":"message","data":{"from":"agent","text":"Quel papier préfères-tu ?"}},
         {"seq":2,"type":"wait.opened","data":{"wait":"turn-1234567890123"}}]
        """#
        let permission = #"[{"seq":1,"type":"permission.requested","data":{"requestId":"export","tool":"Bash","summary":"git push"}}]"#
        await server.serve(["paper": question, "other": question, "export": permission])
        await server.list(.rows([creation, studio, row("export", space: "s", order: 0)]))
        await phone.load()
        phone.space = "s"
        let task = try XCTUnwrap(phone.tasks.first { $0.id == "paper" })
        let export = try XCTUnwrap(phone.tasks.first { $0.id == "export" })
        let approval = try XCTUnwrap(phone.requests(export).first)
        XCTAssertNil(SessionRoute(approval, writes: true, in: phone))
        XCTAssertNil(SessionRoute(approval, writes: false, in: phone))
        let request = try XCTUnwrap(phone.requests(task).first)
        let route = try XCTUnwrap(SessionRoute(request, writes: true, in: phone))
        let reading = try XCTUnwrap(SessionRoute(request, writes: false, in: phone))
        XCTAssertEqual(route.question(in: phone), request.wait)
        XCTAssertEqual(reading.question(in: phone), request.wait)
        XCTAssertFalse(reading.writes)
        let photo = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([1])))
        phone.notes.attach([photo], in: route.id, wait: request.wait.id)
        XCTAssertEqual(phone.home(.drafts, matching: "").ordered.map(\.id), ["paper"])
        phone.notes.value.edit("Mat, 170 g", in: route.id, wait: request.wait.id)
        phone.remember(.reply(request.wait), in: route.id)
        XCTAssertNil(phone.switchSpace(to: "g", leaving: route))
        let shortcut = try XCTUnwrap(phone.shortcuts(in: "g").first)
        XCTAssertEqual(shortcut.id, "other")
        XCTAssertTrue(phone.home(.drafts, matching: "").isEmpty)
        XCTAssertFalse(phone.notes.value.hasDraft(shortcut.id))
        let restored = try XCTUnwrap(phone.switchSpace(to: "s", leaving: SessionRoute(id: shortcut.id)))
        let wait = try XCTUnwrap(restored.question(in: phone))
        XCTAssertEqual(restored, reading, "The way back raised the keyboard")
        XCTAssertEqual(phone.notes.value.text(restored.id, wait: wait.id), "Mat, 170 g")
        XCTAssertEqual(phone.notes.draftPhotos(restored.id, wait: wait.id).pictures, [photo])
        XCTAssertTrue(approval.canDecide(in: phone))
        let commands = await server.commands
        XCTAssertEqual(commands, 0)
        phone.setHidden(true, for: wait, in: task)
        XCTAssertNil(route.question(in: phone))
        XCTAssertNil(SessionRoute(request, writes: true, in: phone))
        phone.setHidden(false, for: wait, in: task)
        let reopened: [NiruxCloud.Entry] = [
            .init(seq: 3, data: .waitClosed(wait.id, by: nil)),
            .init(seq: 4, data: .message(from: .agent, text: "Et le carnet ?", answers: nil)),
            .init(seq: 5, data: .waitOpened(wait.id))
        ]
        phone.takeJournal(phone.journal(of: task) + reopened, for: task.id)
        XCTAssertEqual(route.question(in: phone), wait, "A closed question moves its reply nowhere")
        XCTAssertEqual(request.availability(in: phone), .closed)
        XCTAssertNil(SessionRoute(request, writes: true, in: phone))
        XCTAssertEqual(SessionRoute(request, writes: false, in: phone)?.question(in: phone), wait)

        let moved = row("paper", space: "g", order: 1, name: "Studio")
        await server.list(.rows([moved, studio]))
        await phone.load()
        XCTAssertFalse(route.isCurrent(in: phone))
        XCTAssertNil(phone.restorableSpace(route))
    }

    func testASavedReplyReopensOnItsQuestionOnlyWhileNothingElseIsWritten() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let phone = try list()
        defer { phone.notes.finishSaving() }
        let question = #"""
        [{"seq":1,"type":"message","data":{"from":"agent","text":"Quel papier préfères-tu ?"}},
         {"seq":2,"type":"wait.opened","data":{"wait":"q"}}]
        """#
        await server.serve(["paper": question, "other": question])
        await server.list(.rows([row("paper", space: "s", order: 0), row("other", space: "g", order: 1)]))
        await phone.load()
        let task = try XCTUnwrap(phone.tasks.first { $0.id == "paper" })
        let wait = try XCTUnwrap(phone.digests["paper"]?.question)
        XCTAssertNil(phone.draftedQuestion(in: "paper"))
        let photo = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([1])))
        phone.notes.attach([photo], in: "paper", wait: "q")
        XCTAssertEqual(phone.draftedQuestion(in: "paper"), wait)
        XCTAssertNil(phone.draftedQuestion(in: "other"))
        phone.notes.value.edit("Free message", in: "paper")
        XCTAssertNil(phone.draftedQuestion(in: "paper"))
        phone.notes.value.edit("", in: "paper")
        phone.setHidden(true, for: wait, in: task)
        XCTAssertNil(phone.draftedQuestion(in: "paper"))
        phone.setHidden(false, for: wait, in: task)
        XCTAssertEqual(phone.draftedQuestion(in: "paper"), wait)
        phone.takeJournal(phone.journal(of: task) + [
            .init(seq: 3, data: .waitClosed("q", by: nil)), .init(seq: 4, data: .waitOpened("next"))
        ], for: "paper")
        XCTAssertNil(phone.draftedQuestion(in: "paper"))
    }

    func testAShortcutKeepsTheThreadLeftBehindAndReplacesOneWhoseVisitEnded() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let phone = try list()
        defer { phone.notes.finishSaving() }
        let studio = row("other", space: "g", order: 1)
        await server.list(.rows([row("paper", space: "s", order: 0), studio]))
        await phone.load()
        let paper = SessionRoute(id: "paper", in: phone)
        let other = SessionRoute(id: "other", in: phone)
        let both = phone.openShortcut(other, over: [paper])
        XCTAssertEqual(both, [paper, other])
        XCTAssertEqual(phone.openShortcut(paper, over: both), [paper])
        XCTAssertEqual(phone.openShortcut(other, over: [paper]), both)
        XCTAssertEqual(phone.switchSpace(to: "s", leaving: other), paper)

        let replaced = row("paper", space: "s", order: 0).replacingOccurrences(of: #""agent":"codex""#, with: #""agent":"claude""#)
        await server.list(.rows([replaced, studio]))
        await phone.load()
        let renewed = SessionRoute(id: "paper", in: phone)
        XCTAssertNotEqual(renewed, paper)
        XCTAssertEqual(phone.openShortcut(renewed, over: both), [renewed])
        await server.list(.rows([replaced, studio] + ["a", "b"].map { row($0, space: "s", order: 0) }))
        await phone.load()
        for id in ["a", "b"] { phone.notes.value.edit("Draft", in: id) }
        XCTAssertEqual(phone.openShortcut(renewed, over: [paper]), [renewed])
        await server.list(.partial)
        await phone.load()
        XCTAssertEqual(phone.openShortcut(renewed, over: [other]), [other])
    }

    func testAnAnsweredQuestionOpensItsThreadAsUsualUnlessSomethingIsUnsent() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let phone = try list()
        defer { phone.notes.finishSaving() }
        await server.serve(["paper": #"""
        [{"seq":1,"type":"message","data":{"from":"agent","text":"Quel papier ?"}}, {"seq":2,"type":"wait.opened","data":{"wait":"q"}}]
        """#])
        await server.list(.rows([row("paper", space: "s", order: 0)]))
        await phone.load()
        let task = try XCTUnwrap(phone.tasks.first)
        let request = try XCTUnwrap(phone.requests(task).first)
        let route = try XCTUnwrap(SessionRoute(request, writes: false, in: phone))
        phone.takeJournal(phone.journal(of: task) + [
            .init(seq: 3, data: .message(from: .user, text: "Mat", answers: "q")), .init(seq: 4, data: .waitClosed("q", by: 3))
        ], for: "paper")
        XCTAssertNil(route.question(in: phone))
        phone.notes.value.edit("170 g", in: "paper", wait: "q")
        XCTAssertEqual(route.question(in: phone), request.wait)
    }

    func testTheWayBackAimsWhereTheThreadWasLeft() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let phone = try list()
        defer { phone.notes.finishSaving() }
        await server.serve(["paper": #"""
        [{"seq":1,"type":"message","data":{"from":"agent","text":"Quel papier ?"}}, {"seq":2,"type":"wait.opened","data":{"wait":"q"}}]
        """#])
        await server.list(.rows([row("paper", space: "s", order: 0), row("other", space: "g", order: 1)]))
        await phone.load()
        let task = try XCTUnwrap(phone.tasks.first { $0.id == "paper" })
        let request = try XCTUnwrap(phone.requests(task).first)
        let route = try XCTUnwrap(SessionRoute(request, writes: true, in: phone))
        func back(from input: ThreadState.Input?, meanwhile: () -> Void = {}) throws -> NiruxCloud.Wait? {
            phone.remember(input, in: "paper")
            XCTAssertNil(phone.switchSpace(to: "g", leaving: route))
            meanwhile()
            let restored = try XCTUnwrap(phone.switchSpace(to: "s", leaving: nil))
            XCTAssertFalse(restored.writes)
            return restored.question(in: phone)
        }
        XCTAssertEqual(try back(from: .reply(request.wait)), request.wait)
        XCTAssertNil(try back(from: .message))
        XCTAssertNil(try back(from: nil))
        let journal = phone.journal(of: task)
        XCTAssertNil(try back(from: .reply(request.wait)) {
            phone.takeJournal(journal + [.init(seq: 3, data: .waitClosed("q", by: nil))], for: "paper")
        }, "A question closed on the Mac leaves nothing to answer")
        phone.notes.value.edit("Mat", in: "paper", wait: "q")
        XCTAssertEqual(try back(from: .reply(request.wait)), request.wait)
    }

    func testDraftsAndHistoryCoverEverySpaceOfThisPairingOnly() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let phone = try list()
        let other = try list(device: "second")
        defer {
            phone.notes.finishSaving()
            other.notes.finishSaving()
        }
        let home = [row("song", space: "s", order: 0), row("sleeve", space: "s", order: 0, status: "stopped")]
        let design = [row("paper", space: "g", order: 1), row("places", space: "g", order: 1, status: "stopped")]
        await server.list(.rows(home + design))
        await phone.load()
        await other.load()
        phone.space = "s"
        let quote = try XCTUnwrap(ThreadQuote("Mat ou brillant ?"))
        phone.notes.value.edit(quote.adding(to: "Mat"), in: "paper", wait: "q")
        other.notes.value.edit("Elsewhere", in: "song")
        XCTAssertEqual(phone.drafts.map(\.id), ["g"])
        XCTAssertEqual(phone.drafts.flatMap(\.tasks).map(\.id), ["paper"])
        XCTAssertEqual(phone.draft(of: "paper").text, "Mat")
        XCTAssertTrue(phone.home(.drafts, matching: "").isEmpty)
        phone.notes.value.edit("Later", in: "sleeve")
        XCTAssertEqual(phone.home(.drafts, matching: "").count, 1)
        XCTAssertEqual(phone.home(.drafts, matching: "").taskCount, 0)
        phone.notes.value.edit("", in: "sleeve")
        XCTAssertEqual(phone.home(.all, matching: "", everywhere: true).history.map(\.id), ["s", "g"])
        XCTAssertEqual(phone.home(.all, matching: "").history.map(\.id), ["s"])
        XCTAssertEqual(phone.sessionCounts, ["s": 1, "g": 1])
        XCTAssertEqual(phone.shownSpace?.id, "s")

        let paper = SessionRoute(id: "paper", in: phone)
        let song = SessionRoute(id: "song", in: phone)
        XCTAssertEqual(phone.origin(of: paper, in: [paper])?.id, "s")
        XCTAssertEqual(phone.origin(of: song, in: [paper, song])?.id, "g")
        XCTAssertNil(phone.origin(of: song, in: [song]))

        await server.list(.partial)
        await phone.load()
        XCTAssertTrue(phone.sessionCounts.isEmpty)
        XCTAssertEqual(phone.space, "s")
        await server.list(.rows(home))
        await phone.load()
        XCTAssertTrue(phone.drafts.isEmpty)
        XCTAssertEqual(phone.shownSpace?.id, "s")
        await server.list(.revoked)
        await phone.load()
        XCTAssertTrue(phone.drafts.isEmpty)
        XCTAssertTrue(phone.home(.all, matching: "", everywhere: true).isEmpty)
    }

    func testTheOpeningOfTheListEndsAtItsFirstRequest() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let phone = try list()
        defer { phone.notes.finishSaving() }
        let ask = #"[{"seq":1,"type":"message","data":{"from":"agent","text":"Which one?"}},{"seq":2,"type":"wait.opened","data":{"wait":"turn-1234567890123"}}]"#
        await server.list(.rows(["a", "b"].map { row($0, space: "s", order: 0) } + ["c", "ask", "d"].map { row($0, space: "g", order: 1) }))
        await server.serve(["ask": ask])
        await phone.load()
        func opening(_ limit: Int) -> [[String]]? {
            phone.opening(of: phone.home(.all, matching: ""), limit: limit)?.map { $0.tasks.map(\.id) }
        }
        XCTAssertEqual(opening(9), [["a", "b"], ["ask"]])
        XCTAssertEqual(opening(1), [["a"], []])
        phone.space = "g"
        XCTAssertEqual(opening(9), [["ask"]])
        phone.space = "s"
        XCTAssertNil(opening(9))
        phone.space = nil
        let task = try XCTUnwrap(phone.tasks.first { $0.id == "ask" })
        phone.setHidden(true, for: try XCTUnwrap(phone.requests(task).first).wait, in: task)
        XCTAssertNil(opening(9))
    }

    func testSpaceShortcutsExcludeProfilesHistoryTransfersAndPartialLists() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let phone = try list()
        defer { phone.notes.finishSaving() }
        let rows = ["a", "b", "c"].map { row($0, space: "s", order: 0) }
        let stopped = row("archive", space: "s", order: 0, status: "stopped")
        let transfer = row("moving", space: "s", order: 0).replacingOccurrences(of: #""wanted":"mac""#, with: #""wanted":"cloud""#)
        let cards = [card("lead-1", cli: "codex"), card("author", cli: "codex", task: "a")]
        await server.list(.presence([stopped, transfer] + rows, cards))
        await phone.load()
        phone.notes.value.edit("Draft", in: "c")
        XCTAssertEqual(phone.shortcuts(in: "s").map(\.id), ["c", "b"])
        XCTAssertEqual(phone.shortcuts(in: "s", here: "b").map(\.id), ["b", "c"])
        XCTAssertTrue(phone.shortcuts(in: "other").isEmpty)
        await server.list(.partial)
        await phone.load()
        XCTAssertTrue(phone.shortcuts(in: "s").isEmpty)
    }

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
