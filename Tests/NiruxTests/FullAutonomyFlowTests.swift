import AppKit
import XCTest
@testable import Nirux

/// "Full autonomy" typed to an agent (docs/design/agreements.md, "Until the morning"), from the words to the merges its card
/// lets through.
final class FullAutonomyFlowTests: MergeQueueBoardTestCase {
    private static let train = #","cadence":"train""#
    private static let words = "full autonomy tonight, I’m off to bed"

    @MainActor
    private func shown(_ kind: String, in shell: NiruxShellView) -> (request: WaitingRequest, card: AskCard)? {
        shell.askRequests.lazy.compactMap { request in
            if case .ask(_, let card) = request.kind, card.subject.kind == kind { (request, card) } else { nil }
        }.first
    }

    @MainActor
    private func click(_ answers: AskAnswer..., on kind: String = MergeRule.kind, in shell: NiruxShellView) throws {
        for answer in answers { shell.answerRequest(try XCTUnwrap(shown(kind, in: shell)).request, .ask(answer), button: NSView()) }
    }

    @MainActor
    private func type(_ words: String = words, to title: String = "widgets", in shell: NiruxShellView) throws {
        try say(words, to: title, asked: "Anything else?", in: shell)
    }

    /// The numbers the merge card still asks about.
    @MainActor
    private func waiting(in shell: NiruxShellView) -> [String]? { shown(MergeVersion.kind, in: shell)?.card.lines.map(\.thing) }

    private static let start = "leadStartsMergeQueue@morning", skip = "leadStartsMergeQueueWithoutLocalReview@morning"

    // MARK: - What waits

    /// #12 has a task here that no local review read, #14 has nothing to warn of.
    @MainActor
    private func withTwoWaiting(_ body: (Trains, Date) throws -> Void) throws {
        try withTrains { trains in
            let now = Date(), end = try XCTUnwrap(MergeRule.morning(after: now))
            trains.shell.sideEffects.wallNow = { now }
            trains.client.update { Self.addReady([12: Self.a, 14: Self.b], branches: [12: "feat/login"], to: &$0.world) }
            _ = try ask("12,14", Self.train, in: trains.shell)
            try body(trains, end)
        }
    }

    /// The words give nothing, the click gives what is ticked, and what it covers goes without its own click.
    @MainActor
    func testTheClickLetsWhatWaitsGo() throws {
        try withTwoWaiting { trains, end in
            let shell = trains.shell, space = trains.board.projectID
            try type(in: shell)
            let card = try XCTUnwrap(shown(MergeRule.kind, in: shell)).card
            XCTAssertEqual(card.lines.map(\.id), [Self.start, Self.skip])
            XCTAssertEqual(card.lines.map(\.isTicked), [true, false])
            XCTAssertEqual(card.lines[1].warnings, ["Does nothing without “\(MergeRight.leadStartsQueue.title)”."])
            let until = MergeRule.time(end, from: shell.sideEffects.wallNow())
            XCTAssertEqual(card.question, "Merge without asking in “Board”, until \(until)?")
            XCTAssertTrue(card.text.hasPrefix("Until \(until), "), "a card of two lines doesn’t show its question")
            XCTAssertEqual(shell.askRequests.first?.prompt, card.question, "its row shows what they just called for")
            XCTAssertFalse(shell.requestsState.isInboxOpen, "the user may type on")
            shell.followAsks()
            XCTAssertEqual(shell.mergeRights(inSpace: space), [])
            XCTAssertEqual(waiting(in: shell), ["#12", "#14"])

            try click(.yes, in: shell)
            XCTAssertEqual(shell.givenRights?.given(inSpace: space), [.leadStartsQueue: end])
            XCTAssertEqual(notices(to: "widgets", in: shell).filter { $0.contains("full autonomy to merge in this space until \(MergeRule.time(end))") }.count, 1)
            trains.go(until: "#14 merged") {
                shell.followAsks()
                return trains.merged == [14] && !trains.queue.isRunning
            }
            XCTAssertEqual(trains.bySetting, [14: true])
            XCTAssertEqual(waiting(in: shell), ["#12"], "no local review read it: the user’s to judge")
            XCTAssertEqual(trains.trains, 1)

            shell.toast = nil
            try type(in: shell)
            XCTAssertNil(shown(MergeRule.kind, in: shell), "it is on for as long")
            XCTAssertEqual(shell.toast?.message.hasPrefix("Merging without asking is on already, until \(MergeRule.time(end)). "), true)
            shell.toast = nil
            try type(in: shell)
            XCTAssertNil(shell.toast, "said once a day")
        }
    }

    @MainActor
    func testBothRightsLetBothGo() throws {
        try withTwoWaiting { trains, end in
            let shell = trains.shell
            try type(in: shell)
            try click(.tick(line: Self.skip), .yes, in: shell)
            XCTAssertEqual(shell.givenRights?.given(inSpace: trains.board.projectID), [.leadStartsQueue: end, .leadSkipsLocalReview: end])
            trains.go(until: "both merged") {
                shell.followAsks()
                return trains.merged == [12, 14]
            }
            XCTAssertEqual(trains.trains, 1)
            XCTAssertNil(waiting(in: shell))
        }
    }

    /// The user's no, and a tick they took off, hold under the right.
    @MainActor
    func testWhatTheUserLeftOutStays() throws {
        try withTwoWaiting { trains, _ in
            let shell = trains.shell
            let line = try XCTUnwrap(shown(MergeVersion.kind, in: shell)?.card.lines.first { $0.thing == "#14" }).id
            try click(.tick(line: line), on: MergeVersion.kind, in: shell)
            try trains.refuse(12, head: Self.a)
            try type(in: shell)
            try click(.tick(line: Self.skip), .yes, in: shell)
            shell.followAsks()
            XCTAssertTrue(shell.pendingQueuePreflights.isEmpty, "nothing to queue")
            XCTAssertEqual(waiting(in: shell), ["#12", "#14"])

            try click(.tick(line: line), on: MergeVersion.kind, in: shell)
            trains.go(until: "#14 merged") {
                shell.followAsks()
                return trains.merged == [14]
            }
            XCTAssertEqual(waiting(in: shell), ["#12"])
        }
    }

    /// The Lead's own call doesn't get past that tick, nor does a quit, which forgets the card.
    @MainActor
    func testATickTakenOffHolds() throws {
        try withTwoWaiting { trains, _ in
            let space = trains.board.projectID
            try click(.tick(line: "14@\(Self.b)"), on: MergeVersion.kind, in: trains.shell)
            try relaunch(trains.shell) { shell, queue in
                waitUntil("the card is back") {
                    shell.followAsks()
                    return waiting(in: shell) != nil
                }
                shell.changeSpaceDefaults(spaceID: space) { $0.leadStartsMergeQueue = true }
                shell.followAsks()
                XCTAssertTrue(shell.pendingQueuePreflights.isEmpty)
                _ = try ask("14", Self.train, in: shell)
                XCTAssertFalse(queue.isRunning)
                XCTAssertEqual(shown(MergeVersion.kind, in: shell)?.card.lines.first { $0.thing == "#14" }?.isTicked, false)
            }
        }
    }

    /// It holds the card's very pull requests, of which #14 alone may go.
    @MainActor
    func testTheUsersOwnListStays() throws {
        try withTwoWaiting { trains, _ in
            for number in [12, 14] { trains.queue.addToSelection(number, repository: MQ.widgets) }
            XCTAssertFalse(trains.queue.nextList.isLeads)
            trains.allow()
            trains.shell.followAsks()
            waitUntil("nothing is read") { trains.shell.pendingQueuePreflights.isEmpty }
            XCTAssertFalse(trains.queue.isRunning)
            XCTAssertEqual(trains.queue.selection, [12, 14])
            XCTAssertEqual(waiting(in: trains.shell), ["#12", "#14"])
        }
    }

    /// GitHub still worked out whether #14 merges when its card opened.
    @MainActor
    func testWhatIsReadySinceGoes() throws {
        try withTrains { trains in
            let shell = trains.shell, ready = trains.client.world.pullRequests[14]
            trains.client.update { $0.world.pullRequests[14] = MQ.pullRequest(14, head: Self.b, mergeable: "UNKNOWN") }
            _ = try ask("14", Self.train, in: shell)
            trains.client.update { $0.world.pullRequests[14] = ready }
            trains.allow()
            trains.go(until: "#14 merged") {
                shell.followAsks()
                return trains.merged == [14]
            }
        }
    }

    /// Two at least make an express queue, whatever each is alone.
    @MainActor
    func testAnExpressCardGoes() throws {
        try withTrains { trains in
            _ = try ask("12,14", #","cadence":"express_disjoint""#, in: trains.shell)
            trains.shell.changeSpaceDefaults(spaceID: trains.board.projectID) {
                ($0.leadStartsMergeQueue, $0.leadStartsMergeQueueWithoutLocalReview) = (true, true)
            }
            trains.go(until: "both merged") {
                trains.shell.followAsks()
                return trains.merged == [12, 14]
            }
            XCTAssertEqual(trains.trains, 0)
        }
    }

    /// #14's train runs when the words come, and #12 waits.
    @MainActor
    private func withATrainOnTheWay(isStopped: Bool, _ body: (Trains) throws -> Void) throws {
        try withTrains { trains in
            let shell = trains.shell
            _ = try ask("14", Self.train, in: shell)
            try trains.toItsChecks { try click(.yes, on: MergeVersion.kind, in: shell) }
            if isStopped { trains.interrupt() }
            _ = try ask("12", Self.train, in: shell)
            try type(in: shell)
            try click(.yes, in: shell)
            shell.followAsks()
            waitUntil("GitHub read") { shell.pendingQueuePreflights.isEmpty }
            try body(trains)
            XCTAssertEqual(trains.trains, 1)
        }
    }

    @MainActor
    func testWhatWaitsRidesAfterTheTrainThatRuns() throws {
        try withATrainOnTheWay(isStopped: false) { trains in
            XCTAssertEqual(trains.queue.engine?.entries.map(\.number), [14, 12])
            XCTAssertNil(waiting(in: trains.shell))
        }
    }

    /// A new queue would take the place of a train left to resume: that one is the user's to judge.
    @MainActor
    func testWhatWaitsReplacesNoTrain() throws {
        try withATrainOnTheWay(isStopped: true) { trains in
            XCTAssertFalse(trains.queue.isRunning)
            XCTAssertEqual(waiting(in: trains.shell), ["#12"])
        }
    }

    /// Another Nirux's queue stopped on GitHub, before the user's click or since: a person looks first, as that click did.
    @MainActor
    private func withAStop(isKnown: Bool, _ body: (Trains) throws -> Void) throws {
        try withTrains { trains in
            let stop = {
                var engine = MergeQueue.Engine(settings: MQ.settings(), entries: [MQ.entry(16, head: Self.a)], startedBy: .lead)
                _ = engine.handle(.start, now: 0)
                var saved = MergeQueue.SavedQueue(engine: engine, leads: [16], dryRun: false, savedAt: Date().addingTimeInterval(isKnown ? -1 : 0))
                (saved.status, saved.stopReason) = (.stopped, .init(kind: .github, message: "why"))
                saved.save(to: try XCTUnwrap(trains.queue.files?.state))
            }
            _ = try ask("14", Self.train, in: trains.shell)
            try type(in: trains.shell)
            if isKnown { try stop() }
            try click(.yes, in: trains.shell)
            if !isKnown { try stop() }
            trains.shell.followAsks()
            XCTAssertEqual(trains.queue.saved?.needsAPerson, true)
            try body(trains)
        }
    }

    @MainActor
    func testAStopSinceTheClickWaitsForAPerson() throws {
        try withAStop(isKnown: false) { trains in
            waitUntil("what the click had read") { trains.shell.pendingQueuePreflights.isEmpty }
            trains.shell.followAsks()
            XCTAssertTrue(trains.shell.pendingQueuePreflights.isEmpty)
            XCTAssertEqual(waiting(in: trains.shell), ["#14"])
        }
    }

    @MainActor
    func testAClickAfterAStopGoesOn() throws {
        try withAStop(isKnown: true) { trains in
            trains.go(until: "#14 merged") {
                trains.shell.followAsks()
                return trains.merged == [14]
            }
        }
    }

    /// Without a Lead, the right is the tasks', and what one proposed leaves in the next train.
    @MainActor
    func testATasksProposalLeavesInTheNextTrain() throws {
        try withTasks(allowed: false, leadStarts: false) { shell, board, queue, _ in
            try XCTUnwrap(shell.workspaces.first { $0.title == "widgets" }).isLead = false
            _ = try queueOwn("login", shell: shell)
            passTaskQueues(shell, in: 0)
            XCTAssertEqual(waiting(in: shell), ["#12"])
            try type(to: "login", in: shell)
            XCTAssertEqual(shown(MergeRule.kind, in: shell)?.card.lines.map(\.id), ["tasksQueuePullRequests@morning"])
            try click(.yes, in: shell)
            XCTAssertEqual(shell.mergeRights(inSpace: board.projectID), [.tasksQueue])
            shell.followAsks()
            XCTAssertEqual(queue.taskAsks.map(\.stage), [.due])
            XCTAssertEqual(waiting(in: shell), ["#12"], "its card has it until the queue does")

            let line = try XCTUnwrap(shown(MergeVersion.kind, in: shell)?.card.lines.first).id
            try click(.tick(line: line), on: MergeVersion.kind, in: shell)
            passTaskQueues(shell, in: 10)
            XCTAssertFalse(queue.isRunning, "unticked while it waited for its train")
            shell.followAsks()
            XCTAssertEqual(queue.taskAsks.map(\.stage), [.proposed])
            try click(.tick(line: line), on: MergeVersion.kind, in: shell)
            shell.followAsks()
            passTaskQueues(shell, in: 10)
            XCTAssertEqual(queue.engine?.entries.map(\.number), [12])
            shell.followAsks()
            XCTAssertNil(waiting(in: shell))
        }
    }

    // MARK: - The card

    /// Typed again, by the same or to another agent, it is one card; Not Now gives nothing, and the words open it again.
    @MainActor
    func testTheWordsAlwaysOpenOneCard() throws {
        try withTrains { trains in
            let shell = trains.shell, space = trains.board.projectID
            try XCTUnwrap(shell.workspaces.first { $0.title == "widgets" }).isLead = true
            try BoardConfigSuggestionsTests.git(["config", "branch.feat/login.remote", "origin"], at: root + "/widgets")
            try type(in: shell)
            let first = try XCTUnwrap(shown(MergeRule.kind, in: shell)).request
            try type(in: shell)
            XCTAssertEqual(shown(MergeRule.kind, in: shell)?.request.id, first.id)
            try type("autonomie complète", to: "login", in: shell)
            XCTAssertEqual(shell.askRequests.map(\.taskTitle), ["login"])
            try click(.no, in: shell)
            XCTAssertEqual(shell.mergeRights(inSpace: space), [])
            XCTAssertEqual(notices(to: "login", in: shell).filter { $0.contains("it allowed nothing") }.count, 1)
            try type(in: shell)
            XCTAssertNotNil(shown(MergeRule.kind, in: shell), "a Not Now holds nothing off")

            // On since, it has nothing more to give.
            trains.allow()
            shell.followAsks()
            XCTAssertNil(shown(MergeRule.kind, in: shell))
        }
    }

    /// What is on since leaves the open card; one that can't be saved waits, without a word at each heartbeat.
    @MainActor
    func testTheOpenCardFollowsWhatIsOn() throws {
        try withTrains { trains in
            let shell = trains.shell, space = trains.board.projectID
            try XCTUnwrap(shell.workspaces.first { $0.title == "widgets" }).isLead = true
            try type(in: shell)
            shell.changeSpaceDefaults(spaceID: space) { $0.leadStartsMergeQueueWithoutLocalReview = true }
            let folder = try XCTUnwrap(AskStore(spaceID: space)).fileURL.deletingLastPathComponent().path
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
            shell.toast = nil
            shell.followAsks()
            XCTAssertNil(shell.toast)
            XCTAssertEqual(shown(MergeRule.kind, in: shell)?.card.lines.map(\.id), [Self.start, Self.skip])
            try type(in: shell)
            XCTAssertEqual(shell.toast?.message.hasPrefix("Nothing to allow here now: "), true, "no card to send them to")
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
            shell.followAsks()
            XCTAssertEqual(shown(MergeRule.kind, in: shell)?.card.lines.map(\.id), [Self.start])
        }
    }

    /// The words of a click are an agent's, and a space where nothing merges has nothing to allow.
    @MainActor
    func testWhereNothingOpens() throws {
        try withTrains { trains in
            let shell = trains.shell, space = trains.board.projectID, row = try XCTUnwrap(shell.workspaces.first { $0.title == "widgets" })
            let send = { (isClicked: Bool) in
                shell.noteUserMessage(.init(at: Date().timeIntervalSince1970, text: "full autonomy", isClicked: isClicked, question: nil), toAgent: "a", in: row)
            }
            send(true)
            XCTAssertEqual(shell.askRequests, [])
            shell.changeSpaceDefaults(spaceID: space) { $0.team = false }
            send(false)
            XCTAssertEqual(shell.askRequests, [])
            shell.changeSpaceDefaults(spaceID: space) { $0.team = nil }
            let store = try XCTUnwrap(BoardConfigStore(spaceID: space)), config = try XCTUnwrap(store.load().config)
            var withoutQueue = config
            withoutQueue.postMergeWorkflow = .unset
            _ = try store.save(withoutQueue).get()
            send(false)
            XCTAssertEqual(shell.askRequests, [], "no merge queue is set up")
            _ = try store.save(config).get()
            row.profileID = WorkspaceProfile.defaultID
            send(false)
            XCTAssertEqual(shell.askRequests, [], "General has none")
            XCTAssertNil(shell.toast?.message)
            row.profileID = space
            send(false)
            XCTAssertNotNil(shown(MergeRule.kind, in: shell))
            XCTAssertEqual(shell.toast?.message, "“Full autonomy” waits for your click, in “Waiting for you”", "the sidebar is folded")
        }
    }

    /// Asked again after a quit, until its own morning: a file can't give it a later one.
    @MainActor
    func testARelaunchKeepsTheCard() throws {
        try withTrains { trains in
            let space = trains.board.projectID, end = try XCTUnwrap(MergeRule.morning(after: Date()))
            try XCTUnwrap(trains.shell.workspaces.first { $0.title == "widgets" }).isLead = true
            try type(in: trains.shell)
            try relaunch(trains.shell) { shell, _ in
                shell.followAsks()
                XCTAssertEqual(shown(MergeRule.kind, in: shell)?.card.option, String(Int(end.timeIntervalSince1970)))
                try click(.yes, in: shell)
                XCTAssertEqual(shell.givenRights?.given(inSpace: space), [.leadStartsQueue: end])
            }
            trains.shell.changeSpaceDefaults(spaceID: space) { $0.leadStartsMergeQueue = nil }
            let far = MergeRule([.leadStartsQueue], until: end.addingTimeInterval(7 * 24 * 3600), by: .morning)
            trains.shell.asks.books[space] = nil
            trains.shell.openRule(far, by: .init(workspaceID: "w", agentUUID: "a"), inSpace: space)
            try relaunch(trains.shell) { shell, _ in
                shell.followAsks()
                XCTAssertNil(shown(MergeRule.kind, in: shell))
            }
        }
    }

    /// The Keychain refuses: neither right is given, and the card stays to try again.
    @MainActor
    func testARefusedClickGivesNeither() throws {
        try withTrains { trains in
            let shell = trains.shell, kept = shell.rightsStore, space = trains.board.projectID
            try XCTUnwrap(shell.workspaces.first { $0.title == "widgets" }).isLead = true
            try type(in: shell)
            shell.rightsStore = GivenRights.Store(read: kept.read, write: { _ in throw CocoaError(.fileWriteNoPermission) })
            try click(.tick(line: Self.skip), .yes, in: shell)
            XCTAssertEqual(shell.mergeRights(inSpace: space), [])
            XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: space).mergeRights, [])
            XCTAssertEqual(notices(to: "widgets", in: shell).filter { $0.contains("full autonomy") }, [])
            shell.rightsStore = kept
            try click(.yes, in: shell)
            XCTAssertEqual(shell.mergeRights(inSpace: space), [.leadStartsQueue, .leadSkipsLocalReview])
        }
    }

    /// Clicked after its end, before Nirux took it away.
    @MainActor
    func testAClickPastTheEndGivesNothing() throws {
        try withTrains { trains in
            let shell = trains.shell, end = try XCTUnwrap(MergeRule.morning(after: Date()))
            try type(in: shell)
            shell.sideEffects.wallNow = { end }
            try click(.yes, in: shell)
            XCTAssertEqual(shell.mergeRights(inSpace: trains.board.projectID), [])
            XCTAssertEqual(shell.toast?.message, "Nothing was allowed: this card ended")
        }
    }

    /// A right given for good stays so beside one given until the morning, and an Undo puts each back.
    @MainActor
    func testALongerRightStaysAsItIs() throws {
        try withTrains { trains in
            let shell = trains.shell, space = trains.board.projectID, row = try XCTUnwrap(shell.workspaces.first { $0.title == "widgets" })
            row.isLead = true
            shell.changeSpaceDefaults(spaceID: space) { $0.leadStartsMergeQueueWithoutLocalReview = true }
            try type(in: shell)
            XCTAssertEqual(shown(MergeRule.kind, in: shell)?.card.lines.map(\.id), [Self.start])
            try click(.yes, in: shell)
            let end = try XCTUnwrap(MergeRule.morning(after: Date()))
            XCTAssertEqual(shell.givenRights?.given(inSpace: space), [.leadStartsQueue: end, .leadSkipsLocalReview: .distantFuture])
            shell.updateSidebar()
            shell.undoSetupChange(try XCTUnwrap(shell.sidebar.lastInfos.first { $0.id == row.id }?.setupChange).id, workspaceID: row.id)
            XCTAssertEqual(shell.givenRights?.given(inSpace: space), [.leadSkipsLocalReview: .distantFuture])
        }
    }
}
