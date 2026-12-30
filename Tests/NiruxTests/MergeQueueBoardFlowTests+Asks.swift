import AppKit
import NiruxCore
import XCTest
@testable import Nirux

/// queue_merge where the space keeps the Start for the user: a card, whose
/// click starts the real queue on a scripted GitHub (`withBoard`).
extension MergeQueueBoardFlowTests {
    /// #12 and #14 ready to merge, in a build that merges.
    @MainActor
    private func withReady(
        _ body: (NiruxShellView, ProjectBoardController, MergeQueueController, FakeQueueClient) throws -> Void
    ) throws {
        let client = FakeQueueClient()
        client.update { Self.addReady([12: Self.a, 14: Self.b], to: &$0) }
        try withBoard(queueClient: client) { shell, board in
            try body(shell, board, shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets), client)
        }
    }

    @MainActor
    private func ask(_ numbers: String, _ more: String = "", in shell: NiruxShellView) throws -> String {
        let asked = try callQueueTool(#"{"prs":[\#(numbers)]\#(more)}"#, shell: shell)
        XCTAssertFalse(asked.isError, asked.text)
        XCTAssertNil(shell.mergeQueueConfirmation)
        return asked.text
    }

    @MainActor
    private func card(in shell: NiruxShellView, file: StaticString = #filePath, line: UInt = #line) throws -> AskCard {
        XCTAssertEqual(shell.askRequests.count, 1, file: file, line: line)
        let kind = try XCTUnwrap(shell.askRequests.first?.kind, file: file, line: line)
        guard case .ask(_, let card) = kind else { throw CocoaError(.featureUnsupported) }
        return card
    }

    @MainActor
    private func answer(_ answer: AskAnswer, in shell: NiruxShellView) throws {
        shell.answerRequest(try XCTUnwrap(shell.askRequests.first), .ask(answer), button: NSView())
    }

    /// The last line the Lead gets, once `isOver`.
    @MainActor
    private func news(in shell: NiruxShellView, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        waitUntil("the queue read", file: file, line: line) { shell.pendingQueuePreflights.isEmpty }
        shell.followAsks()
        return try XCTUnwrap(notices(to: "widgets", in: shell).last, file: file, line: line)
    }

    @MainActor
    private func clicks(in board: ProjectBoardController) -> [Agreement.Note] {
        AgreementLog.shared.lines.load(spaceID: board.projectID).compactMap { if case .note(let note) = $0 { note } else { nil } }
    }

    /// This run's memory gone, the space's files as they are.
    @MainActor
    private func forgetRun(_ shell: NiruxShellView) {
        shell.asks.books = [:]
        shell.asks.news = [:]
        shell.asks.toldWaiting = []
        shell.mergeAsks = MergeAsks()
        shell.pendingLeadNotices = []
    }

    @MainActor
    func testTheClickMergesWhatIsTicked() throws {
        try withReady { shell, board, queue, client in
            client.update { $0.checks[Self.a] = MQ.checks(MQ.checkRun(id: 12, conclusion: "SKIPPED")) }
            let asked = try ask("12,14", in: shell)
            XCTAssertTrue(asked.hasPrefix("The user is asked, on a card in Nirux, to merge #12 at aaaaaaa, #14 at bbbbbbb of acme/widgets. End your turn now"),
                          asked)
            XCTAssertNil(queue.engine)
            XCTAssertEqual(queue.selection, [], "the Board's list isn't an ask's")
            let card = try card(in: shell)
            XCTAssertEqual(card.question, "Merge 2 pull requests?")
            XCTAssertEqual(card.text, "Into main of acme/widgets, one after the other, then nightly.yml after each.")
            XCTAssertEqual(card.lines.map(\.title), ["#12 Change 12", "#14 Change 14"])
            XCTAssertEqual(card.lines.last?.detail, "bbbbbbb · test ✓")
            XCTAssertEqual(card.lines.map(\.warnings.isEmpty), [false, true], "what the sheet warns of")
            XCTAssertTrue(try ask("12,14", in: shell).hasPrefix("The user is asked already"))

            try answer(.tick(line: card.lines[0].id), in: shell)
            try answer(.yes, in: shell)
            XCTAssertEqual(shell.askRequests, [])
            waitUntil("the queue") { queue.engine != nil }
            XCTAssertEqual(queue.engine?.entries.map(\.number), [14])
            XCTAssertEqual(queue.engine?.startedBy, .user)
            XCTAssertEqual(try news(in: shell), "[Nirux Mission] The user agreed: acme/widgets’s merge queue has #14 at bbbbbbb. "
                + "They left out #12 at aaaaaaa: don't queue that again unless they bring it up. "
                + "A line comes to you when it ends, or stops by itself: don't wait for it awake.")
            let notes = clicks(in: board)
            XCTAssertEqual(notes.map(\.word), [.yes, .no])
            XCTAssertEqual(notes.map { $0.asked.map(\.pullRequest.number) }, [[14], [12]])
            XCTAssertTrue(notes.allSatisfy { $0.isOnCard == true })

            shell.stopMergeQueue(board: board, section: nil)
            waitUntil("the queue stopped") { !queue.isRunning }
            queue.clearSelection()
            let refused = try callQueueTool(#"{"prs":[12]}"#, shell: shell)
            XCTAssertTrue(refused.isError)
            XCTAssertTrue(refused.text.hasPrefix("The user said no to #12 at aaaaaaa ("), refused.text)
            XCTAssertEqual(shell.askRequests, [])
            _ = try ask("12", #","ask_again":true"#, in: shell)
            XCTAssertEqual(try self.card(in: shell).question, "Merge #12 Change 12?")
        }
    }

    /// Pushed to between the card and its click: nothing merges, the user is
    /// asked about the new head. Pushed to while the card waits: it changes.
    @MainActor
    func testAPushAsksAgain() throws {
        try withReady { shell, board, queue, client in
            _ = try ask("14", in: shell)
            let pushed = MQ.sha("c")
            client.update { Self.addReady([12: Self.a, 14: pushed], to: &$0) }
            try answer(.yes, in: shell)
            waitUntil("asked again") { shell.askRequests.count == 1 }
            XCTAssertEqual(try card(in: shell).lines.map(\.id), ["14@\(pushed)"])
            XCTAssertNil(queue.engine)
            XCTAssertTrue(client.mutations.isEmpty)
            XCTAssertTrue(try news(in: shell).contains("changed since the card: nothing merged, and they are asked again"))

            let last = MQ.sha("d")
            client.update { Self.addReady([12: Self.a, 14: last], to: &$0) }
            board.reload()
            waitUntil("the card of the last head") {
                shell.followAsks()
                return (try? card(in: shell))?.lines.map(\.id) == ["14@\(last)"]
            }
            client.update { $0.pullRequests[14] = MQ.pullRequest(14, head: last, state: .merged) }
            forgetRun(shell)
            waitUntil("nothing to ask any more") {
                shell.followAsks()
                return shell.asks.books[board.projectID]?.open.isEmpty == true
            }
            XCTAssertEqual(shell.askRequests, [])
            XCTAssertTrue(try news(in: shell).contains("merged or closed without the user’s answer"))
        }
    }

    /// A Start in the sheet after a Not Now is the user's last word.
    @MainActor
    func testAStartInTheSheetEndsAnEarlierNo() throws {
        try withReady { shell, board, queue, _ in
            _ = try ask("14", in: shell)
            try answer(.no, in: shell)
            XCTAssertTrue(try callQueueTool(#"{"prs":[14]}"#, shell: shell).isError)
            queue.addToSelection(14, repository: MQ.widgets)
            shell.requestMergeQueueStart(board: board, section: nil)
            let sheet = try XCTUnwrap(shell.mergeQueueConfirmation)
            waitUntil("the sheet read GitHub") { sheet.startButton?.isEnabled == true }
            try click(try XCTUnwrap(sheet.startButton))
            shell.stopMergeQueue(board: board, section: nil)
            waitUntil("the queue stopped") { !queue.isRunning }
            queue.clearSelection()
            _ = try ask("14", in: shell)
            XCTAssertEqual(shell.askRequests.count, 1)
        }
    }

    /// Board Settings name another post-merge workflow since the card: a yes
    /// to what it said is none to that.
    @MainActor
    func testOtherSettingsAskAgain() throws {
        try withReady { shell, board, queue, _ in
            _ = try ask("14", in: shell)
            try setWorkflow("release.yml", of: board)
            try answer(.yes, in: shell)
            waitUntil("asked again") { shell.askRequests.count == 1 }
            XCTAssertEqual(try card(in: shell).text, "Into main of acme/widgets, then release.yml.")
            XCTAssertNil(queue.engine)
        }
    }

    @MainActor
    private func setWorkflow(_ name: String, of board: ProjectBoardController) throws {
        let config = BoardConfig(repository: "acme/widgets", baseBranch: "main", requiredChecks: ["test"], postMergeWorkflow: .workflow(name))
        _ = try XCTUnwrap(BoardConfigStore(spaceID: board.projectID)).save(config).get()
        board.reload()
        waitUntil("the Board's settings") { board.sections.contains { board.loaded(for: $0)?.queueSettings?.postMergeWorkflow == name } }
    }

    /// The next run asks again what waited, and what the file says was
    /// agreed: it merges neither.
    @MainActor
    func testAnotherRunNeverMergesOnTheFile() throws {
        try withReady { shell, board, queue, _ in
            _ = try ask("14", in: shell)
            forgetRun(shell)
            shell.followAsks()
            waitUntil("asked again") { shell.askRequests.count == 1 }

            let url = try XCTUnwrap(AskStore(spaceID: board.projectID)).fileURL
            try String(contentsOf: url, encoding: .utf8).replacingOccurrences(
                of: "\"id\"",
                with: "\"end\" : \"agreed\", \"endedAt\" : \(Date().timeIntervalSince1970), \"yes\" : [\"14@\(Self.b)\"], \"id\""
            ).write(to: url, atomically: true, encoding: .utf8)
            forgetRun(shell)
            shell.followAsks()
            waitUntil("the file's yes asked again") { shell.askRequests.count == 1 }
            XCTAssertEqual(try card(in: shell).lines.map(\.id), ["14@\(Self.b)"])
            XCTAssertNil(queue.engine)
        }
    }

    /// The user's Stop, or their Stop while the click still reads GitHub.
    @MainActor
    func testAStopTakesBackAClickBeingRead() throws {
        try withReady { shell, board, queue, _ in
            _ = try ask("14", in: shell)
            try answer(.yes, in: shell)
            XCTAssertFalse(shell.pendingQueuePreflights.isEmpty)
            shell.stopMergeQueue(board: board, section: nil)
            XCTAssertTrue(try news(in: shell).contains("The user stopped acme/widgets’s merge queue"))
            XCTAssertNil(queue.engine)
            _ = try ask("14", in: shell)
            XCTAssertEqual(shell.askRequests.count, 1)
        }
    }

    /// GitHub refuses the merge: the yes stands for that version, and the
    /// Lead's next call needs no card, until `no`.
    @MainActor
    private func refuseTwice(then no: (NiruxShellView, ProjectBoardController) -> Void) throws {
        let world = MergeQueueFlowTests.GitHubWorld(pullRequests: [14: Self.b], mergeRefusal: "gh: Resource not accessible (HTTP 403)\n")
        try withBoard(world: world, isDryRun: false) { shell, board in
            let queue = shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets)
            _ = try ask("14", in: shell)
            try answer(.yes, in: shell)
            waitUntil("GitHub's refusal") { queue.engine != nil && !queue.isRunning }
            let again = try callQueueTool(#"{"prs":[14]}"#, shell: shell)
            XCTAssertEqual(again.text, "The user agreed to these versions already: acme/widgets’s merge queue has #14 at bbbbbbb. "
                + "A line comes to you when it ends, or stops by itself: don't wait for it awake.")
            XCTAssertEqual(shell.askRequests, [])
            waitUntil("the second refusal") { !queue.isRunning }
            no(shell, board)
            _ = try ask("14", in: shell)
            XCTAssertEqual(shell.askRequests.count, 1)
            XCTAssertTrue(world.mergedNumbers.isEmpty)
        }
    }

    @MainActor
    func testARefusedMergeGivesItsYesBackUntilAStop() throws {
        try refuseTwice { shell, board in shell.stopMergeQueue(board: board, section: nil) }
    }

    /// Taken off the Board's list, as a Stop.
    @MainActor
    func testAYesEndsOnceItsPullRequestLeavesTheList() throws {
        try refuseTwice { shell, board in shell.removeFromMergeQueue(14, board: board, section: nil) }
    }

    /// A click that can't go now: nothing merges, the user's own list stays
    /// theirs, and their yes stands.
    @MainActor
    func testAYesStandsWhileTheUsersOwnListIsInTheWay() throws {
        try withReady { shell, _, queue, client in
            _ = try ask("14", in: shell)
            queue.addToSelection(12, repository: MQ.widgets)
            try answer(.yes, in: shell)
            let why = try news(in: shell)
            XCTAssertTrue(why.contains("nothing merged: Another list is prepared on the Board (#12)"), why)
            XCTAssertEqual(queue.selection, [12])
            XCTAssertNil(queue.engine)
            queue.removeFromSelection(12)
            XCTAssertTrue(try ask("14", in: shell).hasPrefix("The user agreed to these versions already"))
            XCTAssertEqual(queue.engine?.entries.map(\.number), [14])
            XCTAssertTrue(client.mutations.allSatisfy { if case .disarmAutoMerge = $0 { true } else { false } })
        }
    }

    /// The Lead asks to add #12 to its running train; `answers` adds it.
    @MainActor
    private func addToRunningTrain(_ answers: (NiruxShellView, ProjectBoardController, MergeQueueController) throws -> Void) throws {
        try withRunningTrain { shell, board, queue, _ in
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = nil }
            _ = try ask("14,12", #","cadence":"train""#, in: shell)
            let card = try card(in: shell)
            XCTAssertEqual(card.lines.map(\.title), ["#12 Change 12"])
            XCTAssertEqual(card.text, "Into main of acme/widgets, with the train after the one running, then nightly.yml.")
            try answers(shell, board, queue)
            waitUntil("added") { queue.engine?.entries.map(\.number) == [14, 12] }
            XCTAssertEqual(queue.engine?.addedByLead, true, "the Lead hears of its end")
            XCTAssertEqual(shell.askRequests, [])
        }
    }

    @MainActor
    func testTheCardAddsToARunningTrain() throws {
        try addToRunningTrain { shell, _, _ in try answer(.yes, in: shell) }
    }

    @MainActor
    func testTheUsersOwnAdditionAnswersTheCard() throws {
        try addToRunningTrain { shell, board, queue in
            queue.addToSelection(12, repository: MQ.widgets)
            shell.requestMergeQueueStart(board: board, section: nil)
            let sheet = try XCTUnwrap(shell.mergeQueueConfirmation)
            waitUntil("the sheet read GitHub") { sheet.startButton?.isEnabled == true }
            try click(try XCTUnwrap(sheet.startButton))
        }
    }

    /// Its own task queued #12 meanwhile: a Not Now would come too late.
    @MainActor
    func testTheCardGoesOnceAQueueHasItsPullRequest() throws {
        try withRunningTrain { shell, board, queue, _ in
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = nil }
            _ = try ask("12", #","cadence":"train""#, in: shell)
            let settings = try XCTUnwrap(queue.engine?.settings)
            XCTAssertNil(queue.add(settings: settings, entries: [MQ.entry(12, head: Self.a)], askedBy: .task, confirmedBy: .task))
            shell.followAsks()
            XCTAssertEqual(shell.askRequests, [])
            XCTAssertTrue(try news(in: shell).contains("a queue that runs has it, the user isn't asked any more"))
        }
    }

    /// What the running train wouldn't take isn't asked.
    @MainActor
    func testTheUserIsntAskedWhatTheTrainRefuses() throws {
        try withRunningTrain { shell, board, _, _ in
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = nil }
            try setWorkflow("release.yml", of: board)
            let refused = try callQueueTool(#"{"prs":[12],"cadence":"train"}"#, shell: shell)
            XCTAssertEqual(refused.text, "The user wasn’t asked. Board Settings changed since this queue started: add these once it ends.")
            XCTAssertEqual(shell.askRequests, [])
        }
    }

    /// Review… opens the queue's sheet on what the card has ticked; closed,
    /// the card still waits; its Start answers the card.
    @MainActor
    func testTheSheetAnswersTheCard() throws {
        try withReady { shell, board, queue, _ in
            _ = try ask("12,14", in: shell)
            try answer(.tick(line: "12@\(Self.a)"), in: shell)
            try answer(.review, in: shell)
            try XCTUnwrap(shell.mergeQueueConfirmation).dismiss()
            XCTAssertEqual(shell.askRequests.count, 1)
            XCTAssertEqual(queue.selection, [])

            try answer(.review, in: shell)
            let sheet = try XCTUnwrap(shell.mergeQueueConfirmation)
            waitUntil("the sheet read GitHub") { sheet.startButton?.isEnabled == true }
            try click(try XCTUnwrap(sheet.startButton))
            XCTAssertEqual(queue.engine?.entries.map(\.number), [14])
            XCTAssertEqual(shell.askRequests, [])
            let ended = try XCTUnwrap(shell.asks.books[board.projectID]?.asks.last)
            XCTAssertEqual(ended.end, .agreed)
            XCTAssertEqual(ended.no, ["12@\(Self.a)"])
            XCTAssertEqual(clicks(in: board).map(\.word), [.yes, .no])
            XCTAssertTrue(try news(in: shell).contains("started acme/widgets’s merge queue from its sheet with #14 at bbbbbbb. "
                + "They left out #12 at aaaaaaa"))
        }
    }

    /// The user starts one of the card's from the Board: the Lead hears which
    /// had no answer.
    @MainActor
    func testAStartOfPartOfTheCardSaysWhatHadNoAnswer() throws {
        try withReady { shell, board, queue, _ in
            _ = try ask("12,14", in: shell)
            queue.addToSelection(14, repository: MQ.widgets)
            shell.requestMergeQueueStart(board: board, section: nil)
            let sheet = try XCTUnwrap(shell.mergeQueueConfirmation)
            waitUntil("the sheet read GitHub") { sheet.startButton?.isEnabled == true }
            try click(try XCTUnwrap(sheet.startButton))
            XCTAssertEqual(shell.askRequests, [])
            XCTAssertEqual(shell.asks.books[board.projectID]?.asks.last?.no, [])
            XCTAssertTrue(try news(in: shell).contains("with #14 at bbbbbbb. #12 at aaaaaaa had no answer, and the user isn't asked any more"))
        }
    }

    /// The list the user prepared is what the Lead asks about, and they untick
    /// one: that list isn't in the way, and never becomes the Lead's.
    @MainActor
    func testTheUsersOwnListCanBeAnsweredInPart() throws {
        try withReady { shell, _, queue, _ in
            [12, 14].forEach { queue.addToSelection($0, repository: MQ.widgets) }
            _ = try ask("12,14", in: shell)
            try answer(.tick(line: "12@\(Self.a)"), in: shell)
            try answer(.yes, in: shell)
            waitUntil("the queue") { queue.engine != nil }
            XCTAssertEqual(queue.engine?.entries.map(\.number), [14])
            XCTAssertFalse(queue.nextList.isLeads)
        }
    }

    /// Merged on GitHub at the head the card shows, which only its task's
    /// row read: the card goes.
    @MainActor
    func testAMergeOnlyItsTaskSawEndsTheCard() throws {
        try withReady { shell, board, _, client in
            let task = try XCTUnwrap(shell.projectWorkspaces(of: board.projectID).first { $0.title == "login" })
            shell.refreshGitContextNow(for: task)
            waitUntil("its branch") { task.gitContext?.branch == "feat/login" }
            let context = try XCTUnwrap(task.gitContext)
            @MainActor func read(_ state: GitHub.PullRequestState) {
                _ = task.applyPullRequestInfo(PRInfo(
                    number: 14, state: state, isDraft: false, ciStatus: nil, checks: [], reviewDecision: nil, mergeable: nil,
                    url: "https://github.com/acme/widgets/pull/14", additions: nil, deletions: nil, changedFiles: nil, headRefOid: Self.b
                ), for: context)
            }
            read(.open)
            _ = try ask("14", in: shell)
            shell.followAsks()
            XCTAssertTrue(shell.pendingQueuePreflights.isEmpty, "nothing moved")
            client.update { $0.pullRequests[14] = MQ.pullRequest(14, head: Self.b, state: .merged) }
            read(.merged)
            shell.followAsks()
            waitUntil("nothing to ask any more") { shell.askRequests.isEmpty }
            XCTAssertTrue(try news(in: shell).contains("merged or closed without the user’s answer"))
        }
    }

    /// After a relaunch, what can't be asked again yet still waits, and the
    /// Lead hears why, once.
    @MainActor
    func testWhatCantBeAskedAgainYetIsSaid() throws {
        try withReady { shell, board, _, client in
            _ = try ask("14", in: shell)
            client.update { $0.pullRequests[14] = MQ.pullRequest(14, head: Self.b, isDraft: true) }
            forgetRun(shell)
            @MainActor func tryAgain() {
                shell.mergeAsks.triedAt = shell.mergeAsks.triedAt.mapValues { _ in 1 }
                shell.followAsks()
                waitUntil("GitHub read") { shell.pendingQueuePreflights.isEmpty }
            }
            tryAgain()
            XCTAssertEqual(notices(to: "widgets", in: shell), [], "GitHub may only be out of reach")
            tryAgain()
            tryAgain()
            let said = notices(to: "widgets", in: shell)
            XCTAssertEqual(said.count, 1)
            XCTAssertTrue(said.first?.contains("can't ask the user about #14 at bbbbbbb of acme/widgets again yet: #14: ") == true, "\(said)")
            client.update { Self.addReady([14: Self.b], to: &$0) }
            tryAgain()
            XCTAssertEqual(try card(in: shell).lines.map(\.id), ["14@\(Self.b)"])

            // Pushed to since, in a folder where the new ask can't be written.
            forgetRun(shell)
            client.update { Self.addReady([14: MQ.sha("c")], to: &$0) }
            let folder = try XCTUnwrap(AskStore(spaceID: board.projectID)).fileURL.deletingLastPathComponent().path
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
            tryAgain()
            tryAgain()
            XCTAssertEqual(shell.askRequests, [])
            XCTAssertTrue(notices(to: "widgets", in: shell).last?.contains("again yet: Nirux couldn’t save it") == true)
        }
    }

    /// A build that makes no merges says so on the card, and its yes is no
    /// agreement to merge.
    @MainActor
    func testADryRunSaysSo() throws {
        let world = MergeQueueFlowTests.GitHubWorld(pullRequests: [14: Self.b])
        try withBoard(world: world) { shell, board in
            XCTAssertTrue(try ask("14", in: shell).contains("This build makes no merges"))
            let card = try card(in: shell)
            XCTAssertEqual(card.yes, "Dry Run")
            XCTAssertEqual(card.warnings.first, "Dry run: this build makes no merges.")
            try answer(.yes, in: shell)
            waitUntil("the dry run") { shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets).engine != nil }
            XCTAssertTrue(try news(in: shell).contains("acme/widgets’s dry run has #14"))
            XCTAssertTrue(world.mergedNumbers.isEmpty)
            XCTAssertEqual(clicks(in: board).map(\.word), [])
        }
    }

    /// No card can show over a newer Nirux's asks: the sheet, as before.
    @MainActor
    func testTheSheetStandsInForACardThatCantShow() throws {
        try withReady { shell, board, queue, _ in
            let url = try XCTUnwrap(AskStore(spaceID: board.projectID)).fileURL
            try #"{"schemaVersion": 2, "asks": []}"#.write(to: url, atomically: true, encoding: .utf8)
            shell.asks.books = [:]
            let proposed = try callQueueTool(#"{"prs":[14]}"#, shell: shell)
            XCTAssertTrue(proposed.text.hasPrefix("The confirmation sheet of acme/widgets's merge queue is open with #14."), proposed.text)
            XCTAssertNotNil(shell.mergeQueueConfirmation)
            XCTAssertEqual(queue.selection, [14])
        }
    }

    /// What can't merge isn't asked: the Lead hears which, and why.
    @MainActor
    func testTheUserIsntAskedWhatCantMerge() throws {
        try withReady { shell, _, _, client in
            client.update { $0.pullRequests[12] = MQ.pullRequest(12, head: Self.a, isDraft: true) }
            let refused = try callQueueTool(#"{"prs":[12,14]}"#, shell: shell)
            XCTAssertTrue(refused.isError)
            XCTAssertTrue(refused.text.hasPrefix("The user wasn’t asked. #12: "), refused.text)
            XCTAssertEqual(shell.askRequests, [])
        }
    }
}
