import AppKit
import NiruxCore
import XCTest
@testable import Nirux

/// What a yes to a merge leaves: its receipt and Undo, the card a typed one
/// answers, and the one card of a repository, tasks' pull requests on it.
extension MergeQueueBoardFlowTests {
    // MARK: - The receipt

    @MainActor
    private func receipts(of title: String = "widgets", in shell: NiruxShellView) -> [String] {
        let id = shell.workspaces.first { $0.title == title }?.id ?? ""
        return shell.mergeReceipts[id]?.map(\.line) ?? []
    }

    @MainActor
    private func undo(in shell: NiruxShellView, file: StaticString = #filePath, line: UInt = #line) throws {
        shell.takeBackMerges(try XCTUnwrap(shell.mergeReceipts.values.first?.first?.id, file: file, line: line))
    }

    /// #12's merge asked for while #14 waits its turn: only #14's yes is left to take back.
    @MainActor
    func testUndoTakesBackWhatGitHubWasntAskedYet() throws {
        try withReady { shell, board, queue, client in
            _ = try ask("12,14", in: shell)
            XCTAssertEqual(receipts(in: shell), [])
            try answer(.yes, in: shell)
            XCTAssertEqual(receipts(in: shell), ["You agreed to merge #12 and #14"], "from the click on")
            waitUntil("#12's merge asked for") { client.mutations.contains { if case .merge(12, _, _) = $0 { true } else { false } } }
            waitUntil("its yes used") { receipts(in: shell) == ["You agreed to merge #14"] }
            shell.updateSidebar()
            let row = try XCTUnwrap(shell.sidebar.lastInfos.first { $0.title == "widgets" })
            let offer = try XCTUnwrap(row.offers(now: Date()).first { $0.reason == "You agreed to merge #14" })
            shell.sidebar.perform(try XCTUnwrap(offer.choices.first?.action), inWorkspace: row.id)
            XCTAssertEqual(receipts(in: shell), [])
            waitUntil("#14 left out") { queue.engine?.entries.first { $0.number == 14 }?.isTakenBack == true }
            XCTAssertTrue(queue.isRunning, "#12 goes on")
            XCTAssertEqual(clicks(in: board).map(\.word), [.yes, .no])
            XCTAssertEqual(clicks(in: board).last?.asked.map(\.pullRequest.number), [14])
            XCTAssertTrue(try news(in: shell).hasPrefix("[Nirux Mission] The user took back their yes to merge #14 at bbbbbbb of acme/widgets"))
            queue.stop()
            waitUntil("the queue stopped") { !queue.isRunning }
            queue.clearSelection()
            let again = try callQueueTool(#"{"prs":[14]}"#, shell: shell)
            XCTAssertTrue(again.text.hasPrefix("The user said no to #14 at bbbbbbb ("), again.text)
        }
    }

    /// While the click still reads GitHub, nothing starts; the Lead hears once.
    @MainActor
    func testUndoOfAClickBeingRead() throws {
        try withReady { shell, _, queue, client in
            _ = try ask("14", in: shell)
            try answer(.yes, in: shell)
            XCTAssertFalse(shell.pendingQueuePreflights.isEmpty)
            try undo(in: shell)
            XCTAssertTrue(try news(in: shell).contains("took back their yes"))
            XCTAssertEqual(notices(to: "widgets", in: shell).count, 1)
            XCTAssertNil(queue.engine)
            XCTAssertTrue(client.mutations.isEmpty)
        }
    }

    /// GitHub refused the merge: the yes stands again, and so does its Undo.
    @MainActor
    func testUndoOfAYesThatARefusalGaveBack() throws {
        let world = MergeQueueFlowTests.GitHubWorld(pullRequests: [14: Self.b], mergeRefusal: "gh: Resource not accessible (HTTP 403)\n")
        try withBoard(world: world, isDryRun: false) { shell, board in
            let queue = shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets)
            _ = try ask("14", in: shell)
            try answer(.yes, in: shell)
            waitUntil("GitHub's refusal") { queue.engine != nil && !queue.isRunning }
            XCTAssertEqual(receipts(in: shell), ["You agreed to merge #14"])
            try undo(in: shell)
            XCTAssertEqual(receipts(in: shell), [])
            XCTAssertEqual(queue.selection, [])
            XCTAssertTrue(try callQueueTool(#"{"prs":[14]}"#, shell: shell).text.hasPrefix("The user said no to #14 at bbbbbbb ("))
            XCTAssertEqual(shell.askRequests, [])
        }
    }

    /// Read by its task as merged elsewhere: nothing is left to take back.
    @MainActor
    func testTheReceiptGoesOnceItsPullRequestIsMergedElsewhere() throws {
        try withReady { shell, _, _, _ in
            try say("yes", to: "widgets", asked: "Shall I merge #14?", onceRead: ["login": (14, Self.b)], in: shell)
            XCTAssertEqual(receipts(in: shell), ["You agreed to merge #14"])
            try read("login", 14, head: Self.b, state: .merged, at: Date().timeIntervalSince1970 + 1, in: shell)
            shell.followMergeYeses()
            XCTAssertEqual(receipts(in: shell), [])
        }
    }

    /// A push ends a yes nothing used, as the card for the new head comes.
    @MainActor
    func testTheReceiptGoesOnceItsPullRequestIsPushedTo() throws {
        try withReady { shell, _, _, _ in
            try say("yes", to: "widgets", asked: "Shall I merge #14?", onceRead: ["login": (14, Self.b)], in: shell)
            shell.followMergeYeses()
            XCTAssertEqual(receipts(in: shell), ["You agreed to merge #14"])
            try read("login", 14, head: MQ.sha("c"), at: Date().timeIntervalSince1970 + 1, in: shell)
            shell.followMergeYeses()
            XCTAssertEqual(receipts(in: shell), [])
        }
    }

    /// A relaunch finds its train left to resume: the Undo is in its file, and a Resume lands the rest.
    @MainActor
    func testUndoOfAYesWhoseTrainWaitsToBeResumed() throws {
        try withReady { shell, board, queue, _ in
            let settings = try XCTUnwrap(board.sections.first.flatMap { board.loaded(for: $0)?.queueSettings })
            let entries = [MQ.entry(12, head: Self.a), MQ.entry(14, head: Self.b)]
            var paused = MergeQueue.SavedQueue(engine: MergeQueue.Engine(settings: settings, entries: entries, cadence: .train), dryRun: false,
                                               savedAt: Date())
            let reason = MergeQueue.StopReason(kind: .checksUnfinished, message: "Train #900 waits.")
            paused.status = .stopped
            paused.stopReason = reason
            for index in paused.entries.indices { paused.entries[index].step = .stopped(reason) }
            paused.train = MergeQueue.Train(
                branch: "nirux-train/paused", base: MQ.sha("0"), head: MQ.sha("9"),
                parts: [.init(number: 12, commit: MQ.sha("8")), .init(number: 14, commit: MQ.sha("9"))], number: 900,
                commits: [MQ.sha("8"), MQ.sha("9"), Self.a, Self.b], step: .waitingForChecks
            )
            MergeQueueController.waitForFiles()
            let file = try XCTUnwrap(queue.files?.state)
            paused.save(to: file)
            queue.reloadSaved()
            queue.proposeSelection([12, 14], repository: MQ.widgets)

            try say("no", to: "widgets", asked: "Shall I merge #14?", onceRead: ["login": (14, Self.b)], in: shell)
            MergeQueueController.waitForFiles()
            let left = try XCTUnwrap(MergeQueue.SavedQueue.load(from: file))
            XCTAssertEqual(left.riding, [12])
            XCTAssertEqual(queue.selection, [12])
            XCTAssertEqual(queue.resumableTrain?.number, 900)
            let rest = try callQueueTool(#"{"prs":[12],"cadence":"train"}"#, shell: shell).text
            XCTAssertTrue(rest.contains("train #900 waits to be resumed with #12: "), rest)
        }
    }

    // MARK: - A typed answer

    /// The task of `title` read its pull request on GitHub.
    @MainActor
    private func read(
        _ title: String, _ number: Int, head: String, state: GitHub.PullRequestState = .open, at time: TimeInterval, in shell: NiruxShellView
    ) throws {
        let task = try XCTUnwrap(shell.workspaces.first { $0.title == title })
        shell.refreshGitContextNow(for: task)
        waitUntil("its branch") { task.gitContext?.branch != nil }
        _ = task.applyPullRequestInfo(PRInfo(
            number: number, state: state, isDraft: false, ciStatus: nil, checks: [], reviewDecision: nil, mergeable: nil,
            url: "https://github.com/acme/widgets/pull/\(number)", additions: nil, deletions: nil, changedFiles: nil, headRefOid: head
        ), for: try XCTUnwrap(task.gitContext), readStartedAt: time)
    }

    /// The user types `words` to the agent of `title`, whose turn ended on
    /// `question` after each task read its own pull request.
    @MainActor
    func say(
        _ words: String, to title: String, asked question: String, onceRead heads: [String: (number: Int, head: String)] = [:],
        in shell: NiruxShellView
    ) throws {
        let now = Date().timeIntervalSince1970
        for (task, version) in heads { try read(task, version.number, head: version.head, at: now - 60, in: shell) }
        let workspace = try XCTUnwrap(shell.workspaces.first { $0.title == title })
        try BoardConfigSuggestionsTests.git(["config", "branch.main.remote", "origin"], at: workspace.cwd)
        shell.refreshGitContextNow(for: workspace)
        waitUntil("its repository") { workspace.gitContext?.upstreamRepository != nil }
        let pty = try XCTUnwrap(workspace.columns.first?.pty)
        try XCTUnwrap(pty.onUserMessage)(PtySession.UserMessage(
            at: Date().timeIntervalSince1970, text: words, question: .init(text: question, since: now, isYesNo: true)
        ))
    }

    /// It merges what the question named; the card goes on about the rest, and
    /// the agent's own call finds it under way.
    @MainActor
    func testATypedYesAnswersTheCard() throws {
        try withReady { shell, board, queue, _ in
            _ = try ask("12,14", in: shell)
            shell.workspaces.first { $0.title == "widgets" }?.isLead = true
            try say("yes", to: "widgets", asked: "Shall I merge #14?", onceRead: ["login": (14, Self.b)], in: shell)
            let called = try callQueueTool(#"{"prs":[14]}"#, shell: shell)
            XCTAssertFalse(called.isError)
            XCTAssertTrue(called.text.hasPrefix("The user agreed to merge #14 of acme/widgets, and it is under way"), called.text)
            // Said again, as a click on the card just before would be.
            try say("yes", to: "widgets", asked: "Shall I merge #14?", in: shell)
            waitUntil("the queue") { queue.engine != nil }
            XCTAssertEqual(queue.engine?.entries.map(\.number), [14])
            XCTAssertEqual(queue.engine?.startedBy, .user)
            XCTAssertEqual(try card(in: shell).lines.map(\.title), ["#12 Change 12"])
            XCTAssertEqual(receipts(in: shell), ["You agreed to merge #14"])
            XCTAssertEqual(clicks(in: board).filter { $0.isOnCard == true }.count, 0, "their words are the yes, noted once")
            XCTAssertTrue(try callQueueTool(#"{"prs":[14]}"#, shell: shell).text.contains("it is under way"))
        }
    }

    /// Words Nirux doesn't recognise, a card that shows another head, or one
    /// that warns: the card stays, and nothing merges.
    @MainActor
    func testADoubtfulYesLeavesTheCard() throws {
        try withReady { shell, _, queue, client in
            _ = try ask("14", in: shell)
            let before = try card(in: shell)
            try say("yes but fix the title", to: "widgets", asked: "Shall I merge #14?", onceRead: ["login": (14, Self.b)], in: shell)
            XCTAssertEqual(try card(in: shell), before)
            try read("login", 14, head: MQ.sha("c"), at: Date().timeIntervalSince1970 - 30, in: shell)
            try say("yes", to: "widgets", asked: "Shall I merge #14?", in: shell)
            XCTAssertEqual(try card(in: shell), before, "pushed to since the card")

            client.update { $0.checks[Self.b] = MQ.checks(MQ.checkRun(id: 14, conclusion: "SKIPPED")) }
            _ = try ask("14", #","ask_again":true"#, in: shell)
            let warning = try card(in: shell)
            XCTAssertFalse(warning.lines[0].warnings.isEmpty)
            try say("yes", to: "widgets", asked: "Shall I merge #14?", onceRead: ["login": (14, Self.b)], in: shell)
            XCTAssertEqual(try card(in: shell), warning, "the question said nothing of it")
            XCTAssertEqual(receipts(in: shell), [])
            XCTAssertNil(queue.engine)
        }
    }

    /// No card shows: the yes stands for the agent's call, until "don't merge".
    @MainActor
    func testATypedYesStandsForTheAgentsCall() throws {
        try withReady { shell, _, queue, _ in
            shell.workspaces.first { $0.title == "widgets" }?.isLead = true
            let asked = "Shall I merge #14?"
            try say("yes", to: "widgets", asked: asked, onceRead: ["login": (14, Self.b)], in: shell)
            XCTAssertEqual(receipts(in: shell), ["You agreed to merge #14"])
            try say("don't merge", to: "widgets", asked: "Anything else?", in: shell)
            XCTAssertEqual(receipts(in: shell), [])
            XCTAssertTrue(try callQueueTool(#"{"prs":[14]}"#, shell: shell).text.hasPrefix("The user said no to #14 at bbbbbbb ("))
            _ = try ask("14", #","ask_again":true"#, in: shell)

            try say("no", to: "widgets", asked: asked, in: shell)
            XCTAssertEqual(shell.askRequests, [], "as Not Now")
            XCTAssertEqual(notices(to: "widgets", in: shell), [], "the Lead heard it itself")
            XCTAssertTrue(try callQueueTool(#"{"prs":[14]}"#, shell: shell).text.hasPrefix("The user said no to #14 at bbbbbbb ("))

            try say("yes", to: "widgets", asked: asked, in: shell)
            let called = try callQueueTool(#"{"prs":[14]}"#, shell: shell)
            XCTAssertTrue(called.text.hasPrefix("The user agreed to these versions already: acme/widgets’s merge queue has #14 at bbbbbbb."), called.text)
            XCTAssertEqual(queue.engine?.entries.map(\.number), [14])
        }
    }

    /// A no typed once the queue has it is its Undo.
    @MainActor
    func testATypedNoTakesItOutOfTheTrain() throws {
        try withRunningTrain { shell, board, queue, _ in
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = nil }
            _ = try ask("12", #","cadence":"train""#, in: shell)
            try answer(.yes, in: shell)
            waitUntil("added") { queue.engine?.entries.map(\.number) == [14, 12] }
            try say("no", to: "widgets", asked: "Shall I merge #12?", onceRead: ["login": (12, Self.a)], in: shell)
            waitUntil("#12 left out") { queue.engine?.entries.first { $0.number == 12 }?.isTakenBack == true }
            XCTAssertEqual(receipts(in: shell), [])
        }
    }

    /// The Lead's card about one no open task has: the no is to what it shows.
    @MainActor
    func testATypedNoAnswersTheCardOfAClosedTask() throws {
        try withReady { shell, _, _, _ in
            _ = try ask("12,14", in: shell)
            try say("no", to: "widgets", asked: "Shall I merge #14?", in: shell)
            XCTAssertEqual(try card(in: shell).lines.map(\.thing), ["#12"])
            XCTAssertTrue(try callQueueTool(#"{"prs":[14]}"#, shell: shell).text.hasPrefix("The user said no to #14 at bbbbbbb ("))
        }
    }

    /// Their own list keeps what they never agreed to; an Undo takes its own out.
    @MainActor
    func testATypedNoLeavesTheUsersList() throws {
        try withReady { shell, _, queue, _ in
            for number in [12, 14] { queue.addToSelection(number, repository: MQ.widgets) }
            try say("no", to: "widgets", asked: "Shall I merge #14?", onceRead: ["login": (14, Self.b)], in: shell)
            XCTAssertEqual(queue.selection, [12, 14])
            try say("yes", to: "widgets", asked: "Shall I merge #14?", in: shell)
            try undo(in: shell)
            XCTAssertEqual(queue.selection, [12])
        }
    }

    /// It is out of reach here: the toast says where.
    @MainActor
    func testATypedNoSaysThatAnotherNiruxMergesIt() throws {
        try withReady { shell, _, queue, _ in
            guard shell.mergeQueueLockFolder.path.hasPrefix(root + "/") else { return XCTFail("the Mac's own locks") }
            let lock = try XCTUnwrap(MergeQueueLock.acquire(repository: MQ.widgets, folder: shell.mergeQueueLockFolder))
            defer { lock.release() }
            var engine = MergeQueue.Engine(settings: MQ.settings(), entries: [MQ.entry(14, head: Self.b)], cadence: .train)
            _ = engine.handle(.start, now: 0)
            MergeQueueController.waitForFiles()
            MergeQueue.SavedQueue(engine: engine, dryRun: false, savedAt: Date()).save(to: try XCTUnwrap(queue.files?.state))
            try say("no", to: "widgets", asked: "Shall I merge #14?", onceRead: ["login": (14, Self.b)], in: shell)
            XCTAssertEqual(shell.toast?.message, "Another Nirux merges #14: press Stop there")
        }
    }

    /// A queue that takes the new head goes on without that yes: its row says nothing.
    func testAYesEndsOnceAQueueHasAnotherHead() {
        let agreed = MergeVersion(number: 14, head: Self.b), key = MergeQueueKey(projectID: "space", repository: MQ.widgets)
        var yeses = MergeYeses()
        yeses.note([agreed], on: nil, by: nil, answer: "a", at: 1, as: .standing, in: key)
        yeses.lend([agreed], to: key)
        XCTAssertEqual(yeses[key][14]?.stage, .lent)
        yeses.lend([MergeVersion(number: 14, head: MQ.sha("c"))], to: key)
        XCTAssertNil(yeses[key][14])
    }

    /// Said again in words after a click: what its card warned of is agreed to still.
    func testAYesSaidAgainStillCoversWhatItsCardShowed() throws {
        let version = MergeVersion(number: 14, head: Self.b), key = MergeQueueKey(projectID: "space", repository: MQ.widgets)
        let lead = Ask.Asker(workspaceID: "lead", agentUUID: "a"), task = Ask.Asker(workspaceID: "task", agentUUID: "b")
        let line = AskCard.Line(id: version.line, thing: "#14", title: "#14", warnings: ["No code review yet."])
        let card = AskCard(subject: NiruxShellView.mergeSubject(MQ.widgets), verb: "", question: "", text: "", terms: ["main"], lines: [line], yes: "Merge")
        var yeses = MergeYeses()
        yeses.note([version], on: card, by: lead, answer: "clicked", at: 1, as: .standing, in: key)
        yeses.note([version], on: nil, by: task, answer: "typed", at: 2, as: .standing, in: key)
        XCTAssertTrue(yeses.covers(card, in: key))
        XCTAssertEqual(yeses[key][14]?.asker, task)
        XCTAssertEqual(yeses[key][14]?.cardAsker, lead, "it hears an Undo too")
    }

    // MARK: - What tasks propose

    /// The card is the first task's; the second joins it, then the Lead: what
    /// the user unticked stays so, one yes makes one train, and each agent
    /// hears about its own.
    @MainActor
    func testTasksProposalsShareTheRepositorysCard() throws {
        try withTasks(allowed: false, leadStarts: false) { shell, _, queue, client in
            let proposed = try queueOwn("login", shell: shell)
            XCTAssertTrue(proposed.text.contains("Nirux asks them on a card"), proposed.text)
            XCTAssertEqual(shell.askRequests, [])
            passTaskQueues(shell, in: 0)
            var shown = try card(in: shell)
            XCTAssertEqual(shown.lines.map(\.thing), ["#12"])
            try answer(.tick(line: shown.lines[0].id), in: shell)

            _ = try queueOwn("api", shell: shell)
            passTaskQueues(shell, in: 0)
            shown = try card(in: shell)
            XCTAssertEqual(shown.lines.map(\.isTicked), [false, true])
            XCTAssertTrue(shown.lines[1].detail.hasSuffix(" · from “api”"), shown.lines[1].detail)
            XCTAssertEqual(shown.text, "Into main of acme/widgets, in one train, then nightly.yml.")

            let joined = try ask("14", #","cadence":"train""#, in: shell)
            XCTAssertTrue(joined.contains("Tasks proposed #12: one yes, one train."), joined)
            shown = try card(in: shell)
            XCTAssertEqual(Set(shown.lines.filter(\.isTicked).map(\.thing)), ["#14"], "\(shown.lines)")
            XCTAssertEqual(shown.lines.count, 2)

            try answer(.yes, in: shell)
            waitUntil("the train") { queue.engine != nil }
            XCTAssertEqual(queue.engine?.entries.map(\.number), [14])
            XCTAssertEqual(queue.engine?.cadence, .train)
            XCTAssertEqual(notices(to: "login", in: shell).filter { $0.contains("said no to merging #12") }.count, 1)
            XCTAssertEqual(notices(to: "api", in: shell), [], "its train goes on")
            XCTAssertEqual(queue.taskAsks.map(\.number), [14])
            XCTAssertTrue(try queueOwn("login", shell: shell).text.hasPrefix("The user said no to merging #12"))

            _ = try push("login", number: 12, in: shell, to: client)
            _ = try queueOwn("login", shell: shell)
            passTaskQueues(shell, in: 0)
            XCTAssertEqual(try card(in: shell).lines.map(\.thing), ["#12"], "a new head may be asked")
        }
    }

    /// Conflicting, then ready: asked about once it can go. Its task closed, the card goes.
    @MainActor
    func testAProposalIsAskedAboutOnceItCanGo() throws {
        try withTasks(allowed: false, leadStarts: false) { shell, _, queue, client in
            _ = try queueOwn("login", shell: shell)
            let head = try XCTUnwrap(queue.taskAsks.first?.head)
            client.update { $0.checks[head] = MQ.checks(MQ.checkRun(id: 12, conclusion: "FAILURE")) }
            passTaskQueues(shell, in: 0)
            XCTAssertEqual(shell.askRequests, [])
            client.update { $0.checks[head] = MQ.checks(MQ.checkRun(id: 12)) }
            passTaskQueues(shell, in: 1)
            XCTAssertEqual(shell.askRequests, [], "GitHub isn't read at each refresh")
            passTaskQueues(shell, in: 6)
            XCTAssertEqual(try card(in: shell).lines.map(\.thing), ["#12"])

            let task = try XCTUnwrap(shell.workspaces.first { $0.title == "login" })
            task.isInactive = true
            passTaskQueues(shell, in: 7)
            XCTAssertEqual(shell.askRequests, [])
        }
    }

    /// Typed to its own agent before the card shows: the queue starts without one.
    @MainActor
    func testATypedYesToAProposalStartsItsTrain() throws {
        try withTasks(allowed: false, leadStarts: false) { shell, _, queue, client in
            _ = try queueOwn("login", shell: shell)
            let head = try XCTUnwrap(queue.taskAsks.first?.head)
            try say("yes", to: "login", asked: "Shall I merge #12?", onceRead: ["login": (12, head)], in: shell)
            XCTAssertEqual(receipts(of: "login", in: shell), ["You agreed to merge #12"])
            XCTAssertTrue(try queueOwn("login", shell: shell).text.contains("The user agreed to merge it already"))
            passTaskQueues(shell, in: 0)
            XCTAssertEqual(shell.askRequests, [])
            XCTAssertEqual(queue.engine?.entries.map(\.number), [12])
            XCTAssertEqual(queue.engine?.startedBy, .user)

            try undo(in: shell)
            waitUntil("nothing left to merge") { !queue.isRunning }
            XCTAssertEqual(notices(to: "login", in: shell).filter { $0.contains("took back their yes") }.count, 1)
            XCTAssertEqual(notices(to: "login", in: shell).count, 1, "\(notices(to: "login", in: shell))")
            passTaskQueues(shell, in: 6)
            XCTAssertEqual(shell.askRequests, [])
        }
    }

    /// Asked again at another head, the old yes's Undo says nothing of it.
    @MainActor
    func testAnUndoLeavesWhatWasProposedSince() throws {
        try withTasks(allowed: false, leadStarts: false) { shell, _, queue, client in
            _ = try queueOwn("login", shell: shell)
            let head = try XCTUnwrap(queue.taskAsks.first?.head)
            try say("yes", to: "login", asked: "Shall I merge #12?", onceRead: ["login": (12, head)], in: shell)
            let pushed = try push("login", number: 12, in: shell, to: client)
            _ = try queueOwn("login", shell: shell)
            try undo(in: shell)
            XCTAssertEqual(queue.taskAsks.map(\.head), [pushed])
            passTaskQueues(shell, in: 6)
            XCTAssertEqual(try card(in: shell).lines.map(\.id), ["12@\(pushed)"])
        }
    }

    /// Not Now on a card that still shows the old head says nothing of the new one.
    @MainActor
    func testANoToTheOldHeadLeavesWhatWasProposedSince() throws {
        try withTasks(allowed: false, leadStarts: false) { shell, _, queue, client in
            _ = try queueOwn("login", shell: shell)
            passTaskQueues(shell, in: 0)
            let pushed = try push("login", number: 12, in: shell, to: client)
            _ = try queueOwn("login", shell: shell)
            try answer(.no, in: shell)
            XCTAssertEqual(queue.taskAsks.map(\.head), [pushed])
            passTaskQueues(shell, in: 6)
            XCTAssertEqual(try card(in: shell).lines.map(\.id), ["12@\(pushed)"])
        }
    }

    /// One of the card's tasks is closed: the Lead hears that nobody is asked about it any more.
    @MainActor
    func testTheLeadHearsWhatAClosedTaskLeaves() throws {
        try withTasks(allowed: false, leadStarts: false) { shell, _, _, _ in
            _ = try queueOwn("login", shell: shell)
            _ = try queueOwn("api", shell: shell)
            passTaskQueues(shell, in: 0)
            try XCTUnwrap(shell.workspaces.first { $0.title == "login" }).isInactive = true
            passTaskQueues(shell, in: 1)
            XCTAssertEqual(try card(in: shell).lines.map(\.thing), ["#14"])
            XCTAssertEqual(notices(to: "widgets", in: shell).filter { $0.contains("The task that asked to merge #12") }.count, 1)
        }
    }

    /// The Lead was told that the user is asked: it hears that no card does it any more, once.
    @MainActor
    func testTheLeadHearsThatNoCardAsksAboutAProposal() throws {
        try withTasks(allowed: false, leadStarts: false) { shell, board, queue, _ in
            _ = try queueOwn("login", shell: shell)
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = true }
            for minutes in [0.0, 6] { passTaskQueues(shell, in: minutes) }
            XCTAssertEqual(shell.askRequests, [])
            XCTAssertEqual(notices(to: "widgets", in: shell).filter { $0.contains("No card asks the user about #12") }.count, 1)
            XCTAssertEqual(queue.taskAsks.map(\.stage), [.proposed])
        }
    }

    /// Written in the file, the Lead's right isn't one: the question stays the user's.
    @MainActor
    func testARightNobodyGaveStopsNoCard() throws {
        try withTasks(allowed: false, leadStarts: false) { shell, board, _, _ in
            let store = try XCTUnwrap(SpaceDefaultsStore(spaceID: board.projectID))
            var forged = store.load().defaults
            forged.leadStartsMergeQueue = true
            _ = try store.save(forged).get()
            let proposed = try queueOwn("login", shell: shell)
            XCTAssertTrue(proposed.text.contains("Nirux asks them on a card"), proposed.text)
            passTaskQueues(shell, in: 0)
            XCTAssertEqual(try card(in: shell).lines.map(\.thing), ["#12"])
        }
    }

    /// What a stop left is asked about again, unless the user stopped it.
    @MainActor
    private func stopTrain(byUser isUsers: Bool, _ body: (NiruxShellView, MergeQueueController) throws -> Void) throws {
        try withTasks(allowed: false, leadStarts: false) { shell, board, queue, client in
            _ = try queueOwn("login", shell: shell)
            passTaskQueues(shell, in: 0)
            if !isUsers { client.update { $0.unscriptedComposition = .failed("git broke") } }
            try answer(.yes, in: shell)
            waitUntil("the train") { queue.engine != nil }
            if isUsers { shell.stopMergeQueue(board: board, section: nil) }
            waitUntil("it stopped") { !queue.isRunning }
            XCTAssertEqual(queue.taskAsks.map(\.stage), [.due])
            passTaskQueues(shell, in: 6)
            try body(shell, queue)
        }
    }

    @MainActor
    func testAProposalWhoseQueueStoppedIsAskedAboutAgain() throws {
        try stopTrain(byUser: false) { shell, _ in XCTAssertEqual(try card(in: shell).lines.map(\.thing), ["#12"]) }
    }

    /// As after a merge GitHub refused: the next Start is a person's, or the Lead's call.
    @MainActor
    func testAYesThatStandsAfterAStopStartsNothingByItself() throws {
        try withTasks(allowed: false, leadStarts: false) { shell, _, queue, _ in
            _ = try queueOwn("login", shell: shell)
            let head = try XCTUnwrap(queue.taskAsks.first?.head)
            try say("yes", to: "login", asked: "Shall I merge #12?", onceRead: ["login": (12, head)], in: shell)
            queue.queueTaskAsks([12], by: .user)
            for minutes in [0.0, 6] { passTaskQueues(shell, in: minutes) }
            XCTAssertEqual(queue.taskAsks.map(\.stage), [.due])
            XCTAssertNil(queue.engine)
            XCTAssertEqual(shell.askRequests, [])
        }
    }

    @MainActor
    func testAStopAsksNothing() throws {
        try stopTrain(byUser: true) { shell, _ in XCTAssertEqual(shell.askRequests, []) }
    }

    /// While the click's preflight reads GitHub: neither its merge nor its card comes back.
    @MainActor
    func testTheBoardsListReachesAClickBeingRead() throws {
        try withReady { shell, board, queue, _ in
            queue.addToSelection(14, repository: MQ.widgets)
            _ = try ask("14", in: shell)
            try answer(.yes, in: shell)
            XCTAssertFalse(shell.pendingQueuePreflights.isEmpty)
            shell.removeFromMergeQueue(14, board: board, section: nil)
            XCTAssertTrue(try news(in: shell).contains("The user took #14 at bbbbbbb of acme/widgets out of the merge queue’s list"))
            XCTAssertEqual(notices(to: "widgets", in: shell).count, 1)
            XCTAssertNil(queue.engine)
            XCTAssertEqual(shell.askRequests, [])
        }
    }

    /// Clicked behind the sheet, the yes stands; the sheet's Start is the Lead's queue all the same.
    @MainActor
    func testTheSheetStartsWhatACardsYesStandsFor() throws {
        try withReady { shell, board, queue, _ in
            _ = try ask("12", in: shell)
            queue.addToSelection(12, repository: MQ.widgets)
            shell.requestMergeQueueStart(board: board, section: nil)
            let sheet = try XCTUnwrap(shell.mergeQueueConfirmation)
            waitUntil("the sheet read GitHub") { sheet.startButton?.isEnabled == true }
            try answer(.yes, in: shell)
            XCTAssertTrue(try news(in: shell).contains("nothing merged: A merge queue’s sheet is open."))
            try click(try XCTUnwrap(sheet.startButton))
            XCTAssertTrue(queue.isRunning)
            XCTAssertEqual(shell.leadQueueProposals.values.first, [12], "the Lead hears of its end")
            XCTAssertEqual(receipts(in: shell), ["You agreed to merge #12"])
        }
    }

    /// Taken out of the list on the Board: off the card too.
    @MainActor
    func testTheBoardsListReachesTheCard() throws {
        try withTasks(allowed: false, leadStarts: false) { shell, board, _, _ in
            _ = try queueOwn("login", shell: shell)
            _ = try queueOwn("api", shell: shell)
            passTaskQueues(shell, in: 0)
            XCTAssertEqual(try card(in: shell).lines.count, 2)
            shell.removeFromMergeQueue(12, board: board, section: nil)
            XCTAssertEqual(try card(in: shell).lines.map(\.thing), ["#14"])
            shell.removeFromMergeQueue(14, board: board, section: nil)
            XCTAssertEqual(shell.askRequests, [])
            passTaskQueues(shell, in: 6)
            XCTAssertEqual(shell.askRequests, [])
        }
    }
}
