import AppKit
import NiruxCore
import XCTest
@testable import Nirux

/// The gate before a merge (docs/design/agreements.md): whole trains on a scripted GitHub, each started one of the ways
/// Nirux has, to the merge or to what keeps it back.
extension MergeQueueBoardFlowTests {
    /// #12 and #14, ready, on a GitHub that lands trains.
    @MainActor
    struct Trains {
        let shell: NiruxShellView, board: ProjectBoardController, queue: MergeQueueController, client: TrainClient
        let waits = HeldWaits(), time = MergeQueueFlowTests.VirtualClock()

        /// The queue's waits end one after the other until then.
        func go(until state: String, file: StaticString = #filePath, line: UInt = #line, _ isThere: () -> Bool) {
            waitUntil(state, file: file, line: line) {
                if isThere() { return true }
                waits.end()
                return false
            }
        }

        func toTheEnd(file: StaticString = #filePath, line: UInt = #line) {
            go(until: "the queue ended", file: file, line: line) { queue.engine != nil && !queue.isRunning }
        }

        /// A train of both, its checks still running.
        func toItsChecks(_ start: () throws -> Void) rethrows {
            client.update { $0.world.defaultChecks = MQ.checks(MQ.checkRun(id: 9, status: "IN_PROGRESS", conclusion: nil)) }
            try start()
            go(until: "the train’s checks") { queue.engine?.train?.step == .waitingForChecks }
        }

        func checksPass() { client.update { $0.world.defaultChecks = MQ.checks(MQ.checkRun(id: 9)) } }

        var merged: [Int] { [12, 14].filter { client.world.pullRequests[$0]?.state == .merged } }
        var trains: Int { client.mutations.filter { if case .publishTrain = $0 { true } else { false } }.count }

        /// Whether each merge the log has rests on a setting.
        var bySetting: [Int: Bool] {
            AgreementLog.shared.lines.load(spaceID: board.projectID).reduce(into: [:]) { found, line in
                if case .intent(let intent) = line { found[intent.pullRequest.number] = intent.isBySetting == true }
            }
        }

        func allow(_ isAllowed: Bool = true) {
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = isAllowed ? true : nil }
        }

        func refuse(_ number: Int, head: String) throws { try MergeQueueBoardFlowTests.refuse(number, head: head, in: shell, spaceID: board.projectID) }

        /// As a quit leaves the train: to resume, and no yes of this run remembered.
        func interrupt() {
            queue.stop(quitting: true)
            go(until: "it stopped") { !queue.isRunning }
            shell.mergeAsks = MergeAsks()
        }
    }

    /// The user's no to one, in the asks of a space, whatever queue has it.
    @MainActor
    private static func refuse(_ number: Int, head: String, in shell: NiruxShellView, spaceID: String) throws {
        try shell.changeAsks(inSpace: spaceID) { book in
            _ = book.note(isYes: false, to: [MergeVersion(number: number, head: head).line], of: NiruxShellView.mergeSubject(MQ.widgets),
                          by: .init(workspaceID: "elsewhere", agentUUID: ""), id: UUID().uuidString, at: Date().timeIntervalSince1970)
        }
    }

    @MainActor
    func withTrains(open: String = boardPullRequests, _ body: (Trains) throws -> Void) throws {
        var world = MQ.World()
        Self.addReady([12: Self.a, 14: Self.b], to: &world)
        world.defaultChecks = MQ.checks(MQ.checkRun(id: 9))
        let client = TrainClient(TrainGitHub(world: world))
        let boardClient = ProjectBoardFlowTests.FakeGitHub(openPullRequests: open, runs: ProjectBoardGitHubTests.postMergeRuns)
        try withBoard(queueClient: client, boardClient: boardClient) { shell, board in
            let queue = shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets)
            let trains = Trains(shell: shell, board: board, queue: queue, client: client)
            queue.clock = trains.waits.clock(trains.time)
            try body(trains)
        }
    }

    @MainActor
    private func startInSheet(_ numbers: [Int], _ trains: Trains) throws {
        for number in numbers { trains.queue.addToSelection(number, repository: MQ.widgets) }
        trains.shell.requestMergeQueueStart(board: trains.board, section: nil, cadence: .train)
        let sheet = try XCTUnwrap(trains.shell.mergeQueueConfirmation)
        waitUntil("the sheet read GitHub") { sheet.startButton?.isEnabled == true }
        try click(try XCTUnwrap(sheet.startButton))
        XCTAssertNil(trains.shell.mergeQueueConfirmation)
    }

    private static let both = #"{"prs":[12,14],"cadence":"train"}"#

    // MARK: - What lets a merge through

    /// Whatever the user starts themselves goes to its merge, on their word alone.
    @MainActor
    func testWhatTheUserStartsMerges() throws {
        let ways: [(String, @MainActor (Trains) throws -> Void)] = [
            ("Start in the sheet", { try self.startInSheet([12, 14], $0) }),
            ("the card", {
                _ = try self.ask("12,14", #","cadence":"train""#, in: $0.shell)
                try self.answer(.yes, in: $0.shell)
            }),
            ("a typed yes, then the agent's call", {
                try self.say("yes", to: "widgets", asked: "Shall I merge #12 and #14?", onceRead: ["login": (12, Self.a)], in: $0.shell)
                _ = try self.ask("12,14", #","cadence":"train""#, in: $0.shell)
                if !$0.shell.askRequests.isEmpty { try self.answer(.yes, in: $0.shell) }
            }),
            ("an addition in the sheet", { trains in
                try trains.toItsChecks { try self.startInSheet([14], trains) }
                try self.startInSheet([12], trains)
                XCTAssertEqual(trains.queue.engine?.entries.map(\.number), [14, 12])
                trains.checksPass()
            }),
            ("Resume after a quit", { trains in
                try trains.toItsChecks { try self.startInSheet([12, 14], trains) }
                trains.interrupt()
                trains.checksPass()
                try BoardStagesClicks.click(try self.header(of: trains.board).startButton)
                XCTAssertTrue(trains.queue.isRunning)
                XCTAssertEqual(trains.queue.engine?.train?.number, 900)
            })
        ]
        for (name, start) in ways {
            try withTrains { trains in
                try start(trains)
                trains.toTheEnd()
                XCTAssertEqual(trains.queue.engine?.phase, .finished, name)
                XCTAssertEqual(trains.merged, [12, 14], name)
                XCTAssertEqual(trains.bySetting, [12: false, 14: false], name)
            }
            tearDown()
            try setUpWithError()
        }
    }

    /// Whatever the Lead starts where the space lets it goes to its merge, and asks nothing.
    @MainActor
    func testWhatTheLeadsRightCoversMerges() throws {
        let ways: [(String, @MainActor (Trains) throws -> Void)] = [
            ("a train", { XCTAssertFalse(try self.callQueueTool(Self.both, shell: $0.shell).isError) }),
            ("one after the other", { XCTAssertFalse(try self.callQueueTool(#"{"prs":[12,14]}"#, shell: $0.shell).isError) }),
            ("an addition", { trains in
                try trains.toItsChecks { _ = try self.callQueueTool(#"{"prs":[14],"cadence":"train"}"#, shell: trains.shell) }
                XCTAssertFalse(try self.callQueueTool(#"{"prs":[12],"cadence":"train"}"#, shell: trains.shell).isError)
                trains.checksPass()
            }),
            ("a resume after a quit", { trains in
                try trains.toItsChecks { _ = try self.callQueueTool(Self.both, shell: trains.shell) }
                trains.interrupt()
                trains.checksPass()
                let resumed = try self.callQueueTool(Self.both, shell: trains.shell)
                XCTAssertTrue(resumed.text.hasPrefix("Resumed "), resumed.text)
            })
        ]
        for (name, start) in ways {
            try withTrains { trains in
                trains.allow()
                try start(trains)
                trains.toTheEnd()
                XCTAssertEqual(trains.queue.engine?.phase, .finished, name)
                XCTAssertEqual(trains.merged, [12, 14], name)
                XCTAssertEqual(trains.bySetting, [12: true, 14: true], name)
                XCTAssertEqual(trains.shell.askRequests, [], name)
            }
            tearDown()
            try setUpWithError()
        }
    }

    /// What the user started themselves needs no right, and their yes counts where one is on.
    @MainActor
    func testAYesOutlivesTheRight() throws {
        try withTrains { trains in
            trains.allow()
            try trains.toItsChecks { try startInSheet([12, 14], trains) }
            trains.allow(false)
            trains.checksPass()
            trains.toTheEnd()
            XCTAssertEqual(trains.merged, [12, 14])
            XCTAssertEqual(trains.bySetting, [12: false, 14: false])
        }
    }

    // MARK: - A right turned off

    /// It lets nothing more through; the train waits for the right, or for the user's Resume.
    @MainActor
    func testARightTurnedOffStopsTheTrainAndTurnedOnAgainResumesIt() throws {
        try withTrains { trains in
            trains.allow()
            try trains.toItsChecks { _ = try callQueueTool(Self.both, shell: trains.shell) }
            trains.allow(false)
            trains.checksPass()
            trains.toTheEnd()
            XCTAssertEqual(trains.merged, [])
            let reason = try XCTUnwrap(trains.queue.saved?.stopReason)
            XCTAssertTrue(reason.isWithheld)
            XCTAssertTrue(reason.message.hasPrefix(
                "Nothing more merges: “\(MergeRight.leadStartsQueue.title)” doesn’t count any more in Space Settings › Lead. Train #900 stays open"
            ), reason.message)
            let told = try XCTUnwrap(notices(to: "widgets", in: trains.shell).last)
            XCTAssertTrue(told.contains("stopped (not allowed)") && told.hasSuffix("tell the user, who presses Resume on the Board."), told)
            XCTAssertEqual(trains.bySetting, [:], "nothing sent, nothing written")

            trains.allow()
            let resumed = try callQueueTool(Self.both, shell: trains.shell)
            XCTAssertTrue(resumed.text.hasPrefix("Resumed "), resumed.text)
            trains.toTheEnd()
            XCTAssertEqual(trains.merged, [12, 14])
            XCTAssertEqual(trains.trains, 1, "the same train")
        }
    }

    /// Without a local review, the Lead's Start rests on two rights.
    @MainActor
    func testEachRightAStartRestsOnMustHold() throws {
        try withTrains { trains in
            let part = { (rights: Set<MergeRight>) in
                MergeQueue.MergePart(number: 12, heads: [Self.a], isAskedByTask: false, pass: .rights(rights))
            }
            let both = NiruxShellView.leadPass(lacksReview: true)
            XCTAssertEqual(both, .rights([.leadStartsQueue, .leadSkipsLocalReview]))
            trains.allow()
            let stop = try XCTUnwrap(trains.shell.passMerges([part([.leadStartsQueue, .leadSkipsLocalReview])], in: trains.queue.key)?.stop)
            XCTAssertTrue(stop.message.contains("“\(MergeRight.leadSkipsLocalReview.title)” doesn’t count"), stop.message)
            XCTAssertNotNil(trains.shell.passMerges([part([.tasksQueue])], in: trains.queue.key), "the Lead's isn't the tasks'")
            XCTAssertNil(trains.shell.passMerges([part([.leadStartsQueue])], in: trains.queue.key))
        }
    }

    // MARK: - A no

    /// Whatever its head, under the right: the others leave at once, it is asked about on a card, and only a click merges it.
    @MainActor
    func testARefusedPullRequestIsAskedAboutWhileTheOthersMerge() throws {
        try withTrains { trains in
            let shell = trains.shell
            _ = try ask("14", in: shell)
            try answer(.no, in: shell)
            trains.allow()
            let pushed = MQ.sha("c")
            trains.client.update { Self.addReady([12: Self.a, 14: pushed], to: &$0.world) }

            let asked = try callQueueTool(Self.both, shell: shell)
            XCTAssertFalse(asked.isError, asked.text)
            XCTAssertTrue(asked.text.contains("The user is asked, on a card in Nirux, to merge #14 at ccccccc of acme/widgets."), asked.text)
            XCTAssertEqual(try card(in: shell).lines.map(\.thing), ["#14"])
            trains.toTheEnd()
            XCTAssertEqual(trains.merged, [12])

            trains.queue.clearSelection()
            for more in ["", #","ask_again":true"#] {
                _ = try callQueueTool(#"{"prs":[14],"cadence":"train"\#(more)}"#, shell: shell)
                XCTAssertFalse(trains.queue.isRunning, "a card, never the merge")
            }
            try answer(.no, in: shell)
            let refused = try callQueueTool(#"{"prs":[14],"cadence":"train"}"#, shell: shell)
            XCTAssertTrue(refused.text.hasPrefix("The user said no to #14 at ccccccc ("), refused.text)
            XCTAssertEqual(shell.askRequests, [])
            _ = try ask("14", #","cadence":"train","ask_again":true"#, in: shell)
            XCTAssertFalse(trains.queue.isRunning)

            try answer(.yes, in: shell)
            XCTAssertEqual(try shell.askBook(ofSpace: trains.board.projectID).asks.flatMap { $0.no ?? [] }, [], "no earlier no outlives it")
            waitUntil("the yes read") { trains.queue.isRunning }
            trains.toTheEnd()
            XCTAssertEqual(trains.merged, [12, 14])
            XCTAssertEqual(trains.bySetting, [12: true, 14: false])
        }
    }

    /// The others leave even when no card can ask about it.
    @MainActor
    func testTheOthersMergeWithoutACardForTheRefusedOne() throws {
        try withTrains { trains in
            try trains.refuse(14, head: Self.b)
            trains.allow()
            let folder = try XCTUnwrap(AskStore(spaceID: trains.board.projectID)).fileURL.deletingLastPathComponent().path
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
            let queued = try callQueueTool(#"{"prs":[12,14],"cadence":"train","ask_again":true}"#, shell: trains.shell)
            XCTAssertTrue(queued.text.hasSuffix("The user said no to #14, and no card can ask them again now: tell them."), queued.text)
            trains.toTheEnd()
            XCTAssertEqual(trains.merged, [12])
        }
    }

    /// Said where this queue doesn't hear it, a no is found at the merge: the train is made again without that one.
    @MainActor
    func testANoSaidElsewhereTakesItOutBeforeTheMerge() throws {
        try withTrains { trains in
            trains.allow()
            try trains.toItsChecks { _ = try callQueueTool(Self.both, shell: trains.shell) }
            let other = trains.shell.workspaceStore.createProfile(named: "Other")
            try Self.refuse(14, head: MQ.sha("d"), in: trains.shell, spaceID: other.id)
            trains.checksPass()
            trains.toTheEnd()
            XCTAssertEqual(trains.queue.engine?.phase, .finished)
            XCTAssertEqual(trains.merged, [12])
            XCTAssertEqual(trains.trains, 2)
            XCTAssertEqual(trains.bySetting, [12: true])
            XCTAssertEqual(trains.shell.toast?.message, "The merge queue leaves out #14: you said no to it")
            let told = notices(to: "widgets", in: trains.shell).filter { $0.contains("leaves out #14: the user said no to it") }
            XCTAssertEqual(told.count, 1)
        }
    }

    /// Each Resume goes on without what the user refused since; their own is a yes to the rest.
    @MainActor
    func testAResumeAfterARelaunchLeavesOutWhatWasRefused() throws {
        for isLeads in [false, true] {
            try withTrains { trains in
                trains.allow()
                try trains.toItsChecks { _ = try callQueueTool(Self.both, shell: trains.shell) }
                trains.interrupt()
                try trains.refuse(14, head: Self.b)
                trains.checksPass()
                try relaunch(trains.shell) { shell, queue in
                    let board = try XCTUnwrap(shell.projectBoardLocation(projectID: trains.board.projectID)?.board)
                    let again = Trains(shell: shell, board: board, queue: queue, client: trains.client)
                    queue.clock = again.waits.clock(again.time)
                    if isLeads {
                        let resumed = try callQueueTool(Self.both, shell: shell)
                        XCTAssertTrue(resumed.text.contains("The user said no to #14"), resumed.text)
                    } else {
                        again.allow(false)
                        shell.startOrResumeMergeQueue(board: board, section: nil)
                    }
                    again.toTheEnd()
                    XCTAssertEqual(queue.engine?.phase, .finished)
                    XCTAssertEqual(again.merged, [12])
                    XCTAssertEqual(again.bySetting, [12: isLeads])
                }
            }
            tearDown()
            try setUpWithError()
        }
    }

    /// Left aside for a conflict with one of its train, a pull request rides once that one leaves: a Resume covers it too.
    @MainActor
    func testAResumeCoversWhatWaitsForItsTrain() throws {
        for isLeads in [false, true] {
            try withTrains { trains in
                trains.allow(isLeads)
                trains.client.update { $0.clashes = [Self.b: Self.a] }
                try trains.toItsChecks {
                    if isLeads { _ = try callQueueTool(Self.both, shell: trains.shell) } else { try startInSheet([12, 14], trains) }
                }
                XCTAssertEqual(trains.queue.engine?.train?.parts.map(\.number), [12])
                trains.interrupt()
                trains.checksPass()
                trains.client.update { github in
                    guard let train = github.world.pullRequests[900] else { return XCTFail("no train") }
                    github.world.checks[train.headOid] = MQ.checks(MQ.checkRun(id: 9, runID: 900, conclusion: "FAILURE"))
                }
                if isLeads {
                    _ = try callQueueTool(#"{"prs":[12],"cadence":"train"}"#, shell: trains.shell)
                } else {
                    trains.shell.startOrResumeMergeQueue(board: trains.board, section: nil)
                }
                XCTAssertTrue(trains.queue.isRunning)
                trains.toTheEnd()
                XCTAssertEqual(trains.merged, [14])
                XCTAssertEqual(trains.bySetting, [14: isLeads])
            }
            tearDown()
            try setUpWithError()
        }
    }

    /// "Don't merge" to the Lead is a no to each pull request it could have merged, right or not; "stop" isn't.
    @MainActor
    func testDontMergeHoldsUnderTheRight() throws {
        let train = Self.boardPullRequests.replacingOccurrences(of: "\"number\": 14", with: "\"number\": 15")
            .replacingOccurrences(of: "feat/api", with: MergeTrain.branchPrefix + "2027-01-04-090000")
        try withTrains(open: Self.boardPullRequests.dropLast() + "," + train.dropFirst()) { trains in
            let shell = trains.shell
            shell.workspaces.first { $0.title == "widgets" }?.isLead = true
            trains.allow()
            try say("stop", to: "widgets", asked: "Anything else?", in: shell)
            XCTAssertFalse(shell.isMergeRefused(14, in: trains.queue.key))
            shell.mergeAsks.yeses.note([.init(number: 10, head: MQ.sha("e"))], on: nil, by: nil, answer: "merged", at: 1, as: .used, in: trains.queue.key)
            try say("don't merge", to: "widgets", asked: "Anything else?", in: shell)
            XCTAssertEqual(shell.toast?.message, "Nirux won’t merge #12, #14 unless you agree again")
            let refused = try callQueueTool(Self.both, shell: shell)
            XCTAssertTrue(refused.text.hasPrefix("The user said no to #12 at aaaaaaa, #14 at bbbbbbb ("), refused.text)
            XCTAssertNil(trains.queue.engine)

            try say("yes", to: "widgets", asked: "Shall I merge #12?", onceRead: ["login": (12, Self.a)], in: shell)
            XCTAssertFalse(shell.isMergeRefused(12, in: trains.queue.key))
            XCTAssertTrue(shell.isMergeRefused(14, in: trains.queue.key))
        }
    }

    /// The list may be old: it is read again, and what it misses is said.
    @MainActor
    func testDontMergeReachesWhatTheBoardHadNotRead() throws {
        let opened = Self.boardPullRequests.replacingOccurrences(of: "\"number\": 14", with: "\"number\": 16").replacingOccurrences(of: "feat/api", with: "feat/more")
        try withTrains { trains in
            let shell = trains.shell, key = trains.queue.key
            let gitHub = try XCTUnwrap(shell.projectBoardClient as? ProjectBoardFlowTests.FakeGitHub)
            shell.workspaces.first { $0.title == "widgets" }?.isLead = true
            trains.allow()
            try say("stop merging", to: "widgets", asked: "Anything else?", in: shell)
            XCTAssertFalse(shell.isMergeRefused(12, in: key), "it may mean this queue alone")
            gitHub.openPullRequests = Self.boardPullRequests.dropLast() + ",{" + (opened.components(separatedBy: "},\n  {").last ?? "")
            try say("don't merge", to: "widgets", asked: "Anything else?", in: shell)
            waitUntil("the list read again") { shell.isMergeRefused(16, in: key) }
            XCTAssertEqual(shell.toast?.message, "Nirux won’t merge #12, #14, #16 unless you agree again")
            gitHub.failures = ["acme/widgets": .noAnswer("gh took longer than 30 s")]
            try say("don't merge", to: "widgets", asked: "Anything else?", in: shell)
            let missed = "Nirux won’t merge #12, #14, #16 unless you agree again. Nirux couldn’t read every open pull request of acme/widgets: "
                + "name any other it shouldn’t merge"
            waitUntil("it says the list wasn't read") { shell.toast?.message == missed }

            // A list with a row Nirux can't read isn't whole either.
            gitHub.failures = [:]
            gitHub.openPullRequests = Self.boardPullRequests.dropLast() + #",{"number": 18}]"#
            shell.showToast("")
            try say("don't merge", to: "widgets", asked: "Anything else?", in: shell)
            waitUntil("it says a row is missing") { shell.toast?.message == missed.replacingOccurrences(of: ", #16", with: "") }

            shell.closeBoard(try XCTUnwrap(shell.projectBoardLocation(projectID: trains.board.projectID)))
            try say("don't merge", to: "widgets", asked: "Anything else?", in: shell)
            XCTAssertEqual(shell.toast?.message.hasSuffix("Nirux can’t read the open pull requests while the Board is closed: name any other it "
                + "shouldn’t merge"), true)
            trains.allow(false)
            shell.showToast("")
            try say("don't merge", to: "widgets", asked: "Anything else?", in: shell)
            XCTAssertEqual(shell.toast?.message.contains("Board is closed"), false, "with no right, a missed one is asked about")
        }
    }

    /// Its card asks about a head the Board's list doesn't have yet.
    @MainActor
    func testDontMergeTakesTheCardAway() throws {
        try withTrains { trains in
            trains.client.update { Self.addReady([12: MQ.sha("c")], to: &$0.world) }
            _ = try ask("12", in: trains.shell)
            trains.shell.workspaces.first { $0.title == "widgets" }?.isLead = true
            try say("don't merge", to: "widgets", asked: "Anything else?", in: trains.shell)
            XCTAssertEqual(trains.shell.askRequests, [])
        }
    }

    /// Their last word, though the queue has their yes already.
    @MainActor
    func testAYesSaidAgainOutlivesANoSaidElsewhere() throws {
        try withTrains { trains in
            try trains.toItsChecks { try startInSheet([12, 14], trains) }
            let other = trains.shell.workspaceStore.createProfile(named: "Other")
            try Self.refuse(12, head: Self.a, in: trains.shell, spaceID: other.id)
            try say("yes", to: "widgets", asked: "Shall I merge #12?", onceRead: ["login": (12, Self.a)], in: trains.shell)
            trains.checksPass()
            trains.toTheEnd()
            XCTAssertEqual(trains.merged, [12, 14])
        }
    }

    /// A quit forgot the yes its Start went by: the Lead hears at once what its Resume lacks, not at the merge.
    @MainActor
    func testTheLeadCantResumeWhatNoRightCovers() throws {
        try withTrains { trains in
            let login = try XCTUnwrap(trains.shell.workspaces.first { $0.title == "login" })
            trains.shell.refreshGitContextNow(for: login)
            waitUntil("its branch") { login.gitContext?.branchName == "feat/login" }
            trains.client.update { Self.addReady([12: Self.a], branches: [12: "feat/login"], to: &$0.world) }
            try trains.toItsChecks { try startInSheet([12, 14], trains) }
            trains.interrupt()
            trains.allow()
            let refused = try callQueueTool(Self.both, shell: trains.shell)
            XCTAssertTrue(refused.isError)
            XCTAssertTrue(refused.text.hasSuffix("One has no local code review, and “\(MergeRight.leadSkipsLocalReview.title)” is off in Space "
                + "Settings › Lead: tell the user, who presses Resume on the Board."), refused.text)
            XCTAssertFalse(trains.queue.isRunning)
            trains.shell.changeSpaceDefaults(spaceID: trains.board.projectID) { $0.leadStartsMergeQueueWithoutLocalReview = true }
            let resumed = try callQueueTool(Self.both, shell: trains.shell)
            XCTAssertTrue(resumed.text.hasPrefix("Resumed "), resumed.text)
        }
    }

    // MARK: - What can't be read

    /// A newer Nirux wrote them, say: nothing merges by a setting, and what the user agrees to does.
    @MainActor
    func testAsksThatCantBeReadStopWhatASettingAllows() throws {
        try withTrains { trains in
            trains.allow()
            try trains.toItsChecks { _ = try callQueueTool(Self.both, shell: trains.shell) }
            let file = try XCTUnwrap(AskStore(spaceID: trains.board.projectID)?.fileURL)
            try Data(#"{"schemaVersion":99,"asks":[]}"#.utf8).write(to: file)
            trains.shell.asks.books = [:]
            trains.checksPass()
            trains.toTheEnd()
            XCTAssertEqual(trains.merged, [])
            XCTAssertTrue(trains.queue.saved?.stopReason?.message.contains("can’t tell what you said no to") == true)
            let told = try callQueueTool(Self.both, shell: trains.shell)
            XCTAssertTrue(told.isError)
            XCTAssertTrue(told.text.hasPrefix("Nothing was queued. Nirux can’t tell what you said no to in this space"), told.text)

            trains.shell.startOrResumeMergeQueue(board: trains.board, section: nil)
            trains.toTheEnd()
            XCTAssertEqual(trains.merged, [12, 14])
        }
    }

    // MARK: - A task's own

    /// Queued by its task where the space lets it: merged by itself, and the log says what allowed it.
    @MainActor
    func testATasksOwnTrainMergesUnderItsRight() throws {
        try withTrains { trains in
            let shell = trains.shell, login = try XCTUnwrap(shell.workspaces.first { $0.title == "login" })
            let head = try BoardConfigSuggestionsTests.git(["rev-parse", "HEAD"], at: login.cwd).trimmingCharacters(in: .whitespacesAndNewlines)
            trains.client.update { Self.addReady([12: head], branches: [12: "feat/login"], to: &$0.world) }
            Self.review(login, on: "feat/login", at: head)
            shell.changeSpaceDefaults(spaceID: trains.board.projectID) { $0.tasksQueuePullRequests = true }
            _ = try queueOwn("login", shell: shell)
            passTaskQueues(shell, in: 11)
            trains.toTheEnd()
            XCTAssertEqual(trains.merged, [12])
            XCTAssertEqual(trains.bySetting, [12: true])
            XCTAssertEqual(shell.askRequests, [])
        }
    }

    /// Where tasks queue their own, one the user refused waits for their card, and the other rides.
    @MainActor
    func testATasksRefusedPullRequestIsAskedAbout() throws {
        try withTasks(leadStarts: false) { shell, board, queue, client in
            try Self.refuse(12, head: try XCTUnwrap(client.pullRequestHead(12)), in: shell, spaceID: board.projectID)
            _ = try push("login", number: 12, in: shell, to: client)
            let asked = try queueOwn("login", shell: shell)
            XCTAssertTrue(asked.text.contains("Nirux asks them on a card"), asked.text)
            _ = try queueOwn("api", shell: shell)
            XCTAssertEqual(queue.taskAsks.map(\.stage), [.proposed, .due])
            passTaskQueues(shell, in: 11)
            XCTAssertEqual(try card(in: shell).lines.map(\.thing), ["#12"])
            passTaskQueues(shell, in: 11)
            XCTAssertEqual(queue.engine?.entries.map(\.number), [14], "the other leaves by itself")
        }
    }

    /// The Lead was told the user is asked: it hears of each one that is its to queue again, whatever else waits for them.
    @MainActor
    func testTheLeadHearsOfEachProposalTheUserIsNotAskedAbout() throws {
        try withTasks(allowed: false, leadStarts: false) { shell, board, queue, client in
            let told = { self.notices(to: "widgets", in: shell).filter { $0.contains("No card asks the user about") } }
            try Self.refuse(12, head: try XCTUnwrap(client.pullRequestHead(12)), in: shell, spaceID: board.projectID)
            let pushed = try push("login", number: 12, in: shell, to: client)
            _ = try queueOwn("login", shell: shell)
            _ = try queueOwn("api", shell: shell)
            client.update { world in
                for number in [12, 14] { world.pullRequests[number] = world.pullRequests[number].map { MQ.pullRequest(number, head: $0.headOid, isDraft: true) } }
            }
            passTaskQueues(shell, in: 0)
            XCTAssertEqual(told(), [])
            XCTAssertEqual(shell.askRequests, [], "neither can go yet")

            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = true }
            for minutes in [6.0, 12] { passTaskQueues(shell, in: minutes) }
            XCTAssertEqual(told().count, 1)
            XCTAssertTrue(told().last?.contains("about #14 of") == true)

            try say("yes", to: "widgets", asked: "Shall I merge #12?", onceRead: ["login": (12, pushed)], in: shell)
            for minutes in [18.0, 24] { passTaskQueues(shell, in: minutes) }
            XCTAssertEqual(told().count, 2)
            XCTAssertTrue(told().last?.contains("about #12 of") == true)
            XCTAssertEqual(shell.askRequests, [])
            XCTAssertEqual(queue.taskAsks.map(\.stage), [.proposed, .proposed])
        }
    }

    /// Said while it waited for its train, a no moves it to the card.
    @MainActor
    func testANoWhileATasksPullRequestWaitsMovesItToTheCard() throws {
        try withTasks(leadStarts: false) { shell, _, queue, client in
            let head = try XCTUnwrap(client.pullRequestHead(12))
            _ = try queueOwn("login", shell: shell)
            XCTAssertEqual(queue.taskAsks.map(\.stage), [.due])
            let other = shell.workspaceStore.createProfile(named: "Other")
            try Self.refuse(12, head: MQ.sha("e"), in: shell, spaceID: other.id)
            passTaskQueues(shell, in: 11)
            XCTAssertNil(queue.engine)
            XCTAssertEqual(queue.taskAsks.map(\.stage), [.proposed])
            XCTAssertEqual(try card(in: shell).lines.map(\.id), ["12@\(head)"])
        }
    }
}
