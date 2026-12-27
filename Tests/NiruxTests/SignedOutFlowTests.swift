import AppKit
import UserNotifications
import XCTest
@testable import Nirux

/// Claude signed out: one alert for all its agents, which go on once the
/// user signed in (NiruxShellView+SignedOut). Their Claudes are stand-ins
/// that draw a prompt box, or a sign-in menu.
@MainActor
final class SignedOutFlowTests: XCTestCase {
    private static let rule = String(repeating: "─", count: 30) + "\r\n"
    private static let clear = "\u{1B}[2J\u{1B}[H"
    private static let prompt = clear + "● Signed out\r\n\r\n" + rule + "❯\u{A0}\r\n" + rule + "  ⏸ manual mode on"
    private static let menu = clear + rule + " Select login method:\r\n ❯ 1. Claude account\r\n   2. Console\r\n"

    @MainActor
    private struct Agent {
        let task: WorkspaceState
        let column: ColumnState
        let pty: PtySession
        let printer: AgentPrinter
        let claude: ForegroundProcess

        var wentOn: Bool { pty.agentTurnFailure?.resumeSentAt != nil }

        func hear(_ name: AgentHookEvent.Name, notification: String? = nil, error: String? = nil, agentID: String? = nil, isUserFocused: Bool = false) {
            AgentHookCenter.shared.apply(
                AgentHookEvent(kind: .claude, name: name, sessionID: "s", emitterProcess: claude.instance, agentID: agentID,
                               notificationType: notification, errorKind: error, timestamp: Date().timeIntervalSince1970),
                to: .init(workspace: task, column: column, columnIndex: 0, isUserFocused: isUserFocused, approvalHold: .never)
            )
        }

        func fail(_ error: String = "authentication_failed") {
            hear(.userPromptSubmit)
            hear(.stopFailure, error: error)
        }

        func show(_ screen: String, _ harness: UIFlowHarness) throws {
            try printer.say(screen)
            let isPrompt = screen == SignedOutFlowTests.prompt
            harness.waitUntil("its screen") { printer.hasSaidAll && pty.promptShows(nil, of: claude) == isPrompt }
        }
    }

    /// The banners posted, and how often they were taken away.
    private final class Banners {
        var posted: [UNNotificationRequest] = []
        var withdrawn = 0
        var titles: [String] { posted.map(\.content.title) }
    }

    private func run(_ body: (UIFlowHarness, Banners) throws -> Void) throws {
        try UIFlowHarness.run { harness in
            let (hooks, notifier, banners, shell) = (AgentHookCenter.shared, NiruxNotifier.shared, Banners(), harness.shell)
            let (deliver, withdraw, isAvailable) = (notifier.deliver, notifier.withdraw, notifier.isAvailable)
            defer {
                (hooks.onSignedOut, hooks.onSignedIn) = (nil, nil)
                (notifier.deliver, notifier.withdraw, notifier.isAvailable) = (deliver, withdraw, isAvailable)
            }
            hooks.onSignedOut = { shell.agentSignedOut(in: $0, column: $1, alerts: $2) }
            hooks.onSignedIn = { shell.claudeSignedIn(at: $0) }
            notifier.isAvailable = true
            notifier.deliver = { banners.posted.append($0) }
            notifier.withdraw = { _ in banners.withdrawn += 1 }
            shell.sideEffects.isScreenOn = { true }
            shell.sideEffects.askNetwork = { .answers }
            try body(harness, banners)
        }
    }

    private func agent(_ title: String, onNiruxLogin: Bool = true, in harness: UIFlowHarness) throws -> Agent {
        let folder = harness.home + "/Nirux Tasks/" + title
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        if !harness.shell.workspaces.contains(where: { $0.title == title }) {
            harness.shell.addWorkspace(title: title, cwd: folder, profileID: WorkspaceProfile.defaultID, taskFolder: folder)
        }
        let task = try XCTUnwrap(harness.shell.workspaces.first { $0.title == title })
        let printer = AgentPrinter(folder: try temporaryFolder("nirux-signed-out"))
        let agentUUID = UUID().uuidString
        task.addColumn(command: try printer.command(named: "claude", printing: Self.prompt), agentUUID: agentUUID, cwd: folder)
        let column = try XCTUnwrap(task.columns.first { $0.agentUUID == agentUUID })
        let pty = try XCTUnwrap(column.pty)
        pty.offerSettleTime = 0
        harness.shell.relayout(animated: false)
        harness.waitUntil("its claude") {
            pty.foregroundProcess(snapshot: harness.shownReading()).map { $0.name == "claude" && pty.promptShows(nil, of: $0) } == true
        }
        let claude = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot()))
        column.noteClaudeAccount(onNiruxAccount: onNiruxLogin, of: claude.instance, cwd: folder)
        return Agent(task: task, column: column, pty: pty, printer: printer, claude: claude)
    }

    private func check(_ nth: Double, since start: TimeInterval, _ harness: UIFlowHarness) {
        harness.shell.resumeCutTurns(snapshot: ProcessSnapshot(), now: start + nth * 1.5 * NiruxShellView.cutTurnSpacing)
        harness.waitUntil("the check over") { !harness.shell.cutTurnPace.isAsking }
    }

    func testOneAlertCountsTheTasksASignOutStopped() throws {
        try run { harness, banners in
            let agents = try ["Taxes", "Moving", "Garden"].map { try agent($0, in: harness) }
            for agent in agents { agent.fail() }
            XCTAssertEqual(banners.titles, [1, 2, 3].map(NiruxShellView.signedOutTitle))
            XCTAssertEqual(Set(banners.posted.map(\.identifier)).count, 1, "each in the last one's place")
            XCTAssertEqual(banners.posted.map { $0.content.sound != nil }, [true, false, false])
            XCTAssertEqual(agents.map { $0.task.notification != nil }, [true, false, false], "one flag, one on the Dock")

            agents[0].hear(.notification, notification: "auth_success")
            XCTAssertEqual(banners.withdrawn, 1)
            agents[1].fail()
            XCTAssertEqual(banners.titles.last, NiruxShellView.signedOutTitle(tasks: 1), "another sign-out")
            XCTAssertNotNil(banners.posted.last?.content.sound)
            XCTAssertNotNil(agents[1].task.notification)

            // The user watches the first one stop.
            agents[1].hear(.notification, notification: "auth_success")
            agents[2].hear(.userPromptSubmit)
            agents[2].hear(.stopFailure, error: "authentication_failed", isUserFocused: true)
            agents[0].fail()
            XCTAssertEqual(banners.titles.last, NiruxShellView.signedOutTitle(tasks: 2))
            XCTAssertNotNil(banners.posted.last?.content.sound)

            // Other alerts stay their own.
            var alerts = 0
            agents[2].column.onAgentAttention = { _ in alerts += 1 }
            agents[2].hear(.notification, notification: "permission_prompt", agentID: "sub")
            XCTAssertEqual(alerts, 1)
        }
    }

    /// The user signed in outside Nirux, and watches the first one stop.
    func testASignOutAfterOneWhoseAgentsAreGoneAlertsAgain() throws {
        try run { harness, banners in
            let (gone, watched, other) = (try agent("Taxes", in: harness), try agent("Moving", in: harness), try agent("Garden", in: harness))
            gone.fail()
            gone.task.isInactive = true
            watched.hear(.userPromptSubmit)
            watched.hear(.stopFailure, error: "authentication_failed", isUserFocused: true)
            other.fail()
            XCTAssertEqual(banners.titles.last, NiruxShellView.signedOutTitle(tasks: 2))
            XCTAssertNotNil(banners.posted.last?.content.sound)
            XCTAssertNotNil(other.task.notification)
        }
    }

    func testTwoAgentsOfOneTaskAlertOnce() throws {
        try run { harness, banners in
            let first = try agent("Taxes", in: harness), second = try agent("Taxes", in: harness)
            XCTAssertTrue(first.task === second.task)
            for agent in [first, second] { agent.fail() }
            XCTAssertEqual(banners.posted.map { $0.content.sound != nil }, [true, false])
            XCTAssertEqual(banners.titles.last, NiruxShellView.signedOutTitle(tasks: 1))
        }
    }

    /// A process table that couldn't be read hides no one.
    func testASignInCountsWithoutTheProcessTable() throws {
        try run { harness, banners in
            let agents = [try agent("Taxes", in: harness), try agent("Moving", in: harness)]
            harness.shell.readsProcesses = { ProcessSnapshot(entries: []) }
            for agent in agents { agent.fail() }
            XCTAssertEqual(banners.titles.last, NiruxShellView.signedOutTitle(tasks: 2))
            agents[0].hear(.notification, notification: "auth_success")
            XCTAssertTrue(agents.allSatisfy(\.pty.waitsToGoOn))
        }
    }

    /// Its own key or another folder's login: this sign-out isn't its.
    func testAnAgentOnAnotherLoginAlertsForItself() throws {
        try run { harness, banners in
            let own = try agent("Taxes", onNiruxLogin: false, in: harness), other = try agent("Moving", in: harness)
            var alerts = 0
            own.column.onAgentAttention = { _ in alerts += 1 }
            own.fail()
            XCTAssertEqual(alerts, 1)
            XCTAssertEqual(banners.titles, [])
            other.fail()
            XCTAssertEqual(banners.titles, [NiruxShellView.signedOutTitle(tasks: 1)])
            other.hear(.notification, notification: "auth_success")
            own.hear(.notification, notification: "auth_success")
            XCTAssertFalse(own.pty.waitsToGoOn)
            XCTAssertTrue(other.pty.waitsToGoOn)

            own.column.noteClaudeAccount(onNiruxAccount: true, of: other.claude.instance, emitter: own.claude.instance, cwd: nil)
            XCTAssertTrue(own.column.failedSignedOut, "under its launcher")
        }
    }

    func testTheyAllGoOnOnceTheUserSignedInAndNeverInASignInMenu() throws {
        try run { harness, _ in
            let signsIn = try agent("Taxes", in: harness), waits = try agent("Moving", in: harness), start = Date().timeIntervalSince1970
            for agent in [signsIn, waits] { agent.fail() }
            check(1, since: start, harness)
            XCTAssertFalse(signsIn.wentOn || waits.wentOn, "still signed out")

            try waits.show(Self.menu, harness)
            signsIn.pty.sendRaw("/login\r")
            signsIn.hear(.notification, notification: "auth_success")
            signsIn.pty.sendRaw("\r")
            for nth in [2.0, 3] { check(nth, since: start, harness) }
            XCTAssertTrue(signsIn.wentOn, "its /login left nothing at its prompt")
            XCTAssertFalse(waits.wentOn, "a menu")
            XCTAssertEqual(refusal(waits), .notAtPrompt, "nor on a click")
            XCTAssertEqual(waits.printer.received, "")
            try waits.show(Self.prompt, harness)
            check(4, since: start, harness)
            XCTAssertTrue(waits.wentOn)
            harness.waitUntil("continue typed") { waits.printer.received.contains("continue") }
        }
    }

    /// Unlike after a sleep: no newer sleep to wait for, and Esc leaves a sign-in menu.
    func testASecondSignInSendsATurnOnAgainWhateverTheSleepOrAnEsc() throws {
        try run { harness, _ in
            let agent = try agent("Taxes", in: harness), start = Date().timeIntervalSince1970
            harness.shell.sideEffects.sleptAt = { 0 }
            for nth in [1.0, 2] {
                agent.fail()
                agent.pty.sendRaw("\u{1B}")
                agent.hear(.notification, notification: "auth_success")
                check(nth, since: start, harness)
                XCTAssertTrue(agent.wentOn, "sign-in \(nth)")
            }
        }
    }

    /// Signed in outside Nirux: the first of them the user sends on says it.
    func testOneThatWorksAgainSaysTheUserSignedIn() throws {
        try run { harness, banners in
            let (tried, failed) = (try agent("Taxes", in: harness), try agent("Garden", in: harness))
            let works = try agent("Moving", in: harness), start = Date().timeIntervalSince1970
            for agent in [tried, failed] { agent.fail() }
            works.hear(.userPromptSubmit)
            works.hear(.stop)
            check(1, since: start, harness)
            XCTAssertFalse(failed.wentOn, "it may still hold the login the others lost")

            tried.fail()
            XCTAssertFalse(failed.pty.waitsToGoOn, "still signed out")
            tried.hear(.userPromptSubmit)
            tried.hear(.stop)
            check(2, since: start, harness)
            XCTAssertTrue(failed.wentOn)

            failed.fail()
            let withdrawn = banners.withdrawn
            tried.hear(.userPromptSubmit)
            tried.hear(.stop)
            XCTAssertEqual(banners.withdrawn, withdrawn, "it said so once")

            // Its turn began before the other failed.
            tried.fail()
            tried.hear(.userPromptSubmit)
            failed.fail()
            tried.hear(.stop)
            XCTAssertFalse(failed.pty.waitsToGoOn)
            XCTAssertEqual(banners.withdrawn, withdrawn, "one still stands stopped")

            // Tried too soon, then again.
            tried.fail()
            tried.hear(.userPromptSubmit)
            tried.hear(.stopFailure, error: "server_error")
            failed.fail()
            tried.hear(.userPromptSubmit)
            tried.hear(.stop)
            XCTAssertTrue(failed.pty.waitsToGoOn)

            // Its turn began before the one that says it, and failed since.
            tried.fail()
            failed.hear(.userPromptSubmit)
            tried.hear(.userPromptSubmit)
            failed.hear(.stopFailure, error: "authentication_failed")
            tried.hear(.stop)
            XCTAssertTrue(failed.pty.waitsToGoOn)
        }
    }

    func testAClaudeGoneHoldsNoAlertUp() throws {
        try run { harness, banners in
            let (tried, gone) = (try agent("Taxes", in: harness), try agent("Moving", in: harness))
            tried.fail()
            tried.hear(.userPromptSubmit)
            gone.fail()
            harness.shell.readsProcesses = { ProcessSnapshot(entries: [
                .init(pid: 1, parentPID: 0, processGroupID: 1, terminalForegroundProcessGroupID: 0, name: "launchd", startedAt: 0, arguments: [])
            ]) }
            tried.hear(.stop)
            XCTAssertEqual(banners.withdrawn, 1)
        }
    }

    func testARequestUnderWayAtTheSignInGoesOnOnceMore() throws {
        try run { harness, banners in
            let (signsIn, late) = (try agent("Taxes", in: harness), try agent("Moving", in: harness))
            late.hear(.userPromptSubmit)
            signsIn.fail()
            signsIn.hear(.notification, notification: "auth_success")
            late.hear(.stopFailure, error: "authentication_failed")
            XCTAssertTrue(late.pty.waitsToGoOn)
            XCTAssertEqual(banners.posted.count, 1, "no news of a sign-out")
            late.fail()
            XCTAssertFalse(late.pty.waitsToGoOn)
            XCTAssertEqual(banners.posted.count, 2)

            // An older proof heard later forgets nothing.
            signsIn.fail()
            signsIn.hear(.userPromptSubmit)
            late.hear(.userPromptSubmit)
            late.hear(.notification, notification: "auth_success")
            signsIn.hear(.stop)
            late.hear(.stopFailure, error: "authentication_failed")
            XCTAssertTrue(late.pty.waitsToGoOn)
        }
    }

    func testARequestUnderWayAtTheSignInAlertsWhereTheUserResumes() throws {
        try run { harness, banners in
            let (signsIn, late) = (try agent("Taxes", in: harness), try agent("Moving", in: harness))
            harness.shell.changeSpaceDefaults(spaceID: late.task.profileID) { $0.resumeWorkOnRelaunch = false }
            var alerts = 0
            late.column.onAgentAttention = { _ in alerts += 1 }
            late.hear(.userPromptSubmit)
            signsIn.hear(.notification, notification: "auth_success")
            late.hear(.stopFailure, error: "authentication_failed")
            XCTAssertEqual(alerts, 1)
            XCTAssertEqual(banners.posted.count, 0)
            XCTAssertNil(refusal(late))

            // Beside one signed out again.
            late.hear(.userPromptSubmit)
            signsIn.hear(.notification, notification: "auth_success")
            signsIn.fail()
            late.hear(.stopFailure, error: "authentication_failed")
            XCTAssertEqual(alerts, 2)
            XCTAssertEqual(banners.posted.count, 1)

            // A kept agent's message started its turn.
            harness.shell.changeSpaceDefaults(spaceID: late.task.profileID) { $0.resumeWorkOnRelaunch = true }
            late.hear(.userPromptSubmit)
            signsIn.hear(.notification, notification: "auth_success")
            late.task.talkTurn = AgentTalkTurn(
                startedAt: Date().timeIntervalSince1970, agentUUID: try XCTUnwrap(late.column.agentUUID), inputAt: late.pty.lastUserInputAt
            )
            late.hear(.stopFailure, error: "authentication_failed")
            XCTAssertEqual(alerts, 3)
        }
    }

    func testTheAlertPromisesNothingForATurnAnAgentsMessageStarted() throws {
        try run { harness, banners in
            let (own, asked) = (try agent("Taxes", in: harness), try agent("Moving", in: harness))
            let promise = "Sign in with /login in one of them: they all go on.", noPromise = "Sign in with /login in one of them."
            own.fail()
            asked.task.talkTurn = AgentTalkTurn(
                startedAt: Date().timeIntervalSince1970, agentUUID: try XCTUnwrap(asked.column.agentUUID), inputAt: asked.pty.lastUserInputAt
            )
            asked.fail()
            asked.task.talkTurn = nil
            asked.pty.leaveCutTurnToUser()
            own.fail()
            XCTAssertEqual(banners.posted.map(\.content.body), [promise, noPromise, noPromise])
        }
    }

    func testAKeyTypedSinceTheSignInHoldsItsAgent() throws {
        try run { harness, _ in
            let agent = try agent("Taxes", in: harness)
            agent.fail()
            agent.pty.sendRaw("/login\r")
            agent.hear(.notification, notification: "auth_success")
            XCTAssertNil(refusal(agent))
            agent.pty.sendRaw("x")
            XCTAssertEqual(refusal(agent), .userTyped, "not drawn yet")
        }
    }

    func testAnArchivedTaskStaysTheUsers() throws {
        try run { harness, banners in
            let (archived, other) = (try agent("Taxes", in: harness), try agent("Moving", in: harness)), start = Date().timeIntervalSince1970
            archived.fail()
            archived.task.isInactive = true
            var alerts = 0
            archived.column.onAgentAttention = { _ in alerts += 1 }
            archived.fail()
            XCTAssertEqual(alerts, 1, "its own")
            XCTAssertEqual(banners.posted.count, 1)
            other.fail()
            XCTAssertEqual(banners.titles.last, NiruxShellView.signedOutTitle(tasks: 1))
            XCTAssertNotNil(banners.posted.last?.content.sound, "nothing else stands stopped")
            other.hear(.notification, notification: "auth_success")
            for nth in [1.0, 2] { check(nth, since: start, harness) }
            archived.task.isInactive = false
            other.hear(.notification, notification: "auth_success")
            check(3, since: start, harness)
            XCTAssertTrue(other.wentOn)
            XCTAssertFalse(archived.wentOn)
        }
    }

    func testWithTheSpacesSwitchOffASignInOffersResumeOnly() throws {
        try run { harness, banners in
            let failed = try agent("Taxes", in: harness), start = Date().timeIntervalSince1970
            harness.shell.changeSpaceDefaults(spaceID: failed.task.profileID) { $0.resumeWorkOnRelaunch = false }
            failed.fail()
            XCTAssertEqual(banners.posted.last?.content.body, "Sign in with /login in one of them.")
            XCTAssertEqual(refusal(failed), .needsFix)
            failed.hear(.notification, notification: "auth_success")
            check(1, since: start, harness)
            XCTAssertFalse(failed.wentOn)
            XCTAssertNil(refusal(failed))
        }
    }

    private func refusal(_ agent: Agent) -> AgentResumeRefusal? {
        agent.pty.agentResumeRefusal(foreground: agent.claude, snapshot: ProcessSnapshot(), now: Date().timeIntervalSince1970)
    }
}
