import AppKit
import XCTest
@testable import Nirux

/// Nirux's own card for the user (docs/design/agreements.md, "The card"), in
/// the window, about a subject only these tests know.
@MainActor
final class AskFlowTests: XCTestCase {
    private static let lamp = Ask.Subject(kind: "lamp", scope: "hall")

    private static func card(_ version: Int = 1) -> AskCard {
        AskCard(subject: lamp, verb: "wants to change", question: "Change the hall’s lamps?", text: "In the hall.", lines: [
            AskCard.Line(id: "dim@\(version)", thing: "dim", title: "Dim the lamp"),
            AskCard.Line(id: "paint@\(version)", thing: "paint", title: "Paint it", warnings: ["It can’t be undone."], startsTicked: false),
        ], yes: "Change")
    }

    /// What the subject was told.
    private final class Lamps {
        var answers: [(yes: [String], no: [String])] = []
        /// Asks that wait, with whether this run worded them.
        var followed: [Bool] = []
    }

    private func withLamps(_ body: (UIFlowHarness, Ask.Asker, _ spaceID: String, Lamps) throws -> Void) throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, lamps = Lamps()
            shell.sideEffects.windowShows = { _ in true }
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let asker = Ask.Asker(workspaceID: workspace.id, agentUUID: try XCTUnwrap(workspace.columns.compactMap(\.agentUUID).first))
            let spaceID = workspace.profileID
            shell.asks.subjects["lamp"] = AskSubject(
                answered: { [weak shell] ask, card in
                    lamps.answers.append((ask.yes ?? [], ask.no ?? []))
                    if ask.isUnused { shell?.settleAsk(ask, saying: "Changed: \(card.lines.map(\.title).joined(separator: ", ")).") }
                },
                news: { "The lamps: \($0.end?.rawValue ?? "")." },
                follow: { [weak shell] ask, card in
                    lamps.followed.append(card != nil)
                    if card == nil { shell?.openAsk(Self.card(), by: ask.asker, inSpace: spaceID, again: true, following: ask.id) }
                }
            )
            try body(harness, asker, spaceID, lamps)
        }
    }

    /// Asked while the agent's terminal is on screen, the sidebar unfolded:
    /// ⌘J opens it, closing it answers nothing, and the click's answer
    /// reaches the agent once.
    func testACardOfAnySubjectWaitsForItsClick() throws {
        try withLamps { harness, asker, spaceID, lamps in
            let shell = harness.shell
            if !shell.isSidebarExpanded { shell.toggleSidebar() }
            XCTAssertEqual(shell.openAsk(Self.card(), by: asker, inSpace: spaceID), .asked(inPlaceOf: []))
            XCTAssertEqual(try AskStore(spaceID: spaceID)?.load().map(\.lines), [["dim@1", "paint@1"]])
            XCTAssertEqual(harness.missionQuestionNotices, [asker.workspaceID])
            XCTAssertEqual(shell.sidebar.header.requests.map(\.prompt), ["Change the hall’s lamps?"])
            let row = try XCTUnwrap(shell.sidebar.lastInfos.first { $0.id == asker.workspaceID })
            XCTAssertEqual(row.rowSummary.status.text, "Needs you · Change the hall’s lamps?")
            shell.sidebar.onAskClicked?(asker.workspaceID)
            XCTAssertTrue(shell.requestsState.isInboxOpen, "its row opens it")
            shell.closeInbox()
            shell.sidebar.header.onOpen?(try XCTUnwrap(shell.sidebar.header.requests.first))
            XCTAssertTrue(shell.requestsState.isInboxOpen, "the header's list too")
            shell.closeInbox()

            _ = try harness.openAskCard()
            try XCTUnwrap(shell.requestsState.inbox).cancelOperation(nil)
            XCTAssertFalse(shell.requestsState.isInboxOpen)
            XCTAssertEqual(lamps.answers.count, 0)
            XCTAssertEqual(shell.askRequests.count, 1)

            let card = try harness.openAskCard()
            XCTAssertEqual(card.askLines.boxes["paint@1"]?.state, .off)
            card.askLines.boxes["paint@1"]?.performClick(nil)
            XCTAssertEqual(card.askLines.boxes["paint@1"]?.state, .on)
            card.askLines.boxes["dim@1"]?.performClick(nil)
            card.answerButtons[.ask(.yes)]?.performClick(nil)
            XCTAssertEqual(lamps.answers.map(\.yes), [["paint@1"]])
            XCTAssertEqual(lamps.answers.map(\.no), [["dim@1"]], "its tick was taken off")
            XCTAssertFalse(shell.requestsState.isInboxOpen, "nothing left to ask")
            XCTAssertTrue(shell.sidebar.header.requests.isEmpty)
            XCTAssertNil(shell.activeWorkspace?.notification)

            let notice = try XCTUnwrap(shell.pendingLeadNotices.first)
            XCTAssertEqual(notice.text, "[Nirux Mission] Changed: Paint it.")
            XCTAssertEqual(notice.agentUUID, asker.agentUUID)
            shell.followAsks()
            XCTAssertEqual(shell.pendingLeadNotices.count, 1)
            shell.pendingLeadNotices = []
            shell.noteTaken(notice)
            shell.followAsks()
            XCTAssertEqual(shell.pendingLeadNotices, [], "heard once")
        }
    }

    /// The sidebar folded: beside its agent's icon, as the other requests.
    func testTheRailsCalloutHasTheCard() throws {
        try withLamps { harness, asker, spaceID, lamps in
            let shell = harness.shell
            if shell.isSidebarExpanded { shell.toggleSidebar() }
            shell.openAsk(Self.card(), by: asker, inSpace: spaceID)
            XCTAssertTrue(shell.openCallout(taskID: asker.workspaceID, anchor: shell.sidebar.iconRail))
            let callout = try XCTUnwrap(shell.requestsState.callout)
            callout.layoutSubtreeIfNeeded()
            harness.waitUntil("its answers take a click") { callout.card.canAnswer?(.ask(.no)) == true }
            callout.card.answerButtons[.ask(.no)]?.performClick(nil)
            XCTAssertEqual(lamps.answers.map(\.no), [["dim@1", "paint@1"]])
            XCTAssertFalse(shell.requestsState.isCalloutOpen)
        }
    }

    /// A click where nothing is ticked, or before the card is armed, is none.
    func testAnUnarmedOrEmptyYesIsNoAnswer() throws {
        try withLamps { harness, asker, spaceID, lamps in
            let shell = harness.shell
            shell.openAsk(Self.card(), by: asker, inSpace: spaceID)
            shell.jumpToNextWaitingAgent()
            let inbox = try XCTUnwrap(shell.requestsState.inbox)
            inbox.layoutSubtreeIfNeeded()
            let fresh = try XCTUnwrap(inbox.chosenID.flatMap { inbox.cards[$0] })
            inbox.restartArming()
            fresh.askLines.boxes["dim@1"]?.performClick(nil)
            fresh.answerButtons[.ask(.yes)]?.performClick(nil)
            XCTAssertEqual(fresh.askLines.boxes["dim@1"]?.state, .on)
            shell.closeInbox()

            let card = try harness.openAskCard()
            card.askLines.boxes["dim@1"]?.performClick(nil)
            XCTAssertEqual(card.answerButtons[.ask(.yes)]?.isEnabled, false)
            XCTAssertEqual(lamps.answers.count, 0)
        }
    }

    /// What only the user can do: no tick, a button that opens where, and no yes for it.
    func testALineOnlyTheUserCanDoAnswersNothing() throws {
        try withLamps { harness, asker, spaceID, lamps in
            let shell = harness.shell, bulb = AskCard.Line(id: "bulb", thing: "bulb", title: "Buy a bulb", button: "Shop…")
            var opened: [String] = []
            shell.asks.subjects["lamp"]?.open = { opened.append($1) }
            var asked = Self.card()
            asked.lines.append(bulb)
            shell.openAsk(asked, by: asker, inSpace: spaceID)
            let card = try harness.openAskCard()
            XCTAssertNil(card.askLines.boxes["bulb"])
            card.askLines.steps["bulb"]?.performClick(nil)
            XCTAssertEqual(opened, ["bulb"])
            XCTAssertEqual(shell.askRequests.count, 1)
            shell.answerRequest(try XCTUnwrap(shell.askRequests.first), .ask(.tick(line: "bulb")), button: NSView())
            card.answerButtons[.ask(.yes)]?.performClick(nil)
            XCTAssertEqual(lamps.answers.map(\.yes), [["dim@1"]])
            XCTAssertEqual(lamps.answers.map(\.no), [[]])

            asked.lines = [bulb]
            shell.openAsk(asked, by: asker, inSpace: spaceID)
            let alone = try harness.openAskCard()
            XCTAssertNil(alone.answerButtons[.ask(.yes)])
            alone.answerButtons[.ask(.no)]?.performClick(nil)
            XCTAssertEqual(lamps.answers.last?.no, ["bulb"])
        }
    }

    /// The next run words an open ask again; one its file says was agreed is
    /// asked again, and never acted on.
    func testAnotherRunAsksAgain() throws {
        try withLamps { harness, asker, spaceID, lamps in
            let shell = harness.shell
            shell.openAsk(Self.card(), by: asker, inSpace: spaceID)
            let url = try XCTUnwrap(AskStore(spaceID: spaceID)).fileURL
            @MainActor func quitAndRelaunch() {
                shell.asks.books = [:]
                shell.updateSidebar()
                XCTAssertEqual(shell.askRequests, [])
                shell.followAsks()
            }
            let id = shell.askRequests.first?.id
            quitAndRelaunch()
            XCTAssertEqual(lamps.followed, [false])
            XCTAssertEqual(shell.askRequests.map(\.id), [id], "the same ask")

            let forged = try String(contentsOf: url, encoding: .utf8)
                .replacingOccurrences(of: "\"id\"", with: "\"end\" : \"agreed\", \"endedAt\" : \(Date().timeIntervalSince1970), \"yes\" : [\"dim@1\"], \"id\"")
            try forged.write(to: url, atomically: true, encoding: .utf8)
            quitAndRelaunch()
            XCTAssertEqual(shell.askRequests.count, 1)
            XCTAssertNotEqual(shell.askRequests.first?.id, id)
            XCTAssertEqual(lamps.answers.count, 0)
            XCTAssertEqual(shell.pendingLeadNotices, [])
        }
    }

    /// Its agent closed: the space's Lead has the card and the answer.
    func testTheLeadStandsInForAnAgentThatClosed() throws {
        try withLamps { harness, asker, spaceID, _ in
            let shell = harness.shell
            shell.activeWorkspace?.isLead = true
            let gone = Ask.Asker(workspaceID: UUID().uuidString, agentUUID: UUID().uuidString)
            shell.openAsk(Self.card(), by: gone, inSpace: spaceID)
            let request = try XCTUnwrap(shell.askRequests.first)
            XCTAssertEqual(request.taskID, asker.workspaceID)
            shell.answerRequest(request, .ask(.no), button: NSView())
            XCTAssertEqual(shell.pendingLeadNotices.map(\.text), ["[Nirux Mission] The lamps: refused."])
            XCTAssertEqual(shell.pendingLeadNotices.first?.workspaceID, asker.workspaceID)
            XCTAssertEqual(shell.openAsk(Self.card(), by: asker, inSpace: spaceID), .refused(lines: ["dim@1", "paint@1"], at: try XCTUnwrap(
                AskStore(spaceID: spaceID)?.load().first?.endedAt
            )))
        }
    }

    /// A newer Nirux's file stays as it is, and the caller hears no card can
    /// show.
    func testNoCardOverANewersFile() throws {
        try withLamps { harness, asker, spaceID, _ in
            let url = try XCTUnwrap(AskStore(spaceID: spaceID)).fileURL
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let newer = #"{"schemaVersion": 2, "asks": [{"id": "x"}]}"#
            try newer.write(to: url, atomically: true, encoding: .utf8)
            XCTAssertEqual(harness.shell.openAsk(Self.card(), by: asker, inSpace: spaceID), .noCard(AskStore.Problem.newer.text))
            XCTAssertEqual(harness.shell.askRequests, [])
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), newer)
        }
    }
}
