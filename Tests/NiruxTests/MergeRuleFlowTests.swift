import AppKit
import XCTest
@testable import Nirux

/// "Always…" (docs/design/agreements.md, "The rule"), from the yeses that bring it to the merges it lets through.
final class MergeRuleFlowTests: MergeQueueBoardTestCase {
    private static let train = #","cadence":"train""#

    // MARK: - The offer

    /// What the Lead's row offers now.
    @MainActor
    private func offered(in shell: NiruxShellView) -> SidebarRowOffer? {
        shell.updateSidebar()
        return shell.sidebar.lastInfos.first { $0.title == "widgets" }?.offers(now: Date()).first { $0.choices.first?.title == "Always…" }
    }

    @MainActor
    private func openRule(in shell: NiruxShellView, file: StaticString = #filePath, line: UInt = #line) throws -> AskCard {
        let offer = try XCTUnwrap(offered(in: shell), file: file, line: line)
        let row = try XCTUnwrap(shell.workspaces.first { $0.title == "widgets" })
        shell.sidebar.perform(try XCTUnwrap(offer.choices.first).action, inWorkspace: row.id)
        XCTAssertTrue(shell.requestsState.isInboxOpen, file: file, line: line)
        return try card(in: shell)
    }

    /// The Lead asks to merge `number`, and the user's click merges it.
    @MainActor
    private func agree(to number: Int, head: String, branches: [Int: String] = [:], warned: Bool = false, _ trains: Trains) throws {
        trains.client.update { Self.addReady([number: head], branches: branches, to: &$0.world) }
        _ = try ask("\(number)", Self.train, in: trains.shell)
        XCTAssertEqual(try card(in: trains.shell).lines.contains { !$0.warnings.isEmpty }, warned)
        try answer(.yes, in: trains.shell)
        trains.go(until: "#\(number) merged") { trains.client.world.pullRequests[number]?.state == .merged && !trains.queue.isRunning }
        trains.queue.clearSelection()
    }

    /// The space's asks as three such clicks leave them.
    @MainActor
    private func agreeThreeTimes(
        to numbers: [Int] = [21, 22, 23], _ trains: Trains, by title: String = "widgets", sparedBy right: MergeRight = .leadStartsQueue
    ) throws {
        let row = try XCTUnwrap(trains.shell.workspaces.first { $0.title == title })
        row.isLead = right == .leadStartsQueue
        let asker = Ask.Asker(workspaceID: row.id, agentUUID: row.columns.compactMap(\.agentUUID).first ?? "")
        try trains.shell.changeAsks(inSpace: trains.board.projectID) { book in
            for number in numbers {
                let id = UUID().uuidString, now = Date().timeIntervalSince1970
                _ = book.note(isYes: true, to: ["\(number)@\(Self.a)"], of: NiruxShellView.mergeSubject(MQ.widgets), by: asker, id: id, at: now)
                book.settle(id, yes: [], no: [], at: now)
                book.noteTold(id, at: now)
                book.noteSpared(id, by: right)
            }
        }
    }

    @MainActor
    private func yeses(sparedBy right: MergeRight, in shell: NiruxShellView, _ board: ProjectBoardController) throws -> Int {
        try shell.askBook(ofSpace: board.projectID).yesesInARow(sparedBy: right, at: Date()).count
    }

    @MainActor
    private func end(of right: MergeRight, _ trains: Trains) -> Date? { trains.shell.givenRights?.given(inSpace: trains.board.projectID)[right] }

    /// Three clicks, the offer, its card, its click; the next train asks nothing; off, and its Undo.
    @MainActor
    func testTheThirdYesInARowOffersToStopAsking() throws {
        let api = try XCTUnwrap(Self.boardPullRequests.components(separatedBy: "},\n  {").last).dropLast()
        let more = [16, 18].map { number in
            api.replacingOccurrences(of: "\"number\": 14", with: "\"number\": \(number)").replacingOccurrences(of: "feat/api", with: "feat/\(number)")
        }
        try withTrains(open: Self.boardPullRequests.dropLast() + more.map { ",{" + $0 }.joined() + "]") { trains in
            let shell = trains.shell, now = Date()
            shell.sideEffects.wallNow = { now }
            for (number, head) in [(12, Self.a), (14, Self.b), (16, MQ.sha("c"))] {
                XCTAssertNil(offered(in: shell))
                try agree(to: number, head: head, trains)
            }
            XCTAssertEqual(offered(in: shell)?.heading, "You said yes 3 times in a row")
            XCTAssertEqual(shell.mergeRights(inSpace: trains.board.projectID), [], "the offer gives nothing")

            let card = try openRule(in: shell), end = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 30, to: now))
            XCTAssertEqual(card.question, "Merge without asking in “Board”, until \(MergeRule.day(end))?")
            XCTAssertTrue(card.text.contains(MergeRule.time(end)), card.text)
            XCTAssertTrue(card.text.contains("#12, #14, and #16"), card.text)
            XCTAssertEqual(card.lines.map(\.title), [MergeRight.leadStartsQueue.title])
            XCTAssertEqual(shell.mergeRights(inSpace: trains.board.projectID), [], "nor does its card")
            XCTAssertNil(offered(in: shell), "the card has its place")

            try answer(.yes, in: shell)
            let given = try XCTUnwrap(self.end(of: .leadStartsQueue, trains))
            XCTAssertEqual(MergeRule.time(given), MergeRule.time(end))
            XCTAssertLessThanOrEqual(given, end)
            XCTAssertEqual(shell.askRequests, [])
            XCTAssertNil(offered(in: shell))
            shell.showSpaceSettings(profileID: trains.board.projectID, tab: .lead)
            let state = try XCTUnwrap(shell.spaceSettings?.lead.rightStateLabels[.leadStartsQueue])
            XCTAssertTrue(state.stringValue.hasPrefix("On until \(MergeRule.time(end))."), state.stringValue)
            XCTAssertFalse(state.isHidden)

            trains.client.update { Self.addReady([18: MQ.sha("d")], to: &$0.world) }
            XCTAssertFalse(try callQueueTool(#"{"prs":[18]\#(Self.train)}"#, shell: shell).isError)
            trains.go(until: "#18 merged") { trains.client.world.pullRequests[18]?.state == .merged }
            XCTAssertEqual(trains.bySetting[18], true)
            XCTAssertEqual(shell.askRequests, [])

            let row = try XCTUnwrap(shell.workspaces.first { $0.title == "widgets" })
            shell.undoSetupChange(try XCTUnwrap(shell.sidebar.lastInfos.first { $0.id == row.id }?.setupChange).id, workspaceID: row.id)
            XCTAssertEqual(shell.mergeRights(inSpace: trains.board.projectID), [])
            XCTAssertNil(offered(in: shell), "those yeses had their offer")
        }
    }

    /// What the user does themselves on the Board isn't a yes to an agent; words are one; and an Undo is a no.
    @MainActor
    func testWhatCountsAsAYesInARow() throws {
        try withTrains { trains in
            let shell = trains.shell, row = { try self.yeses(sparedBy: .leadStartsQueue, in: shell, trains.board) }
            try XCTUnwrap(shell.workspaces.first { $0.title == "widgets" }).isLead = true
            trains.queue.addToSelection(12, repository: MQ.widgets)
            shell.requestMergeQueueStart(board: trains.board, section: nil, cadence: .train)
            let sheet = try XCTUnwrap(shell.mergeQueueConfirmation)
            waitUntil("the sheet read GitHub") { sheet.startButton?.isEnabled == true }
            try click(try XCTUnwrap(sheet.startButton))
            trains.toTheEnd()
            XCTAssertEqual(trains.merged, [12])
            XCTAssertEqual(try row(), 0)

            trains.client.update {
                Self.addReady([14: Self.b], to: &$0.world)
                $0.world.defaultChecks = MQ.checks(MQ.checkRun(id: 9, status: "IN_PROGRESS", conclusion: nil))
            }
            try say("yes", to: "widgets", asked: "Shall I merge #14?", onceRead: ["login": (14, Self.b)], in: shell)
            _ = try ask("14", Self.train, in: shell)
            trains.go(until: "the train’s checks") { trains.queue.isRunning && trains.queue.engine?.train?.step == .waitingForChecks }
            XCTAssertEqual(try row(), 1)
            try agreeThreeTimes(trains)
            XCTAssertEqual(shell.ruleOffers(inSpaces: [trains.board.projectID]).count, 1)
            XCTAssertNil(offered(in: shell), "its row has the Undo first")
            shell.takeBackMerges(try XCTUnwrap(shell.mergeReceipts.values.first?.first?.id))
            XCTAssertEqual(try row(), 0, "an Undo is a no")
        }
    }

    /// Whatever they were about: words that take back a yes no queue had yet, and the Stop of a queue of the user's own.
    @MainActor
    func testAStopEndsTheRow() throws {
        try withTrains { trains in
            let shell = trains.shell, row = { try self.yeses(sparedBy: .leadStartsQueue, in: shell, trains.board) }
            try agreeThreeTimes(trains)
            try say("yes", to: "widgets", asked: "Shall I merge #14?", onceRead: ["login": (14, Self.b)], in: shell)
            XCTAssertEqual(try row(), 3)
            try say("stop merging", to: "widgets", asked: "Anything else?", in: shell)
            XCTAssertEqual(try row(), 0)
            try agreeThreeTimes(trains)
            XCTAssertEqual(try row(), 3)
            try say("stop merging", to: "widgets", asked: "Anything else?", in: shell)
            XCTAssertEqual(try row(), 0, "with no yes left to take back")

            try agreeThreeTimes(trains)
            XCTAssertEqual(try row(), 3)
            trains.queue.addToSelection(12, repository: MQ.widgets)
            shell.requestMergeQueueStart(board: trains.board, section: nil, cadence: .train)
            let sheet = try XCTUnwrap(shell.mergeQueueConfirmation)
            waitUntil("the sheet read GitHub") { sheet.startButton?.isEnabled == true }
            try click(try XCTUnwrap(sheet.startButton))
            shell.stopMergeQueue(board: trains.board, section: nil)
            XCTAssertEqual(try row(), 0)
        }
    }

    /// The queue has a part of it: the rest may be the user's to judge.
    @MainActor
    func testAYesUsedInPartDoesNotCount() throws {
        try withTrains { trains in
            let shell = trains.shell
            let lead = try XCTUnwrap(shell.workspaces.first { $0.title == "widgets" })
            shell.mergeAsks.yeses.note(
                [.init(number: 12, head: Self.a), .init(number: 14, head: Self.b)], on: nil, by: .init(workspaceID: lead.id, agentUUID: "agent"),
                answer: "both", at: Date().timeIntervalSince1970, as: .standing, in: trains.queue.key
            )
            _ = try callQueueTool(#"{"prs":[14]\#(Self.train)}"#, shell: shell)
            XCTAssertEqual(shell.askRequests, [])
            XCTAssertEqual(trains.queue.engine?.entries.map(\.number), [14])
            XCTAssertEqual(try yeses(sparedBy: .leadStartsQueue, in: shell, trains.board), 0)
        }
    }

    /// A card with a warning, and one asked again after a no.
    @MainActor
    func testAYesToWhatTheRightWouldRefuseDoesNotCount() throws {
        try withTrains { trains in
            let shell = trains.shell, lead = try XCTUnwrap(shell.workspaces.first { $0.title == "widgets" })
            lead.isLead = true
            try agree(to: 12, head: Self.a, branches: [12: "feat/login"], warned: true, trains)
            XCTAssertEqual(try yeses(sparedBy: .leadStartsQueue, in: shell, trains.board), 0)

            trains.client.update { Self.addReady([14: Self.b], to: &$0.world) }
            _ = try ask("14", Self.train, in: shell)
            try answer(.no, in: shell)
            try agree(to: 14, head: MQ.sha("c"), trains)
            XCTAssertEqual(try yeses(sparedBy: .leadStartsQueue, in: shell, trains.board), 0)
        }
    }

    /// Without a Lead, the right is the tasks', on the row of the one whose merge the user agreed to last.
    @MainActor
    func testWithoutALeadTheOfferIsOnItsTask() throws {
        try withTrains { trains in
            let shell = trains.shell
            try agreeThreeTimes(to: [22, 21, 22], trains, by: "login", sparedBy: .tasksQueue)
            XCTAssertNil(offered(in: shell))
            let task = try XCTUnwrap(shell.sidebar.lastInfos.first { $0.title == "login" })
            XCTAssertEqual(task.ruleOffer?.right, .tasksQueue)
            shell.openOfferedRule(on: task.id)
            let card = try card(in: shell)
            XCTAssertEqual(card.lines.map(\.id), [MergeRight.tasksQueue.rawValue])
            XCTAssertTrue(card.text.contains("about #21 and #22"), "each once: \(card.text)")
            try answer(.yes, in: shell)
            XCTAssertEqual(shell.mergeRights(inSpace: trains.board.projectID), [.tasksQueue])
        }
    }

    /// The tasks' right asks for a code review of the last commit, which their proposal doesn't.
    @MainActor
    func testAYesToWhatNoReviewReadDoesNotCountForTasks() throws {
        try agreeToAProposal { shell, _, client in _ = try push("login", number: 12, in: shell, to: client) }
    }

    /// They only ride trains.
    @MainActor
    func testAYesDoesNotCountWhereTasksCannotRide() throws {
        try agreeToAProposal { _, board, _ in
            let store = try XCTUnwrap(BoardConfigStore(spaceID: board.projectID))
            var config = try XCTUnwrap(store.load().config)
            config.mergeMethod = .squash
            _ = try store.save(config).get()
            board.reload()
            waitUntil("the Board's settings") { board.sections.contains { board.loaded(for: $0)?.queueSettings?.mergeMethod == .squash } }
        }
    }

    /// A task's, on its card, which the tasks' right would not have merged.
    @MainActor
    private func agreeToAProposal(after change: (NiruxShellView, ProjectBoardController, FakeQueueClient) throws -> Void) throws {
        try withTasks(allowed: false, leadStarts: false) { shell, board, queue, client in
            try XCTUnwrap(shell.workspaces.first { $0.title == "widgets" }).isLead = false
            try change(shell, board, client)
            _ = try queueOwn("login", shell: shell)
            passTaskQueues(shell, in: 0)
            try answer(.yes, in: shell)
            waitUntil("its queue") { queue.engine != nil }
            XCTAssertEqual(try yeses(sparedBy: .tasksQueue, in: shell, board), 0)
        }
    }

    /// The team off while the card waits, there is nothing left to allow.
    @MainActor
    func testTheCardGoesWithTheTeam() throws {
        try withTrains { trains in
            let shell = trains.shell
            try agreeThreeTimes(trains)
            let setTeam = { (team: Bool?) in _ = shell.changeSpaceDefaults(spaceID: trains.board.projectID) { $0.team = team } }
            _ = try openRule(in: shell)
            setTeam(false)
            shell.followAsks()
            XCTAssertEqual(shell.askRequests, [])

            setTeam(nil)
            _ = try openRule(in: shell)
            setTeam(false)
            try answer(.yes, in: shell)
            XCTAssertNil(end(of: .leadStartsQueue, trains), "nor by a click before Nirux took it away")
            XCTAssertEqual(shell.askRequests, [])
        }
    }

    /// Not Now holds: neither the offer nor its card is back for ninety days.
    @MainActor
    func testNotNowPutsTheOfferAway() throws {
        try withTrains { trains in
            let shell = trains.shell
            try agreeThreeTimes(trains)
            _ = try openRule(in: shell)
            try answer(.no, in: shell)
            XCTAssertNil(offered(in: shell))
            XCTAssertEqual(shell.mergeRights(inSpace: trains.board.projectID), [])
            try agreeThreeTimes(trains)
            XCTAssertNil(offered(in: shell), "nor after more of them")
        }
    }

    /// One given for good, or for longer, is never shortened.
    @MainActor
    func testTheCardNeverShortensARight() throws {
        try withTrains { trains in
            let shell = trains.shell
            try agreeThreeTimes(trains)
            _ = try openRule(in: shell)
            trains.allow()
            try answer(.yes, in: shell)
            XCTAssertEqual(end(of: .leadStartsQueue, trains), .distantFuture)
            XCTAssertNil(offered(in: shell))
        }
    }

    /// The Keychain refuses: nothing is given, and the card stays to try again.
    @MainActor
    func testARefusedClickGivesNothing() throws {
        try withTrains { trains in
            let shell = trains.shell, kept = shell.rightsStore
            try agreeThreeTimes(trains)
            _ = try openRule(in: shell)
            shell.rightsStore = GivenRights.Store(read: kept.read, write: { _ in throw CocoaError(.fileWriteNoPermission) })
            try answer(.yes, in: shell)
            XCTAssertEqual(shell.mergeRights(inSpace: trains.board.projectID), [])
            XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: trains.board.projectID).mergeRights, [])
            _ = try card(in: shell)
            XCTAssertEqual(try yeses(sparedBy: .leadStartsQueue, in: shell, trains.board), 3, "a relaunch would offer it again")
            shell.rightsStore = kept
            try answer(.yes, in: shell)
            XCTAssertEqual(shell.mergeRights(inSpace: trains.board.projectID), [.leadStartsQueue])
        }
    }

    // MARK: - Beside "full autonomy"

    /// One card for both ways: the words take the place of the other, whose click gives nothing any more, and a Not Now to
    /// theirs leaves the offer.
    @MainActor
    func testTheWordsTakeThePlaceOfTheOfferedCard() throws {
        try withTrains { trains in
            let shell = trains.shell, space = trains.board.projectID
            try agreeThreeTimes(trains)
            _ = try openRule(in: shell)
            let offered = try XCTUnwrap(shell.askRequests.first)
            try say("full autonomy", to: "widgets", asked: "Anything else?", in: shell)
            XCTAssertEqual(try card(in: shell).lines.count, 2)
            shell.answerRequest(offered, .ask(.yes), button: NSView())
            XCTAssertEqual(shell.mergeRights(inSpace: space), [])
            XCTAssertNil(self.offered(in: shell), "a card shows")
            try answer(.no, in: shell)
            XCTAssertNotNil(self.offered(in: shell))
            _ = try openRule(in: shell)
            try answer(.no, in: shell)
            XCTAssertNil(self.offered(in: shell))
            try say("full autonomy", to: "widgets", asked: "Anything else?", in: shell)
            XCTAssertEqual(shell.askRequests.count, 1, "nor does a Not Now to the offer hold the words off")
        }
    }

    /// A night that ended takes three new yeses; undone, it leaves the end of the rule before it, which takes one.
    @MainActor
    func testANightBringsNoOfferBack() throws {
        try withTrains { trains in
            let shell = trains.shell, space = trains.board.projectID, before = Date().addingTimeInterval(-3600)
            allow(until: before, trains)
            let row = try XCTUnwrap(shell.workspaces.first { $0.title == "widgets" })
            row.isLead = true
            let night = { [self] () throws -> Date in
                try say("full autonomy", to: "widgets", asked: "Anything else?", in: shell)
                try answer(.yes, in: shell)
                return try XCTUnwrap(end(of: .leadStartsQueue, trains))
            }
            let morning = try night()
            XCTAssertGreaterThan(morning, Date())
            shell.updateSidebar()
            shell.undoSetupChange(try XCTUnwrap(shell.sidebar.lastInfos.first { $0.id == row.id }?.setupChange).id, workspaceID: row.id)
            XCTAssertEqual(end(of: .leadStartsQueue, trains), before, "as it was, and over")
            XCTAssertEqual(shell.mergeRights(inSpace: space), [])
            try agree(to: 12, head: Self.a, trains)
            XCTAssertEqual(offered(in: shell)?.heading?.hasPrefix("Merging without asking ended on "), true)

            XCTAssertEqual(try night(), morning)
            shell.sideEffects.wallNow = { morning }
            shell.endRights()
            try trains.shell.changeAsks(inSpace: space) { book in
                let id = UUID().uuidString, asker = Ask.Asker(workspaceID: row.id, agentUUID: "")
                _ = book.note(isYes: true, to: ["21@\(Self.a)"], of: NiruxShellView.mergeSubject(MQ.widgets), by: asker, id: id, at: morning.timeIntervalSince1970 + 1)
                book.settle(id, yes: [], no: [], at: morning.timeIntervalSince1970 + 1)
                book.noteTold(id, at: morning.timeIntervalSince1970 + 1)
                book.noteSpared(id, by: .leadStartsQueue)
            }
            shell.sideEffects.wallNow = { morning.addingTimeInterval(2) }
            XCTAssertEqual(try shell.askBook(ofSpace: space).yesesInARow(sparedBy: .leadStartsQueue, at: morning.addingTimeInterval(2)).count, 1)
            XCTAssertNil(offered(in: shell))
        }
    }

    // MARK: - The end

    @MainActor
    private func allow(until end: Date, _ trains: Trains) {
        trains.shell.changeSpaceDefaults(spaceID: trains.board.projectID, until: [.leadStartsQueue: end]) { $0.leadStartsMergeQueue = true }
    }

    /// Queued before it, a train doesn't merge after it: it says that the right ended, and a new one resumes it.
    @MainActor
    func testATrainThatOutlivesTheRightStops() throws {
        try withTrains { trains in
            let shell = trains.shell, end = Date().addingTimeInterval(3600)
            allow(until: end, trains)
            try trains.toItsChecks { _ = try callQueueTool(#"{"prs":[12,14]\#(Self.train)}"#, shell: shell) }
            shell.sideEffects.wallNow = { end }
            trains.checksPass()
            trains.toTheEnd()
            XCTAssertEqual(trains.merged, [])
            let reason = try XCTUnwrap(trains.queue.saved?.stopReason)
            XCTAssertTrue(reason.isWithheld)
            XCTAssertTrue(reason.message.contains("“\(MergeRight.leadStartsQueue.title)” ended on \(MergeRule.time(end))"), reason.message)

            allow(until: end.addingTimeInterval(3600), trains)
            XCTAssertTrue(try callQueueTool(#"{"prs":[12,14]\#(Self.train)}"#, shell: shell).text.hasPrefix("Resumed "))
            trains.toTheEnd()
            XCTAssertEqual(trains.merged, [12, 14])
        }
    }

    /// Nobody clicks: at the end the switch goes off, its file loses the right, and the next yes offers it again.
    @MainActor
    func testWhatShowsFollowsTheEnd() throws {
        try withTrains { trains in
            let shell = trains.shell, end = Date().addingTimeInterval(3600), space = trains.board.projectID
            var atTheEnd: (date: Date, step: @MainActor @Sendable () -> Void)?
            shell.sideEffects.atWallTime = { atTheEnd = ($0, $1) }
            allow(until: end, trains)
            XCTAssertEqual(atTheEnd?.date, end)
            shell.showSpaceSettings(profileID: space, tab: .lead)
            let pane = try XCTUnwrap(shell.spaceSettings?.lead)
            XCTAssertEqual(pane.startsMergeQueueSwitch.state, .on)

            shell.sideEffects.wallNow = { end }
            atTheEnd?.step()
            XCTAssertEqual(pane.startsMergeQueueSwitch.state, .off)
            XCTAssertEqual(pane.rightStateLabels[.leadStartsQueue]?.stringValue, "It was on until \(MergeRule.time(end)).")
            XCTAssertTrue(pane.uncountedRightsLabel.isHidden, "given with a click, and over")
            XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: space).mergeRights, [])
            XCTAssertNil(offered(in: shell))
            shell.sideEffects.wallNow = { end.addingTimeInterval(7 * 24 * 3600) }
            shell.refreshSpaceSettingsLead()
            XCTAssertEqual(pane.rightStateLabels[.leadStartsQueue]?.isHidden, true, "no news any more")

            shell.sideEffects.wallNow = Date.init
            allow(until: Date().addingTimeInterval(-1), trains)
            try agree(to: 12, head: Self.a, trains)
            XCTAssertEqual(offered(in: shell)?.heading?.hasPrefix("Merging without asking ended on "), true)
            try say("stop merging", to: "widgets", asked: "Anything else?", in: shell)
            try agree(to: 14, head: Self.b, trains)
            XCTAssertNil(offered(in: shell), "a no since: three yeses again")
        }
    }

    /// Kept through a quit with its end, or over meanwhile.
    @MainActor
    func testARelaunchKeepsTheEnd() throws {
        try withTrains { trains in
            let space = trains.board.projectID, end = Date().addingTimeInterval(3600)
            allow(until: end, trains)
            try relaunch(trains.shell) { shell, _ in
                XCTAssertEqual(shell.mergeRights(inSpace: space), [.leadStartsQueue])
                XCTAssertEqual(shell.rightEnds(inSpace: space)[.leadStartsQueue].map(MergeRule.time), MergeRule.time(end))
            }
            allow(until: Date().addingTimeInterval(-1), trains)
            XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: space).mergeRights, [.leadStartsQueue], "Nirux wasn’t there at its end")
            try relaunch(trains.shell) { shell, _ in
                XCTAssertEqual(shell.mergeRights(inSpace: space), [])
                XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: space).mergeRights, [])
                XCTAssertNil(shell.uncountedRights(in: SpaceDefaultsStore.defaults(forSpace: space), ofSpace: space))
            }
        }
    }

    // MARK: - What You Agreed To…

    /// What is allowed now comes first, with what it let through; its row opens the switch.
    @MainActor
    func testTheListBeginsWithWhatIsAllowedNow() throws {
        try withTrains { trains in
            let shell = trains.shell, end = Date().addingTimeInterval(3600)
            shell.sideEffects.readMerges = { _, since in
                let merges = [12, 14].map { number in
                    Agreement.Merge(
                        pullRequest: .init(repository: "acme/widgets", number: number), title: "Change \(number)",
                        url: "https://github.com/acme/widgets/pull/\(number)", head: number == 12 ? Self.a : Self.b, openedAt: since,
                        mergedAt: Date().timeIntervalSince1970
                    )
                }
                return (merges, nil)
            }
            allow(until: end, trains)
            let allowed = { shell.commandPalette?.filteredActions.first }, readMerges = shell.sideEffects.readMerges
            shell.sideEffects.readMerges = { _, _ in ([], .noAnswer("offline")) }
            shell.showAgreements()
            waitUntil("GitHub not read") { shell.commandPalette?.filteredActions.last?.title.contains("offline") == true }
            XCTAssertEqual(allowed()?.subtitle, "Until \(MergeRule.time(end))", "no count of what wasn’t read")

            shell.sideEffects.readMerges = readMerges
            _ = try callQueueTool(#"{"prs":[12,14]\#(Self.train)}"#, shell: shell)
            trains.toTheEnd()
            shell.showAgreements()
            waitUntil("what the right let through") { allowed()?.subtitle.contains("2 merges") == true }
            XCTAssertEqual(allowed()?.title, "Allowed now: the Lead starts the merge queue")
            let began = try XCTUnwrap(AgreementLog.shared.lines.load(spaceID: trains.board.projectID).lazy.compactMap { line in
                if case .began(let at) = line { Date(timeIntervalSince1970: at) } else { nil }
            }.first)
            XCTAssertEqual(allowed()?.subtitle, "Until \(MergeRule.time(end)) · it let 2 merges through since \(MergeRule.day(began))")
            allowed()?.action()
            XCTAssertEqual(shell.spaceSettings?.selectedTab, .lead)

            trains.allow(false)
            shell.showAgreements()
            waitUntil("the merges alone") { allowed()?.title.hasPrefix("Merged #") == true }
        }
    }
}
