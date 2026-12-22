import AppKit
import XCTest
@testable import Nirux

/// The Knowledge place (docs/design/knowledge-bricks.md, "Shown in Knowledge").
@MainActor
final class KnowledgePlaceTests: XCTestCase {
    // MARK: Piles

    private func pile(_ id: String, above: [KnowledgePile] = [], _ standing: BrickStanding = .stands) -> KnowledgePile {
        KnowledgePile(id: id, standing: standing, above: above)
    }

    /// Whole titles, or none: those without room are folded behind a count,
    /// red when a proof broke among them.
    func testATitleIsNeverCut() {
        let base = pile("base", above: [pile("a", above: [pile("on a")]), pile("b"), pile("c", .proofBroke)])
        func layout(_ width: CGFloat) -> PileLayout { PileLayout(above: base, width: width) { _ in 100 } }
        XCTAssertEqual(layout(400).blocks.map(\.ids), [["a"], ["on a"], ["b"], ["c"]])
        XCTAssertEqual(layout(400).layers, 2)
        XCTAssertEqual(layout(240).blocks.map(\.ids), [["a"], ["on a"], ["b", "c"]])
        XCTAssertEqual(layout(240).blocks.last?.foldTitle, "+2")
        XCTAssertEqual(layout(240).blocks.map(\.hasBrokenProof), [false, false, true])
        XCTAssertEqual(layout(100).blocks.map(\.ids), [["a", "on a", "b", "c"]])
        XCTAssertEqual(layout(100).blocks.map(\.foldTitle), ["3 rest on it"])
        for width in stride(from: CGFloat(60), to: 600, by: 7) {
            for block in layout(width).blocks {
                XCTAssertTrue(block.foldTitle != nil || block.width >= 100, "\(width): \(block)")
                XCTAssertTrue(block.x >= PileLayout.inset && block.x + block.width <= width - PileLayout.inset, "\(width): \(block)")
            }
        }
    }

    func testArrowsGoToTheNearestBrickThenThroughAFold() {
        let stops = [
            KnowledgeView.Stop(ids: ["proposal"], frame: NSRect(x: 0, y: 0, width: 400, height: 50)),
            KnowledgeView.Stop(ids: ["top"], frame: NSRect(x: 8, y: 100, width: 80, height: 28)),
            KnowledgeView.Stop(ids: ["fold 1", "fold 2"], frame: NSRect(x: 92, y: 100, width: 80, height: 28)),
            KnowledgeView.Stop(ids: ["left"], frame: NSRect(x: 0, y: 130, width: 190, height: 60)),
            KnowledgeView.Stop(ids: ["right"], frame: NSRect(x: 210, y: 130, width: 190, height: 60))
        ]
        func path(from id: String, _ directions: [KnowledgeView.Direction]) -> [String?] {
            var here: String? = id
            return directions.map { direction in
                here = KnowledgeView.next(from: here, toward: direction, among: stops) ?? here
                return here
            }
        }
        XCTAssertEqual(path(from: "proposal", [.down, .right, .right, .right, .left]), ["top", "fold 1", "fold 2", "right", "left"])
        XCTAssertEqual(path(from: "left", [.left, .up, .up, .up]), ["left", "top", "proposal", "proposal"])
        XCTAssertEqual(KnowledgeView.next(from: "gone", toward: .down, among: stops), "proposal")
    }

    // MARK: The place, in a real window

    private func brick(_ subject: String, on base: KnowledgeBrick? = nil, isValidated: Bool = true, in harness: UIFlowHarness) -> KnowledgeBrick {
        KnowledgeBrick(
            sentence: "What is true of the \(subject).", subject: subject,
            scope: .init(anchor: "git:" + harness.repo + "/.git", name: "repo", paths: ["docs/**"]),
            proofs: [.file(path: UIFlowHarness.searchTarget)], restsOn: base.map { [$0.id] }, validatedAt: isValidated ? 1 : nil
        )
    }

    /// Knowledge open on a new space holding `bricks` and `proposals`.
    private func open(
        _ harness: UIFlowHarness, bricks: [KnowledgeBrick], proposals: [KnowledgeBrick] = []
    ) throws -> (view: KnowledgeView, store: KnowledgeStore) {
        let lead = try harness.makeLead()
        let store = try XCTUnwrap(SpaceKnowledge.store(spaceID: lead.space))
        var loaded = KnowledgeStore.Loaded()
        for brick in bricks { loaded.state.bricks[try store.add(brick)] = BrickState() }
        loaded.state.proposals = proposals.map { BrickProposal(brick: $0, proposedAt: Date().timeIntervalSince1970) }
        try store.save(loaded.state, now: Date().timeIntervalSince1970)
        harness.shell.showKnowledge()
        let view = try XCTUnwrap(harness.shell.knowledgeView)
        harness.waitUntil("the bricks") { view.bricks != nil }
        return (view, store)
    }

    /// As typed: to what has the keyboard.
    private func key(_ characters: String, isARepeat: Bool = false, in harness: UIFlowHarness) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: harness.window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: isARepeat, keyCode: 0
        ))
        harness.window.firstResponder?.keyDown(with: event)
    }

    /// V and X decide the proposal selected, and nothing else: no brick that
    /// stands, nothing while the search is typed. ⌘Z and Undo take them back.
    func testKeysDecideAProposalOnlyAndAreTakenBack() throws {
        try UIFlowHarness.run { harness in
            let stands = brick("tide", in: harness)
            let proposals = [brick("dock", isValidated: false, in: harness), brick("swell", isValidated: false, in: harness)]
            let (view, store) = try open(harness, bricks: [stands], proposals: proposals)
            let waiting = proposals.map(\.id)
            @MainActor func waitForPending(_ ids: [String], selecting id: String) {
                harness.waitUntil("\(ids) pending, \(id) selected", timeout: .gitWork) {
                    !view.isDeciding && view.bricks?.loaded.pending.map(\.id) == ids && view.selectedCard?.id == id
                }
                XCTAssertEqual(store.load().pending.map(\.id), ids)
            }
            let edit = PanelTextUndo(keyWindow: { harness.window })
            waitForPending(waiting, selecting: waiting[0])

            try key("v", isARepeat: true, in: harness)
            XCTAssertFalse(view.isDeciding, "a held key")
            try key("v", in: harness)
            waitForPending([waiting[1]], selecting: waiting[0])
            XCTAssertEqual(store.load().state(of: waiting[0]).closedAt, nil)
            for name in ["v", "x"] {
                try key(name, in: harness)
                XCTAssertFalse(view.isDeciding, "\(name) on a brick that stands")
            }
            edit.undo(nil)
            waitForPending(waiting, selecting: waiting[0])
            XCTAssertNil(store.load().bricks[waiting[0]])

            try key("/", in: harness)
            XCTAssertNotNil(view.search.currentEditor())
            try key("x", in: harness)
            XCTAssertFalse(view.isDeciding, "x while searching")
            harness.window.makeFirstResponder(view)

            try key("x", in: harness)
            waitForPending([waiting[1]], selecting: waiting[1])
            try XCTUnwrap(harness.shell.banner?.buttons.first { $0.title == NiruxShellView.undoTitle }).performClick(nil)
            waitForPending(waiting, selecting: waiting[0])
        }
    }

    /// What rests on a retired brick waits on hold; Undo brings both back.
    func testARetiredBrickComesBackWithWhatRestsOnIt() throws {
        try UIFlowHarness.run { harness in
            let base = brick("tide", in: harness)
            let top = brick("hour", on: base, in: harness)
            let (view, store) = try open(harness, bricks: [base, top])
            @MainActor func waitForStandings(_ standings: [BrickStanding?]) {
                harness.waitUntil("\(standings)") {
                    !view.isDeciding && [base, top].map { view.bricks?.status(of: $0.id)?.standing } == standings
                }
            }
            XCTAssertEqual(view.selectedCard?.id, base.id)
            try XCTUnwrap(UIFlowHarness.button(titled: "Retire Brick", in: view)).performClick(nil)
            waitForStandings([nil, .onHold])
            XCTAssertEqual(view.selectedCard?.id, base.id)
            try XCTUnwrap(harness.shell.banner?.buttons.first { $0.title == NiruxShellView.undoTitle }).performClick(nil)
            waitForStandings([.stands, .stands])
            XCTAssertEqual(store.load().bricks.count, 2)
        }
    }

    private func clickKnowledgeRow(in harness: UIFlowHarness) throws {
        let sidebar = harness.shell.sidebar
        if !harness.shell.isSidebarExpanded { harness.shell.toggleSidebar() }
        func row() -> NSRect? { sidebar.hitAreas.first { if case .knowledge = $0.region { true } else { false } }?.frame }
        harness.waitUntil("the row") { row() != nil }
        let frame = try XCTUnwrap(row())
        sidebar.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: sidebar.contentDocumentView.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: harness.window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1
        )))
    }

    /// One place at a time over the columns, gone with the task it covered;
    /// Knowledge opens again where it was left.
    func testOnePlaceAtATime() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let bricks = [brick("tide", in: harness), brick("dock", in: harness)]
            let (view, _) = try open(harness, bricks: bricks)
            XCTAssertTrue(shell.columnIndicator.isHidden)
            view.select(bricks[1].id)

            shell.showProductRegister()
            XCTAssertNil(shell.knowledgeView)
            XCTAssertNil(view.superview)
            XCTAssertNotNil(shell.productRegister)
            try clickKnowledgeRow(in: harness)
            XCTAssertNil(shell.productRegister)
            harness.waitUntil("the brick left") { shell.knowledgeView?.selectedCard?.id == bricks[1].id }

            shell.addWorkspace(title: "task", cwd: harness.worktree, profileID: shell.activeProfileID)
            XCTAssertNil(shell.knowledgeView)
            XCTAssertFalse(shell.columnIndicator.isHidden)
            XCTAssertFalse(shell.isOverlayActive)
        }
    }
}
