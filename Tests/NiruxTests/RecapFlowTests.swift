import AppKit
import NiruxCore
import XCTest
@testable import Nirux

/// What merged without asking while the user was away, on the card that comes back with them (docs/design/agreements.md,
/// "While you were away").
final class RecapFlowTests: MergeQueueBoardTestCase {
    private static let train = #","cadence":"train""#

    /// The Lead may merge both without asking.
    @MainActor
    private func withRights(_ body: (Trains) throws -> Void) throws {
        try withTrains { trains in
            if !trains.shell.isSidebarExpanded { trains.shell.toggleSidebar() }
            trains.shell.sideEffects.readMerges = { _, _ in ([], nil) }
            trains.shell.changeSpaceDefaults(spaceID: trains.board.projectID) {
                ($0.leadStartsMergeQueue, $0.leadStartsMergeQueueWithoutLocalReview) = (true, true)
            }
            try body(trains)
        }
    }

    @MainActor
    private func merge(_ number: Int, _ trains: Trains) throws {
        // On the tip the one before left.
        trains.client.update { Self.addReady([number: number == 12 ? Self.a : Self.b], to: &$0.world) }
        _ = try ask("\(number)", Self.train, in: trains.shell)
        trains.go(until: "#\(number) merged") { trains.merged.contains(number) && !trains.queue.isRunning }
    }

    @MainActor
    private func leave(_ shell: NiruxShellView, for minutes: Double) {
        shell.noteAway(missing: [.screenUnlocked], now: Date().timeIntervalSince1970 - minutes * 60)
        XCTAssertNotNil(shell.catchUpState.tracker.awaySince)
    }

    @MainActor
    private func comeBack(_ shell: NiruxShellView) { shell.noteAway(missing: []) }

    @MainActor
    private func told(_ shell: NiruxShellView) -> [Int] { shell.sidebar.catchUp?.recap?.merged.map(\.number) ?? [] }

    /// The card is as the log has it.
    @MainActor
    private func settle(_ shell: NiruxShellView) { waitUntil("the log read") { shell.catchUpState.logRead == nil } }

    @MainActor
    private func press(_ action: SidebarCatchUpAction, in shell: NiruxShellView) throws {
        shell.sidebar.clock = { .infinity }
        var area: SidebarHitArea?
        waitUntil("\(action) on the card") {
            area = shell.sidebar.hitAreas.first { if case .catchUp(action) = $0.region { true } else { false } }
            return area != nil
        }
        let frame = try XCTUnwrap(area).frame
        shell.sidebar.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: shell.sidebar.contentDocumentView.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: shell.window?.windowNumber ?? 0, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 0
        )))
    }

    /// #12 merges in front of the user, #14 while they are away.
    @MainActor
    func testWhatMergedWhileAwayIsToldOnce() throws {
        try withRights { trains in
            let shell = trains.shell
            try merge(12, trains)
            leave(shell, for: 60)
            try merge(14, trains)
            comeBack(shell)
            waitUntil("the card") { told(shell) == [14] }
            XCTAssertEqual(shell.sidebar.catchUp?.count, 0, "no task’s turn ended")

            // Offline, the list can't show it.
            shell.sideEffects.readMerges = { _, _ in ([], .noAnswer("offline")) }
            try press(.agreements, in: shell)
            waitUntil("the list") { shell.commandPalette?.filteredActions.contains { $0.title.contains("offline") } == true }
            XCTAssertEqual(told(shell), [14])

            let merge = Agreement.Merge(
                pullRequest: .init(repository: "acme/widgets", number: 14), title: "Dim the lamp", url: "https://github.com/acme/widgets/pull/14",
                head: Self.b, openedAt: 1, mergedAt: Date().timeIntervalSince1970
            )
            shell.sideEffects.readMerges = { _, _ in ([merge], nil) }
            try press(.agreements, in: shell)
            waitUntil("told") { shell.sidebar.catchUp == nil }
            XCTAssertEqual(shell.commandPalette?.filteredActions.contains { $0.title.contains("Dim the lamp") }, true)
            leave(shell, for: 60)
            comeBack(shell)
            settle(shell)
            XCTAssertNil(shell.sidebar.catchUp, "told once")
        }
    }

    /// An update may have cut a longer absence: the next card has it.
    @MainActor
    func testAShortReturnForgetsNothing() throws {
        try withRights { trains in
            let shell = trains.shell
            leave(shell, for: 5)
            try merge(14, trains)
            comeBack(shell)
            settle(shell)
            XCTAssertNil(shell.sidebar.catchUp)
            leave(shell, for: 60)
            comeBack(shell)
            waitUntil("the card") { told(shell) == [14] }
        }
    }

    /// The user is back before the queue hears that it merged.
    @MainActor
    func testAnAnswerAfterTheReturnIsTold() throws {
        try withRights { trains in
            let shell = trains.shell
            leave(shell, for: 60)
            AgreementLog.shared.write([.intent(.init(
                at: Date().timeIntervalSince1970, pullRequest: .init(repository: "acme/widgets", number: 14), heads: [Self.b], isRefused: false,
                isBySetting: true, awaySince: shell.absenceToTell()
            ))], spaceID: trains.board.projectID)
            comeBack(shell)
            // GitHub would say it too.
            shell.catchUpState.spacesAskedAbout = [trains.board.projectID]
            settle(shell)
            XCTAssertNil(shell.sidebar.catchUp, "a call is no merge")
            try XCTUnwrap(trains.queue.onMerged)([14])
            waitUntil("the card") { told(shell) == [14] }
        }
    }

    /// Nirux quit after the call, before its answer: GitHub says what came of it.
    @MainActor
    func testARelaunchKeepsTheWholeNight() throws {
        try withRights { trains in
            let shell = trains.shell, space = trains.board.projectID, now = Date().timeIntervalSince1970
            AgreementLog.shared.write([.began(at: now - 86_400)], spaceID: space)
            leave(shell, for: 8 * 60)
            try merge(12, trains)
            let cut = Agreement.PullRequest(repository: "acme/widgets", number: 14)
            AgreementLog.shared.write(
                [.intent(.init(
                    at: Date().timeIntervalSince1970, pullRequest: cut, heads: [Self.b], isRefused: false, isBySetting: true, awaySince: now - 3600
                ))], spaceID: space
            )
            try relaunch(shell) { shell, _ in
                let listed = Agreement.Merge(
                    pullRequest: cut, title: "Dim the lamp", url: "https://github.com/acme/widgets/pull/14", head: Self.b, openedAt: now - 7200,
                    mergedAt: now - 120
                )
                shell.sideEffects.readMerges = { _, _ in ([listed], nil) }
                if !shell.isSidebarExpanded { shell.toggleSidebar() }
                let online = try XCTUnwrap(shell.workspaces.first { $0.title == "login" })
                online.cloudTask = CloudTask(
                    id: "remote", server: URL(fileURLWithPath: root), sessionID: "s1", branch: nil, taken: CloudSnapshot.Taken(content: "digest")
                )
                shell.startAway(missing: [.appActive])
                comeBack(shell)
                waitUntil("the whole night") { told(shell) == [12, 14] }
                let hasGap = AgreementLog.shared.lines.load(spaceID: space).contains { if case .gap = $0 { true } else { false } }
                XCTAssertTrue(hasGap, "no verdict without what the user told the task online")
                online.cloudTask = nil
                XCTAssertEqual(shell.sidebar.catchUp?.since, SidebarCatchUp.sinceText(now - 8 * 3600))
                try press(.dismiss, in: shell)
                XCTAssertNil(shell.sidebar.catchUp)
            }
            try relaunch(shell) { shell, _ in
                shell.startAway(missing: [])
                settle(shell)
                XCTAssertNil(shell.sidebar.catchUp, "dismissed before the quit")
            }
        }
    }

    @MainActor
    func testNothingPilesUpWhileItIsOff() throws {
        try withRights { trains in
            let shell = trains.shell
            leave(shell, for: 120)
            try merge(12, trains)
            shell.setCatchUp(enabled: false)
            try merge(14, trains)
            comeBack(shell)
            shell.setCatchUp(enabled: true)
            leave(shell, for: 60)
            comeBack(shell)
            settle(shell)
            XCTAssertNil(shell.sidebar.catchUp)
        }
    }

    /// "Full autonomy" ended while #12 still waited for a click; another space hears of it in a line.
    @MainActor
    func testTheCardSaysWhatWaitsAndWhatEnded() throws {
        try withTrains { trains in
            let shell = trains.shell, space = trains.board.projectID
            let now = Date(), end = try XCTUnwrap(MergeRule.morning(after: now))
            shell.sideEffects.wallNow = { now }
            trains.client.update { Self.addReady([12: Self.a, 14: Self.b], branches: [12: "feat/login"], to: &$0.world) }
            _ = try ask("12,14", Self.train, in: shell)
            try say("full autonomy tonight", to: "widgets", asked: "Anything else?", in: shell)
            let rule = try XCTUnwrap(shell.askRequests.first { if case .ask(_, let card) = $0.kind { card.subject.kind == MergeRule.kind } else { false } })
            shell.answerRequest(rule, .ask(.yes), button: NSView())
            leave(shell, for: 60)
            trains.go(until: "#14 merged") {
                shell.followAsks()
                return trains.merged == [14] && !trains.queue.isRunning
            }
            shell.sideEffects.wallNow = { end.addingTimeInterval(60) }
            shell.endRights()
            comeBack(shell)
            waitUntil("the card") { told(shell) == [14] }
            XCTAssertEqual(shell.sidebar.catchUp?.recap?.details, [
                "#14", "1 waits for you", "Full autonomy ended at \(end.formatted(date: .omitted, time: .shortened))",
            ])
            let name = try XCTUnwrap(shell.profiles.first { $0.id == space }?.name)
            shell.selectProfile(WorkspaceProfile.defaultID)
            XCTAssertNil(shell.sidebar.catchUp?.recap)
            XCTAssertEqual(shell.sidebar.catchUp?.otherSpaces, [.init(profileID: space, name: name, count: 0, merged: 1)])

            // That line doesn't name #14: × leaves it to the space's own card.
            shell.handleCatchUpAction(.dismiss)
            XCTAssertNil(shell.sidebar.catchUp)
            shell.selectProfile(space)
            XCTAssertEqual(told(shell), [14])
            shell.selectProfile(WorkspaceProfile.defaultID)

            XCTAssertTrue(shell.deleteSpace(profileID: space))
            XCTAssertNil(shell.sidebar.catchUp)
            XCTAssertNil(shell.catchUpState.merged[space])
        }
    }
}
