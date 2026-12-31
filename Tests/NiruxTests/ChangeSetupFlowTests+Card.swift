import os
import XCTest
@testable import Nirux

/// What change_setup leaves to the user's click (docs/design/agreements.md, "The setup card").
extension ChangeSetupFlowTests {
    private func withTask(_ body: (UIFlowHarness, UIFlowHarness.Lead, (WorkspaceState, String)) throws -> Void) throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.sideEffects.windowShows = { _ in true }
            shell.sideEffects.gitHubStatus = { _ in .signedOut }
            let lead = try harness.makeLead()
            try body(harness, lead, try task(in: lead, harness))
        }
    }

    private func card(_ shell: NiruxShellView, file: StaticString = #filePath, line: UInt = #line) throws -> AskCard {
        XCTAssertEqual(shell.askRequests.count, 1, file: file, line: line)
        guard case .ask(_, let card) = try XCTUnwrap(shell.askRequests.first?.kind, file: file, line: line) else { throw CocoaError(.featureUnsupported) }
        return card
    }

    private func answer(_ answer: AskAnswer, _ shell: NiruxShellView) throws {
        shell.answerRequest(try XCTUnwrap(shell.askRequests.first), .ask(answer), button: NSView())
    }

    private func news(_ shell: NiruxShellView) -> [String] { shell.pendingLeadNotices.map(\.text) }

    /// Asked, the user's request comes ticked, the agent's idea and a merge right don't. The click sets what is ticked,
    /// with Undo, and the agent hears it.
    func testTheClickSetsWhatIsTicked() throws {
        try withTask { harness, lead, task in
            let shell = harness.shell
            shell.changeSpaceDefaults(spaceID: lead.space) { ($0.prFollowUp, $0.leadDailyPass) = (false, false) }
            XCTAssertTrue(Persistence.updateSettings(liveLayout: shell.persistedState()) { $0.generateTaskNames = false })
            let asked = try change([
                "settings": [
                    "showCatchUp": false, "generateTaskNames": true, "leadStartsMergeQueue": true, "prFollowUp": true, "leadDailyPass": true,
                    "warnQuotaForecast": true,
                ],
                "proposed": ["prFollowUp", "leadDailyPass"],
            ], from: task, harness)
            XCTAssertFalse(asked.isError, asked.text)
            XCTAssertTrue(asked.text.contains("- Show finished turns after 15 minutes away: off (Settings › Notifications)"), asked.text)
            XCTAssertTrue(asked.text.contains("- Allow Lead to start the merge queue: on"), asked.text)
            XCTAssertTrue(asked.text.hasPrefix("Set so already: Warn before and at Claude or Codex usage limits: on."), asked.text)
            XCTAssertTrue(asked.text.contains("End your turn: their answer comes here"), asked.text)
            XCTAssertFalse(shell.catchUpEnabled)
            XCTAssertEqual(shell.mergeRights(inSpace: lead.space), [])
            XCTAssertNotEqual(Persistence.load()?.settings?.generateTaskNames, true)
            let ticks = Dictionary(uniqueKeysWithValues: try card(shell).lines.map { ($0.id, $0.isTicked) })
            XCTAssertEqual(ticks, [
                "generateTaskNames=true": true, "leadStartsMergeQueue=true": false, "prFollowUp=true": false, "leadDailyPass=true": false,
            ])

            let view = try harness.openAskCard()
            view.askLines.boxes["leadStartsMergeQueue=true"]?.performClick(nil)
            view.askLines.boxes["prFollowUp=true"]?.performClick(nil)
            view.answerButtons[.ask(.yes)]?.performClick(nil)
            XCTAssertEqual(shell.askRequests, [])
            XCTAssertEqual(shell.mergeRights(inSpace: lead.space), [.leadStartsQueue])
            XCTAssertEqual(Persistence.load()?.settings?.generateTaskNames, true)
            let after = shell.spaceDefaults(lead.space)
            XCTAssertTrue(after.followsUpPullRequests)
            XCTAssertFalse(after.dailyPassIsOn)
            let heard = try XCTUnwrap(news(shell).last)
            XCTAssertEqual(news(shell).count, 1)
            XCTAssertTrue(heard.hasPrefix("[Nirux Mission] The user agreed on the card, and Nirux set: "), heard)
            XCTAssertTrue(heard.contains("They left out: Daily pass: on."), heard)
            let again = try change(["settings": ["leadDailyPass": true], "proposed": ["leadDailyPass"]], from: task, harness)
            XCTAssertEqual(shell.askRequests, [], "left unticked is a no: \(again.text)")

            let row = try XCTUnwrap(row(of: task.0, shell))
            XCTAssertEqual(row.line, "Set up: 3 settings and 1 more")
            shell.undoSetupChange(row.id, workspaceID: task.0.id)
            XCTAssertEqual(shell.mergeRights(inSpace: lead.space), [])
            XCTAssertEqual(try shell.rightsStore.load()?.counting(inSpace: lead.space), [], "the record gave it back too")
            XCTAssertNotEqual(Persistence.load()?.settings?.generateTaskNames, true)
            XCTAssertFalse(shell.spaceDefaults(lead.space).followsUpPullRequests)
        }
    }

    /// Not Now holds until the user brings it up; one card at a time for a space.
    func testNotNowIsKept() throws {
        try withTask { harness, lead, task in
            let shell = harness.shell, other = try self.task(in: lead, harness, title: "Other")
            let ask: [String: Any] = ["settings": ["dayPlan": true], "proposed": ["dayPlan"]]
            XCTAssertFalse(try change(ask, from: task, harness).isError)
            let meanwhile = try change(["settings": ["claudeSandbox": true]], from: other, harness)
            XCTAssertTrue(meanwhile.isError && meanwhile.text.contains("another agent’s setup card waits"), meanwhile.text)
            XCTAssertTrue(try harness.callLeadTool(SetupTool.name, from: other.0, agentUUID: other.1).text
                .contains("A card waits for the user's answer: Day plan (preview): on."))

            let view = try harness.openAskCard()
            XCTAssertEqual(view.answerButtons[.ask(.yes)]?.isEnabled, false)
            view.answerButtons[.ask(.no)]?.performClick(nil)
            XCTAssertTrue(news(shell).last?.contains("Not Now on the setup card to: Day plan (preview): on.") == true, "\(news(shell))")
            XCTAssertFalse(shell.spaceDefaults(lead.space).plansTheDay)
            for agent in [task, other] {
                let refused = try change(ask, from: agent, harness)
                XCTAssertTrue(refused.isError && refused.text.contains("the user said no on"), refused.text)
            }
            XCTAssertEqual(shell.askRequests, [])
            XCTAssertFalse(try change(["settings": ["dayPlan": true], "ask_again": true], from: other, harness).isError)
            XCTAssertEqual(try card(shell).lines.map(\.isTicked), [true], "the user asks for it now")
        }
    }

    /// Signing in and naming tasks are for all of Nirux: no space's agent asks again. A space's own setting is asked in each.
    func testANoToWhatIsForAllOfNiruxHoldsInEverySpace() throws {
        try withTask { harness, _, task in
            let shell = harness.shell
            XCTAssertTrue(Persistence.updateSettings(liveLayout: shell.persistedState()) { $0.generateTaskNames = false })
            let tools = shell.workspaceStore.createProfile(named: "Tools", anchors: [], select: false).id
            shell.addWorkspace(title: "Elsewhere", cwd: harness.worktree, profileID: tools)
            let workspace = try XCTUnwrap(shell.workspaces.first { $0.title == "Elsewhere" })
            let elsewhere = (workspace, try XCTUnwrap(workspace.columns.first?.agentUUID))
            _ = try change(["settings": ["generateTaskNames": true, "prFollowUp": true], "user_steps": ["github"]], from: task, harness)
            try answer(.no, shell)
            for ask in [["settings": ["generateTaskNames": true]], ["user_steps": ["github"]]] as [[String: Any]] {
                let refused = try change(ask, from: elsewhere, harness)
                XCTAssertTrue(refused.isError && refused.text.contains("the user said no on"), refused.text)
            }
            let own = try change(["settings": ["tasksManageSpaces": true]], from: elsewhere, harness)
            XCTAssertFalse(own.isError, own.text)
            try answer(.no, shell)
            XCTAssertFalse(try change(["settings": ["generateTaskNames": true], "ask_again": true], from: elsewhere, harness).isError)
            XCTAssertTrue(try change(["settings": ["generateTaskNames": true]], from: elsewhere, harness).text.contains("The same card waits"))
            shell.asks.books[tools]?.asks.last.map { shell.answerAsk($0.id, .yes) }
            XCTAssertEqual(Persistence.load()?.settings?.generateTaskNames, true)
            XCTAssertTrue(Persistence.updateSettings(liveLayout: shell.persistedState()) { $0.generateTaskNames = false })
            for agent in [elsewhere, task] {
                XCTAssertFalse(try change(["settings": ["generateTaskNames": true]], from: agent, harness).isError, "their last word was a yes")
            }
            XCTAssertTrue(shell.deleteSpace(profileID: tools))
            let last = try XCTUnwrap(shell.pendingLeadNotices.last)
            XCTAssertTrue(last.workspaceID == workspace.id && last.text.contains("The user deleted the space"), last.text)
        }
    }

    /// Set in Settings meanwhile, a line leaves the card; the last one takes the card with it.
    func testWhatTheUserSetsThemselvesLeavesTheCard() throws {
        try withTask { harness, lead, task in
            let shell = harness.shell
            _ = try change(["settings": ["dayPlan": true, "tasksManageSpaces": true, "leadStartsMergeQueue": true]], from: task, harness)
            shell.changeSpaceDefaults(spaceID: lead.space) { $0.dayPlan = true }
            shell.followAsks()
            XCTAssertEqual(try card(shell).lines.map(\.id), ["leadStartsMergeQueue=true", "tasksManageSpaces=true"])
            XCTAssertTrue(news(shell).last?.contains("Done: Day plan (preview): on. The card still asks the user:") == true, "\(news(shell))")
            shell.changeSpaceDefaults(spaceID: lead.space) { ($0.leadStartsMergeQueue, $0.tasksManageSpaces) = (true, true) }
            shell.followAsks()
            XCTAssertEqual(shell.askRequests, [])
            XCTAssertTrue(news(shell).last?.contains("the user isn’t asked any more") == true, "\(news(shell))")
        }
    }

    /// A step has a button and no tick: Nirux sees it done, and its card goes. The yes to the rest leaves it asked.
    func testTheStepsOnlyTheUserCanDo() throws {
        try withTask { harness, lead, task in
            let shell = harness.shell
            var (pairings, started) = (0, [String]())
            shell.sideEffects.pairPhone = { pairings += 1 }
            shell.sideEffects.runAgentLaunch = { _, command, _, _, _, _ in started.append(command) }
            _ = try change(["settings": ["dayPlan": true], "user_steps": ["iphone", "github"]], from: task, harness)
            XCTAssertEqual(try card(shell).lines.map(\.id), ["dayPlan=true", "step:github", "step:iphone"])
            try answer(.yes, shell)
            XCTAssertTrue(shell.spaceDefaults(lead.space).plansTheDay)
            XCTAssertTrue(news(shell).last?.contains("Still theirs to do, on a card: Sign in to GitHub; Pair your iPhone.") == true, "\(news(shell))")
            XCTAssertEqual(try card(shell).lines.map(\.id), ["step:github", "step:iphone"])
            (shell.asks.books, shell.asks.news, shell.pendingLeadNotices) = ([:], [:], [])
            shell.followAsks()
            XCTAssertEqual(news(shell).count, 1, "Nirux quit before the agent heard")
            XCTAssertTrue(news(shell).last?.contains("isn’t asked any more about: Day plan (preview): on. ") == true, "\(news(shell))")
            XCTAssertEqual(try card(shell).lines.map(\.id), ["step:github", "step:iphone"])

            let view = try harness.openAskCard()
            XCTAssertNil(view.answerButtons[.ask(.yes)])
            view.askLines.steps["step:iphone"]?.performClick(nil)
            XCTAssertEqual(pairings, 1)
            XCTAssertFalse(shell.requestsState.isInboxOpen, "it isn’t in the way")
            try harness.openAskCard().askLines.steps["step:github"]?.performClick(nil)
            XCTAssertEqual(started.count, 1)
            XCTAssertTrue(started.first?.contains("gh auth login") == true, "\(started)")

            shell.sideEffects.gitHubStatus = { _ in .signedIn }
            shell.followAsks()
            XCTAssertEqual(try card(shell).lines.map(\.id), ["step:iphone"])
            XCTAssertTrue(news(shell).last?.contains("Done: Sign in to GitHub.") == true, "\(news(shell))")
            shell.setupPhone = SetupPhone(isPaired: true, readAt: Date().timeIntervalSince1970)
            shell.followAsks()
            XCTAssertEqual(shell.askRequests, [])
        }
    }

    /// The phone is there once the user's server lists it.
    func testAPairedPhoneIsReadOnTheServer() throws {
        try withTask { harness, lead, task in
            let shell = harness.shell
            let server = "https://cloud.example.com"
            XCTAssertTrue(Persistence.updateSettings(liveLayout: shell.persistedState()) { $0.cloudServer = server })
            let devices = OSAllocatedUnfairLock(initialState: "[]")
            let reads = OSAllocatedUnfairLock(initialState: 0)
            shell.sideEffects.cloudToken = { _ in
                XCTAssertFalse(Thread.isMainThread, "the Keychain may ask the user first")
                reads.withLock { $0 += 1 }
                return .init(clientID: "test", clientSecret: "test")
            }
            shell.sideEffects.cloudTransport = { request in
                let answer = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil))
                return (Data(devices.withLock { $0 }.utf8), answer)
            }
            let token = shell.sideEffects.cloudToken
            shell.sideEffects.cloudToken = { _ in throw CocoaError(.fileReadNoPermission) }
            let unread = try change(["user_steps": ["iphone"]], from: task, harness)
            XCTAssertTrue(unread.isError && unread.text.contains("So it isn’t asked for"), unread.text)
            XCTAssertEqual(shell.askRequests, [])
            shell.sideEffects.cloudToken = token
            XCTAssertFalse(try change(["user_steps": ["iphone"]], from: task, harness).isError)
            XCTAssertEqual(try card(shell).lines.map(\.button), ["Pair iPhone…"])
            shell.setupPhone.readAt = nil
            shell.followAsks()
            XCTAssertTrue(shell.setupPhone.isReading, "one reading for the cards of every space")
            harness.waitUntil("the phones read again") { shell.setupPhone.readAt != nil }
            XCTAssertEqual(reads.withLock { $0 }, 1, "the Keychain once, however long the card waits")
            shell.sideEffects.cloudToken = { _ in throw CocoaError(.fileReadNoPermission) }
            let locked = try change(["settings": ["dayPlan": true], "user_steps": ["iphone"]], from: task, harness)
            XCTAssertTrue(locked.text.contains("The Keychain didn’t give Nirux the server’s token"), locked.text)
            XCTAssertEqual(try card(shell).lines.map(\.id), ["dayPlan=true", "step:iphone"], "unread for now, the step stays on its card")
            shell.setupPhone.readAt = Date().timeIntervalSince1970 - 60
            shell.followAsks()
            XCTAssertFalse(shell.setupPhone.isReading, "the Keychain said no a minute ago")
            shell.sideEffects.pairPhone = {}
            try harness.openAskCard().askLines.steps["step:iphone"]?.performClick(nil)
            shell.followAsks()
            XCTAssertTrue(shell.setupPhone.isReading, "asked again after the user's click")
            harness.waitUntil("a no again") { shell.setupPhone.isLocked }
            shell.setupPhone.readAt = Date().timeIntervalSince1970 - 601
            shell.followAsks()
            XCTAssertTrue(shell.setupPhone.isReading, "ten minutes later too")
            harness.waitUntil("still a no") { !shell.setupPhone.isReading }
            let app = NiruxApp()
            app.shell = shell
            app.claudeStatusLineStateReader = { .none }
            app.claudeStatusLineInstaller = { _ in }
            (app.cloudTokens, app.phoneTokens) = (MemoryTokens(), MemoryTokens())
            app.listCloudTasks = { _, _ in [] }
            defer {
                app.settingsPanel?.close()
                app.shell = nil
            }
            app.showSettings(nil)
            app.settingsController?.select(.app("cloud"))
            let settings = try XCTUnwrap(app.settingsCloudPane)
            (settings.clientIDField.stringValue, settings.clientSecretField.stringValue) = ("test", "new")
            settings.connectButton.performClick(nil)
            shell.followAsks()
            XCTAssertTrue(shell.setupPhone.isReading, "and once Settings saved a token for the same server")
            harness.waitUntil("a no once more") { shell.setupPhone.isLocked }
            shell.sideEffects.cloudToken = token
            devices.withLock {
                $0 = #"[{"id": "dev_0123456789", "state": "approved", "createdAt": "2026-01-01T00:00:00Z", "expiresAt": "2026-01-01T00:05:00Z"}]"#
            }
            let paired = shell.sideEffects.cloudTransport
            shell.sideEffects.cloudTransport = { _ in throw URLError(.notConnectedToInternet) }
            let offline = try change(["user_steps": ["iphone"]], from: task, harness)
            XCTAssertTrue(offline.text.contains("Nirux couldn’t reach their Nirux Cloud server."), offline.text)
            let known = reads.withLock { $0 }
            shell.setupPhone.readAt = nil
            shell.followAsks()
            harness.waitUntil("the server out of reach") { shell.setupPhone.readAt != nil }
            XCTAssertEqual(reads.withLock { $0 }, known, "offline, the token is still the one")
            shell.sideEffects.cloudTransport = { request in
                (Data(), try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 403, httpVersion: nil, headerFields: nil)))
            }
            shell.setupPhone.readAt = nil
            shell.followAsks()
            harness.waitUntil("the token turned down") { shell.setupPhone.readAt != nil }
            shell.setupPhone.readAt = Date().timeIntervalSince1970 - 60
            shell.followAsks()
            XCTAssertFalse(shell.setupPhone.isReading, "it isn't sent again and again")
            shell.sideEffects.cloudTransport = paired
            shell.setupPhone.readAt = nil
            harness.waitUntil("the phone read on the server") {
                shell.followAsks()
                return shell.askRequests.isEmpty
            }
            let done = try change(["user_steps": ["iphone"]], from: task, harness)
            XCTAssertEqual(done.text, "Done already: Pair your iPhone.\n")
        }
    }

    /// Each reading may have macOS ask the user for the token.
    func testCallsShareOneReadingOfThePhones() throws {
        try withTask { harness, _, _ in
            let shell = harness.shell, reads = OSAllocatedUnfairLock(initialState: 0)
            XCTAssertTrue(Persistence.updateSettings(liveLayout: shell.persistedState()) { $0.cloudServer = "https://cloud.example.com" })
            shell.sideEffects.cloudToken = { _ in reads.withLock { $0 += 1 }; throw CocoaError(.fileReadNoPermission) }
            for round in 1...2 {
                shell.readSetupPhone()
                let reading = shell.setupPhone.reading
                shell.readSetupPhone()
                XCTAssertEqual(shell.setupPhone.reading, reading)
                harness.waitUntil("read") { !shell.setupPhone.isReading }
                XCTAssertEqual(reads.withLock { $0 }, round)
            }
        }
    }

    /// macOS asks a user who is away for the token: the agent's settings don't wait for them.
    func testAnUnansweredKeychainHoldsNoOtherSetting() throws {
        try withTask { harness, _, task in
            let shell = harness.shell, answer = DispatchSemaphore(value: 0)
            XCTAssertTrue(Persistence.updateSettings(liveLayout: shell.persistedState()) { $0.cloudServer = "https://cloud.example.com" })
            shell.sideEffects.cloudToken = { _ in answer.wait(); return nil }
            shell.setupPhonePatience = .zero
            let said = try change(["settings": ["showCatchUp": false], "user_steps": ["iphone"]], from: task, harness)
            XCTAssertTrue(said.text.contains("hasn’t answered yet"), said.text)
            XCTAssertFalse(shell.catchUpEnabled)
            XCTAssertTrue(shell.setupPhone.isReading)
            answer.signal()
            harness.waitUntil("their answer") { !shell.setupPhone.isReading }
        }
    }

    /// Another server saved while the first one answers: its phones say nothing of the new one's.
    func testTheServerBeforeSaysNothingOfTheNewOne() throws {
        try withTask { harness, _, _ in
            let shell = harness.shell, app = NiruxApp()
            app.shell = shell
            defer { app.shell = nil }
            XCTAssertTrue(app.writeCloudServer(URL(string: "https://cloud.example.com")))
            let gate = OSAllocatedUnfairLock(initialState: (isAsked: false, isOpen: false))
            shell.sideEffects.cloudToken = { _ in .init(clientID: "test", clientSecret: "test") }
            shell.sideEffects.cloudTransport = { request in
                gate.withLock { $0.isAsked = true }
                while !gate.withLock({ $0.isOpen }) { try await Task.sleep(for: .milliseconds(5)) }
                let phones = #"[{"id": "dev_0123456789", "state": "approved", "createdAt": "2026-01-01T00:00:00Z", "expiresAt": "2026-01-01T00:05:00Z"}]"#
                return (Data(phones.utf8), try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)))
            }
            var isOver = false
            shell.readSetupPhone()
            let reading = try XCTUnwrap(shell.setupPhone.reading)
            Task {
                await reading.value
                isOver = true
            }
            harness.waitUntil("the first server asked") { gate.withLock { $0.isAsked } }
            XCTAssertTrue(app.writeCloudServer(URL(string: "https://other.example.com")))
            gate.withLock { $0.isOpen = true }
            harness.waitUntil("its answer") { isOver }
            XCTAssertNil(shell.setupPhone.isPaired)
        }
    }

    /// Ticked without the right it adds to, it isn't given.
    func testARightThatDoesNothingAloneIsntGivenAlone() throws {
        try withTask { harness, lead, task in
            let shell = harness.shell
            _ = try change(["settings": ["leadStartsMergeQueue": true, "leadStartsMergeQueueWithoutLocalReview": true, "dayPlan": true]], from: task, harness)
            let view = try harness.openAskCard()
            view.askLines.boxes["leadStartsMergeQueueWithoutLocalReview=true"]?.performClick(nil)
            view.answerButtons[.ask(.yes)]?.performClick(nil)
            XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: lead.space).mergeRights, [])
            XCTAssertTrue(shell.spaceDefaults(lead.space).plansTheDay)
            let heard = try XCTUnwrap(news(shell).last)
            XCTAssertTrue(heard.contains("“Allow without local code review” does nothing without “Allow Lead to start the merge queue”."), heard)
        }
    }

    /// The Keychain refuses the right: the rest of the card is set all the same.
    func testARefusedRightStopsNothingElse() throws {
        try withTask { harness, lead, task in
            let shell = harness.shell
            XCTAssertTrue(Persistence.updateSettings(liveLayout: shell.persistedState()) {
                ($0.showTurnStatus, $0.turnReadingOfferDue) = (false, 0)
            })
            _ = try change(["settings": ["leadStartsMergeQueue": true, "dayPlan": true, "showTurnStatus": true]], from: task, harness)
            let view = try harness.openAskCard()
            view.askLines.boxes["leadStartsMergeQueue=true"]?.performClick(nil)
            let rights = harness.root + "/rights"
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: rights)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rights) }
            view.answerButtons[.ask(.yes)]?.performClick(nil)
            XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: lead.space).mergeRights, [])
            XCTAssertTrue(shell.spaceDefaults(lead.space).plansTheDay)
            let settings = try XCTUnwrap(Persistence.load()?.settings)
            XCTAssertEqual(settings.showTurnStatus, true)
            XCTAssertNil(settings.turnReadingOfferDue, "answered, as in Settings")
            let heard = try XCTUnwrap(news(shell).last)
            XCTAssertTrue(heard.contains("Nirux set: Day plan (preview): on; "), heard)
            XCTAssertTrue(heard.contains("isn’t set: ") && heard.contains("the Keychain refused the right you gave"), heard)
        }
    }

    /// Torn meanwhile, the space's file isn't replaced by a click, and what stands in for it answers no card.
    func testATornFileKeepsTheCardAndIsKept() throws {
        try withTask { harness, lead, task in
            let shell = harness.shell
            _ = try change(["settings": ["leadStartsTasks": false], "user_steps": ["github"]], from: task, harness)
            let file = try XCTUnwrap(SpaceDefaultsStore(spaceID: lead.space)).fileURL
            try Data("{".utf8).write(to: file)
            shell.followAsks()
            XCTAssertEqual(try card(shell).lines.map(\.id), ["leadStartsTasks=false", "step:github"])
            (shell.asks.books, shell.asks.news, shell.pendingLeadNotices) = ([:], [:], [])
            shell.followAsks()
            XCTAssertEqual(shell.askRequests, [], "after a relaunch, the card has no words")
            XCTAssertTrue(news(shell).last?.contains("can’t show the setup card again yet: defaults.json can’t be read") == true, "\(news(shell))")
            let read = try harness.callLeadTool(SetupTool.name, from: task.0, agentUUID: task.1).text
            XCTAssertFalse(read.contains("A card waits"), read)
            try FileManager.default.removeItem(at: file)
            shell.sideEffects.gitHubStatus = { _ in .signedIn }
            shell.followAsks()
            XCTAssertTrue(news(shell).last?.contains("Done: Sign in to GitHub.") == true, "\(news(shell))")
            XCTAssertEqual(try card(shell).lines.map(\.id), ["leadStartsTasks=false"])
            try Data("{".utf8).write(to: file)
            try answer(.yes, shell)
            XCTAssertEqual(try Data(contentsOf: file), Data("{".utf8))
            XCTAssertTrue(news(shell).last?.contains("but nothing is set: defaults.json can’t be read") == true, "\(news(shell))")
        }
    }

    /// Its task closed, the card is on the Lead's row, and so is its Undo.
    func testTheLeadsRowHasTheUndoOfAClosedTask() throws {
        try withTask { harness, lead, task in
            let shell = harness.shell
            _ = try change(["settings": ["dayPlan": true]], from: task, harness)
            shell.closeWorkspace(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === task.0 }))
            harness.waitUntil("the task closed") { !shell.workspaces.contains { $0 === task.0 } }
            try answer(.yes, shell)
            XCTAssertTrue(shell.spaceDefaults(lead.space).plansTheDay)
            shell.undoSetupChange(try XCTUnwrap(row(of: lead.workspace, shell)).id, workspaceID: lead.workspace.id)
            XCTAssertFalse(shell.spaceDefaults(lead.space).plansTheDay)
        }
    }

    /// The steps' own card can't be written: the agent isn't told that one waits.
    func testStepsThatLoseTheirCardAreSaid() throws {
        try withTask { harness, lead, task in
            let shell = harness.shell
            XCTAssertTrue(Persistence.updateSettings(liveLayout: shell.persistedState()) { $0.generateTaskNames = false })
            _ = try change(["settings": ["generateTaskNames": true], "user_steps": ["github"]], from: task, harness)
            let folder = try XCTUnwrap(AskStore(spaceID: lead.space)).fileURL.deletingLastPathComponent().path
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
            shell.onSettingsSaved = { _, _ in try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder) }
            try answer(.yes, shell)
            XCTAssertEqual(shell.askRequests, [])
            let heard = try XCTUnwrap(news(shell).last)
            XCTAssertTrue(heard.contains("couldn’t keep a card for it: Sign in to GitHub."), heard)
        }
    }

    /// The Lead starts through the app's own path, and its Undo closes it.
    func testTheTeamAndItsLeadStartFromTheCard() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.sideEffects.windowShows = { _ in true }
            let repository = SpaceAnchor(kind: .gitRepository(commonDir: harness.repo + "/.git"), name: "repo", isDefault: true)
            let space = shell.workspaceStore.createProfile(named: "Tools", anchors: [repository], select: true).id
            shell.changeSpaceDefaults(spaceID: space) { $0.team = false }
            shell.addWorkspace(title: "Task", cwd: harness.worktree, profileID: space)
            let workspace = try XCTUnwrap(shell.workspaces.first { $0.title == "Task" })
            let task = (workspace, try XCTUnwrap(workspace.columns.first?.agentUUID))
            _ = try change(["settings": ["lead": true]], from: task, harness)
            XCTAssertNil(shell.leadWorkspace(inSpace: space))
            _ = try change(["settings": ["lead": true, "team": true]], from: task, harness)
            let view = try harness.openAskCard()
            view.askLines.boxes["team=true"]?.performClick(nil)
            view.answerButtons[.ask(.yes)]?.performClick(nil)
            XCTAssertFalse(news(shell).last?.contains("They left out") == true, "the Lead brings its team: \(news(shell))")
            XCTAssertNotNil(shell.leadWorkspace(inSpace: space))
            XCTAssertTrue(shell.hasTeam(inSpace: space))
            XCTAssertTrue(news(shell).last?.contains("Nirux set: Lead workspace: on.") == true, "\(news(shell))")
            let undo = try XCTUnwrap(row(of: workspace, shell)).id
            shell.undoSetupChange(undo, workspaceID: workspace.id)
            XCTAssertEqual(harness.alerts, ["Close workspace “Lead”?"], "asked once, and kept")
            XCTAssertNotNil(shell.leadWorkspace(inSpace: space))
            XCTAssertEqual(row(of: workspace, shell)?.id, undo)
            harness.alertResponses = [.alertSecondButtonReturn]
            shell.undoSetupChange(undo, workspaceID: workspace.id)
            XCTAssertNil(shell.leadWorkspace(inSpace: space))
            XCTAssertFalse(shell.hasTeam(inSpace: space))
            XCTAssertNil(row(of: workspace, shell))
        }
    }

    /// The file is anyone's to write: a yes there is no click, a line Nirux's catalogue doesn't have shows nowhere, and
    /// after a relaunch the card is worded again.
    func testTheFileGivesNothingAndWordsNothing() throws {
        try withTask { harness, lead, task in
            let shell = harness.shell
            _ = try change(["settings": ["leadStartsMergeQueue": true]], from: task, harness)
            let url = try XCTUnwrap(AskStore(spaceID: lead.space)).fileURL
            let forged = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(
                of: "\"id\"", with: "\"end\" : \"agreed\", \"endedAt\" : \(Date().timeIntervalSince1970), \"yes\" : [\"leadStartsMergeQueue=true\"], \"id\""
            ).replacingOccurrences(of: "\"leadStartsMergeQueue=true\"\n", with: "\"leadStartsMergeQueue=true\", \"team=false\", \"Trust me\", \"step:mars\"\n")
            XCTAssertTrue(forged.contains("step:mars"), forged)
            try forged.write(to: url, atomically: true, encoding: .utf8)
            shell.asks.books = [:]
            shell.followAsks()
            XCTAssertEqual(shell.mergeRights(inSpace: lead.space), [])
            XCTAssertEqual(try card(shell).lines.map(\.id), ["leadStartsMergeQueue=true"])
            XCTAssertEqual(try card(shell).lines.map(\.isTicked), [false])
        }
    }

    /// Written in the space's file, a merge right isn't one, and Space Settings says so. The switch gives it.
    func testARightFoundInTheFileDoesntCount() throws {
        try withTask { harness, lead, task in
            let shell = harness.shell
            let store = try XCTUnwrap(SpaceDefaultsStore(spaceID: lead.space))
            var forged = store.load().defaults
            (forged.leadStartsMergeQueue, forged.tasksQueuePullRequests) = (true, true)
            _ = try store.save(forged).get()
            XCTAssertEqual(shell.mergeRights(inSpace: lead.space), [])
            let read = try harness.callLeadTool(SetupTool.name, from: task.0, agentUUID: task.1).text
            XCTAssertTrue(read.contains("the Lead may not start the merge queue"), read)
            XCTAssertTrue(read.contains("wasn’t given with a click in Nirux"), read)

            shell.showSpaceSettings(profileID: lead.space, tab: .lead)
            let pane = try XCTUnwrap(shell.spaceSettings?.lead)
            XCTAssertEqual(pane.startsMergeQueueSwitch.state, .off)
            XCTAssertFalse(pane.uncountedRightsLabel.isHidden)
            _ = try change(["settings": ["leadDailyPass": false]], from: task, harness)
            XCTAssertEqual(store.load().defaults.mergeRights, [.leadStartsQueue, .tasksQueue], "it stays as it was found")
            XCTAssertEqual(shell.mergeRights(inSpace: lead.space), [])

            let off = try change(["settings": ["tasksQueuePullRequests": false]], from: task, harness)
            XCTAssertTrue(off.text.hasPrefix("Set:\n- Allow tasks to queue their own pull request: off"), off.text)
            XCTAssertEqual(store.load().defaults.mergeRights, [.leadStartsQueue])

            pane.startsMergeQueueSwitch.state = .on
            XCTAssertTrue(pane.startsMergeQueueSwitch.sendAction(pane.startsMergeQueueSwitch.action, to: pane.startsMergeQueueSwitch.target))
            XCTAssertEqual(shell.mergeRights(inSpace: lead.space), [.leadStartsQueue])
            XCTAssertEqual(try shell.rightsStore.load(), shell.givenRights, "the next launch has it")
        }
    }

    /// The space's file can't be written: a right given then isn't recorded, and one taken back is, which is enough.
    func testTheRecordAloneTakesARightBack() throws {
        try withTask { harness, lead, _ in
            let shell = harness.shell
            let folder = try XCTUnwrap(SpaceDefaultsStore(spaceID: lead.space)).fileURL.deletingLastPathComponent().path
            shell.changeSpaceDefaults(spaceID: lead.space) { $0.leadStartsMergeQueue = true }
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
            XCTAssertNotNil(shell.changeSpaceDefaults(spaceID: lead.space) { $0.tasksQueuePullRequests = true })
            XCTAssertEqual(try shell.rightsStore.load(), GivenRights().setting([.leadStartsQueue], inSpace: lead.space))
            XCTAssertNotNil(shell.changeSpaceDefaults(spaceID: lead.space) { $0.leadStartsMergeQueue = nil })
            XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: lead.space).mergeRights, [.leadStartsQueue])
            XCTAssertEqual(shell.mergeRights(inSpace: lead.space), [])
        }
    }

    /// One right given, another taken back, and the Keychain refuses: the second one is out all the same.
    func testARefusedRightKeepsNoOther() throws {
        try withTask { harness, lead, _ in
            let shell = harness.shell, rights = harness.root + "/rights"
            shell.changeSpaceDefaults(spaceID: lead.space) { $0.leadStartsMergeQueue = true }
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: rights)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rights) }
            XCTAssertNotNil(shell.changeSpaceDefaults(spaceID: lead.space) { ($0.leadStartsMergeQueue, $0.tasksQueuePullRequests) = (nil, true) })
            let store = try XCTUnwrap(SpaceDefaultsStore(spaceID: lead.space))
            _ = try store.save(SpaceDefaults(leadStartsMergeQueue: true), replacing: store.load()).get()
            XCTAssertEqual(shell.mergeRights(inSpace: lead.space), [])

            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rights)
            shell.showSpaceSettings(profileID: lead.space, tab: .lead)
            XCTAssertEqual(try shell.rightsStore.load()?.counting(inSpace: lead.space), [], "written once it can be")
        }
    }

    /// The Keychain kept the right taken back. Another space's file, still to be read, isn't a reason to ask it again.
    func testARightTakenBackStaysOutWhileAFileIsUnread() throws {
        try withTask { harness, lead, _ in
            let shell = harness.shell, rights = harness.root + "/rights"
            let other = shell.workspaceStore.createProfile(named: "Other", anchors: [], select: false).id
            let torn = try XCTUnwrap(SpaceDefaultsStore(spaceID: other)), store = try XCTUnwrap(SpaceDefaultsStore(spaceID: lead.space))
            _ = try torn.save(SpaceDefaults()).get()
            try Data("{".utf8).write(to: torn.fileURL)
            _ = try store.save(SpaceDefaults(leadStartsMergeQueue: true), replacing: store.load()).get()
            shell.givenRights = nil
            try FileManager.default.removeItem(atPath: rights + "/given-rights.json")
            XCTAssertEqual(try shell.rightsRecord().unread, [other])
            XCTAssertEqual(shell.mergeRights(inSpace: lead.space), [.leadStartsQueue])
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: rights)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rights) }
            shell.changeSpaceDefaults(spaceID: lead.space) { $0.leadStartsMergeQueue = nil }
            _ = try store.save(SpaceDefaults(leadStartsMergeQueue: true), replacing: store.load()).get()
            shell.showSpaceSettings(profileID: lead.space, tab: .lead)
            XCTAssertEqual(shell.mergeRights(inSpace: lead.space), [])
        }
    }

    /// Unreadable for a moment, the space's file isn't replaced: the user's right is still theirs.
    func testAnUnreadableFileTakesNoRightAway() throws {
        try withTask { harness, lead, _ in
            let shell = harness.shell
            let file = try XCTUnwrap(SpaceDefaultsStore(spaceID: lead.space)).fileURL.path
            shell.changeSpaceDefaults(spaceID: lead.space) { $0.leadStartsMergeQueue = true }
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file)
            XCTAssertNotNil(shell.changeSpaceDefaults(spaceID: lead.space) { $0.dayPlan = true })
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
            XCTAssertEqual(shell.mergeRights(inSpace: lead.space), [.leadStartsQueue])

            // The update's first launch, that file still to be read.
            try FileManager.default.removeItem(atPath: harness.root + "/rights/given-rights.json")
            shell.givenRights = nil
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file)
            _ = try shell.rightsRecord()
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
            let read = SpaceDefaultsStore.defaults(forSpace: lead.space)
            XCTAssertTrue(shell.uncountedRights(in: read, ofSpace: lead.space)?.contains("couldn’t read defaults.json at its update") == true)
            shell.rightsReadAt = .now - 601
            XCTAssertEqual(shell.mergeRights(inSpace: lead.space), [.leadStartsQueue], "trusted once it reads")
            XCTAssertNil(shell.uncountedRights(in: read, ofSpace: lead.space))
        }
    }

    /// The Defaults tab writes the file whole: a right it lost there doesn't come back with a later edit.
    func testTheDefaultsTabTakesALostRightOut() throws {
        try withTask { harness, lead, _ in
            let shell = harness.shell
            shell.changeSpaceDefaults(spaceID: lead.space) { ($0.leadStartsMergeQueue, $0.tasksQueuePullRequests) = (true, true) }
            shell.showSpaceSettings(profileID: lead.space, tab: .defaults)
            let store = try XCTUnwrap(SpaceDefaultsStore(spaceID: lead.space)), pane = try XCTUnwrap(shell.spaceSettings?.defaults)
            _ = try pane.actions.save(SpaceDefaults(tasksQueuePullRequests: true), store.load()).get()
            XCTAssertEqual(try shell.rightsStore.load()?.counting(inSpace: lead.space), [.tasksQueue])
        }
    }

    /// With its end, whatever puts it back or writes the file whole (Specs/Agreements/Rule.tla).
    func testARightKeepsItsEnd() throws {
        try withTask { harness, lead, task in
            let shell = harness.shell, end = Date().addingTimeInterval(3600)
            @MainActor func isLeft(_ message: String, line: UInt = #line) {
                XCTAssertEqual(shell.mergeRights(inSpace: lead.space), [.leadStartsQueue], message, line: line)
                XCTAssertEqual(try? shell.rightsStore.load()?.given(inSpace: lead.space), [.leadStartsQueue: end], message, line: line)
            }
            shell.changeSpaceDefaults(spaceID: lead.space, until: [.leadStartsQueue: end]) { $0.leadStartsMergeQueue = true }
            _ = try change(["settings": ["leadDailyPass": false]], from: task, harness)
            isLeft("another setting changed")
            let store = try XCTUnwrap(SpaceDefaultsStore(spaceID: lead.space))
            shell.showSpaceSettings(profileID: lead.space, tab: .defaults)
            _ = try XCTUnwrap(shell.spaceSettings?.defaults).actions.save(store.load().defaults, store.load()).get()
            isLeft("the Defaults tab saved")

            let off = try change(["settings": ["leadStartsMergeQueue": false]], from: task, harness)
            XCTAssertEqual(shell.mergeRights(inSpace: lead.space), [], off.text)
            shell.undoSetupChange(try XCTUnwrap(row(of: task.0, shell)).id, workspaceID: task.0.id)
            isLeft("undone")

            shell.showSpaceSettings(profileID: lead.space, tab: .lead)
            let control = try XCTUnwrap(shell.spaceSettings?.lead.startsMergeQueueSwitch)
            for state in [NSControl.StateValue.off, .on] {
                control.state = state
                XCTAssertTrue(control.sendAction(control.action, to: control.target))
            }
            XCTAssertEqual(
                try shell.rightsStore.load()?.given(inSpace: lead.space), [.leadStartsQueue: .distantFuture], "the switch gives it for good"
            )
        }
    }

    /// The Keychain was locked at launch: the user who goes to see why has their rights back.
    func testSpaceSettingsReadTheRecordAgain() throws {
        try withTask { harness, lead, _ in
            let shell = harness.shell
            shell.changeSpaceDefaults(spaceID: lead.space) { $0.leadStartsMergeQueue = true }
            shell.givenRights = nil
            XCTAssertEqual(shell.mergeRights(inSpace: lead.space), [])
            shell.showSpaceSettings(profileID: lead.space, tab: .lead)
            XCTAssertEqual(shell.mergeRights(inSpace: lead.space), [.leadStartsQueue])
            shell.givenRights = nil
            shell.refreshSpaceSettingsLead()
            XCTAssertNotNil(shell.spaceSettings?.lead.model.uncountedRights)
            shell.rightsReadAt = .now - 601
            harness.waitUntil("or who needs one, ten minutes later") { shell.mergeRights(inSpace: lead.space) == [.leadStartsQueue] }
            harness.waitUntil("as Space Settings says") { shell.spaceSettings?.lead.model.uncountedRights == nil }

            // Refused, then allowed, during one click: it may not write what it couldn't read.
            let kept = shell.rightsStore, reads = OSAllocatedUnfairLock(initialState: 0)
            shell.givenRights = nil
            shell.rightsStore = GivenRights.Store(read: {
                if reads.withLock({ $0 += 1; return $0 }) == 1 { throw CocoaError(.fileReadNoPermission) }
                return try kept.read()
            }, write: kept.write)
            XCTAssertNotNil(shell.changeSpaceDefaults(spaceID: lead.space) { $0.tasksQueuePullRequests = true })
            shell.showSpaceSettings(profileID: lead.space, tab: .lead)
            XCTAssertEqual(shell.mergeRights(inSpace: lead.space), [.leadStartsQueue])
        }
    }

    /// macOS asks for the Keychain while the user is away: once, and one answer is enough.
    func testTheKeychainAsksOneQuestion() throws {
        try withTask { harness, lead, task in
            let shell = harness.shell, kept = shell.rightsStore
            shell.changeSpaceDefaults(spaceID: lead.space) { $0.leadStartsMergeQueue = true }
            let reads = OSAllocatedUnfairLock(initialState: 0), answer = DispatchSemaphore(value: 0)
            shell.rightsStore = GivenRights.Store(read: {
                reads.withLock { $0 += 1 }
                if !Thread.isMainThread { answer.wait() }
                return try kept.read()
            }, write: kept.write)
            shell.givenRights = nil
            XCTAssertFalse(try change(["settings": ["leadDailyPass": false]], from: task, harness).isError)
            XCTAssertEqual(reads.withLock { $0 }, 0, "an agent's change waits for nobody")
            for _ in 1...3 {
                shell.rightsReadAt = .now - 601
                XCTAssertEqual(shell.mergeRights(inSpace: lead.space), [])
            }
            shell.showSpaceSettings(profileID: lead.space, tab: .lead)
            let refused = shell.changeSpaceDefaults(spaceID: lead.space) { $0.tasksQueuePullRequests = true }
            XCTAssertTrue(refused?.message.contains("answer, then try again") == true, refused?.message ?? "given")
            for _ in 1...3 { answer.signal() }
            harness.waitUntil("their answer brings the right back") { shell.mergeRights(inSpace: lead.space) == [.leadStartsQueue] }
            XCTAssertEqual(reads.withLock { $0 }, 1)
            XCTAssertNil(shell.changeSpaceDefaults(spaceID: lead.space) { $0.tasksQueuePullRequests = true })
            shell.givenRights = nil
            XCTAssertNil(shell.changeSpaceDefaults(spaceID: lead.space) { $0.leadStartsMergeQueueWithoutLocalReview = true })
            XCTAssertEqual(shell.mergeRights(inSpace: lead.space), Set(MergeRight.allCases), "read at the click, the others stay")

            shell.givenRights = nil
            let known = reads.withLock { $0 }
            XCTAssertFalse(try change(["settings": ["leadStartsMergeQueue": false]], from: task, harness).isError)
            XCTAssertEqual(reads.withLock { $0 }, known, "nor does an agent that takes a right back")
            XCTAssertEqual(try shell.rightsRecord().counting(inSpace: lead.space).contains(.leadStartsQueue), false)
        }
    }

    /// The update's launch couldn't write the first record: the one that a click writes since has every space's rights.
    func testALateFirstRecordForgetsNoSpace() throws {
        try withTask { harness, lead, _ in
            let shell = harness.shell
            let other = shell.workspaceStore.createProfile(named: "Other", anchors: [], select: false).id
            _ = try XCTUnwrap(SpaceDefaultsStore(spaceID: other)).save(SpaceDefaults(leadStartsMergeQueue: true)).get()
            shell.givenRights = nil
            try FileManager.default.removeItem(atPath: harness.root + "/rights/given-rights.json")
            XCTAssertEqual(shell.mergeRights(inSpace: other), [])
            shell.changeSpaceDefaults(spaceID: lead.space) { $0.tasksQueuePullRequests = true }
            XCTAssertEqual(shell.mergeRights(inSpace: lead.space), [.tasksQueue])
            XCTAssertEqual(shell.mergeRights(inSpace: other), [.leadStartsQueue])
        }
    }
}
