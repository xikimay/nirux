import AppKit
import NiruxCore
import XCTest
@testable import Nirux

/// Promote to Agent…'s card: the face the task gets, another on demand,
/// its own words; kept, the face flies from the card to its row.
@MainActor
final class PromoteCardTests: XCTestCase {
    private func folderTask(_ title: String, in harness: UIFlowHarness) throws -> WorkspaceState {
        let folder = harness.home + "/Nirux Tasks/" + title
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        harness.shell.addWorkspace(title: title, cwd: folder, taskFolder: folder)
        return try XCTUnwrap(harness.shell.activeWorkspace)
    }

    private func openCard(_ task: WorkspaceState, in harness: UIFlowHarness) throws -> PromoteCard {
        harness.shell.requestResidentPromotion(of: task)
        let card = try XCTUnwrap(harness.shell.promoteCard)
        XCTAssertIdentical(harness.window.attachedSheet, card.window)
        return card
    }

    /// Where the card's face shows, in the shell.
    private func shown(_ card: PromoteCard, in harness: UIFlowHarness) throws -> NSRect {
        let face = card.face
        let onScreen = try XCTUnwrap(face.window).convertToScreen(face.convert(face.bounds, to: nil))
        return harness.shell.convert(harness.window.convertFromScreen(onScreen), from: nil)
    }

    private func key(_ characters: String, code: UInt16, in window: NSWindow?) throws -> Bool {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window?.windowNumber ?? 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
        ))
        return try XCTUnwrap(window).performKeyEquivalent(with: event)
    }

    /// Whatever the machine: a window in view, a display awake, the session in front.
    private func mayMove(_ harness: UIFlowHarness) {
        let shell = harness.shell
        if !shell.isSidebarExpanded { shell.toggleSidebar() }
        harness.waitUntil("the sidebar unfolded") { shell.sidebar.isExpanded }
        shell.animatesInterface = true
        shell.sideEffects.windowShows = { _ in true }
        shell.sideEffects.reducesMotion = { false }
        shell.agentLights.isDisplayAsleep = false
        shell.agentLights.isSessionInactive = false
        shell.applyAgentLights()
    }

    private func flier(in shell: NiruxShellView) -> AgentCharacterView? {
        shell.subviews.first { $0.identifier == NiruxShellView.promotionFlightID } as? AgentCharacterView
    }

    /// The card shows the face the task would get, its purpose in quotes,
    /// what keeping does; Another Face picks one no agent of the space has;
    /// Promote keeps it with the face shown.
    /// Where GitHub merges a code task's branch, the card says its pull
    /// request goes on as a task's.
    func testACodeTasksCardSaysWhatComesOfItsPullRequest() throws {
        try UIFlowHarness.run { harness in
            let character = harness.shell.workspaceStore.drawnCharacter(of: try folderTask("Parser", in: harness))
            let card = PromoteCard(
                name: "Parser", purpose: nil, space: "Tools", wakes: false, landing: .pullRequest, character: character, mayMove: { false }
            )
            card.begin(on: harness.window)
            defer { card.close() }
            XCTAssertEqual(card.noteLabel.stringValue, "It stays at the top of “Tools” and remembers."
                + " Its branch’s pull request is reviewed, queued and merged as a task’s; once merged, nothing closes it or cleans up its folder."
                + " Demote to Task undoes it.")
        }
    }

    func testTheCardKeepsItWithTheFaceShown() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let taxes = try folderTask("Taxes", in: harness)
            shell.setResident(taxes, true)
            let moving = try folderTask("Moving", in: harness)
            moving.purpose = "The boxes, the movers and the change of address."
            let card = try openCard(moving, in: harness)
            let space = try XCTUnwrap(shell.profiles.first { $0.id == moving.profileID }).name
            XCTAssertEqual(card.titleLabel.stringValue, "Keep “Moving” as an agent?")
            XCTAssertEqual(card.sayLabel.stringValue, "“The boxes, the movers and the change of address.”")
            XCTAssertEqual(
                card.noteLabel.stringValue,
                "It stays at the top of “\(space)” and remembers. Demote to Task undoes it.",
                "no Claude Code runs there yet: no wake promised"
            )
            let drawn = shell.workspaceStore.drawnCharacter(of: moving)
            XCTAssertEqual(card.face.figure, .agent(drawn))

            try XCTUnwrap(card.anotherButton).performClick(nil)
            let picked = card.character
            XCTAssertEqual(picked, AgentCharacter.another(than: drawn, from: "Moving", apartFrom: [try XCTUnwrap(taxes.character)]))
            XCTAssertEqual(card.face.figure, .agent(picked))
            XCTAssertIdentical(card.face.superview, card.window?.contentView, "in the old one's place")
            XCTAssertEqual(card.window?.contentView?.subviews.filter { $0 is AgentCharacterView }.count, 1)

            XCTAssertIdentical(card.window?.defaultButtonCell, card.promoteButton?.cell, "Return promotes")
            try XCTUnwrap(card.promoteButton).performClick(nil)
            XCTAssertFalse(card.isOpen)
            XCTAssertNil(harness.window.attachedSheet)
            XCTAssertTrue(moving.isResident)
            XCTAssertEqual(moving.character, picked)
        }
    }

    /// Without a purpose it says nothing in quotes. Escape keeps nothing;
    /// a face another agent took meanwhile isn't given twice; a task closed
    /// under the card isn't kept, and a toast says so.
    func testAFaceTakenMeanwhileIsDrawnAgain() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let notes = try folderTask("Notes", in: harness)
            let other = try folderTask("Garden", in: harness)
            shell.setResident(other, true)
            var card = try openCard(notes, in: harness)
            XCTAssertEqual(card.sayLabel.stringValue, "")
            XCTAssertNil(card.sayLabel.superview)
            XCTAssertTrue(try key(String(UnicodeScalar(27)), code: 0x35, in: card.window), "Escape cancels")
            XCTAssertFalse(card.isOpen)
            XCTAssertFalse(notes.isResident)

            card = try openCard(notes, in: harness)
            let shown = card.character
            other.character = shown
            try XCTUnwrap(card.promoteButton).performClick(nil)
            XCTAssertTrue(notes.isResident)
            XCTAssertNotEqual(notes.character, shown, "the other agent's")
            XCTAssertEqual(notes.character, shell.workspaceStore.drawnCharacter(of: notes))

            let closing = try folderTask("Closing", in: harness)
            card = try openCard(closing, in: harness)
            shell.closeWorkspace(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === closing }))
            try XCTUnwrap(card.promoteButton).performClick(nil)
            XCTAssertFalse(closing.isResident)
            XCTAssertEqual(shell.toast?.message, "“Closing” was closed meanwhile. Nothing was promoted.")
        }
    }

    /// Kept, the face leaves the card for its row's place, smaller, while
    /// the row rises there; the row's own face shows once it lands, even
    /// rebuilt meanwhile. Then nothing flies.
    func testTheFaceFliesFromTheCardToItsRow() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            mayMove(harness)
            XCTAssertTrue(shell.sidebar.animates)
            let steps = TimedSteps(on: shell)
            let moving = try folderTask("Moving", in: harness)
            let card = try openCard(moving, in: harness)
            XCTAssertNotNil(card.face.body.animation(forKey: AgentCharacterView.arrivalKey), "it comes in on the card")
            shell.sideEffects.reducesMotion = { true }
            card.showAnother()
            XCTAssertFalse(card.face.moves, "Reduce motion since it opened: the next face doesn't come in")
            shell.sideEffects.reducesMotion = { false }
            card.showAnother()
            XCTAssertNotNil(card.face.body.animation(forKey: AgentCharacterView.arrivalKey))
            let from = try shown(card, in: harness)
            try XCTUnwrap(card.promoteButton).performClick(nil)

            let flier = try XCTUnwrap(flier(in: shell))
            XCTAssertEqual(flier.frame, from, "from the card's face")
            XCTAssertEqual(flier.figure, .agent(try XCTUnwrap(moving.character)))
            let row = try XCTUnwrap(shell.sidebar.characterViews[moving.id])
            let to = row.convert(row.bounds, to: shell)
            let landed = flier.body.transform
            XCTAssertEqual(landed.m41, to.midX - from.midX, accuracy: 0.5)
            XCTAssertEqual(landed.m42, to.midY - from.midY, accuracy: 0.5)
            XCTAssertEqual(landed.m11, to.width / from.width, accuracy: 0.001)
            let flight = try XCTUnwrap(flier.body.animation(forKey: NiruxShellView.flightKey) as? CABasicAnimation)
            XCTAssertTrue(CATransform3DEqualToTransform(try XCTUnwrap(flight.toValue as? NSValue).caTransform3DValue, landed))
            XCTAssertTrue(CATransform3DIsIdentity(try XCTUnwrap(flight.fromValue as? NSValue).caTransform3DValue))
            XCTAssertNotNil(row.layer?.animation(forKey: SidebarView.residentMoveKey), "while its row rises")

            let landsAt = flight.beginTime + NiruxShellView.flightDuration
            for face in [row, try rebuilt(moving, in: shell, apartFrom: row)] {
                XCTAssertNil(face.body.animation(forKey: AgentCharacterView.arrivalKey), "it doesn't grow on its row")
                let show = try XCTUnwrap(face.body.animation(forKey: AgentCharacterView.arrivalKey + ".show") as? CABasicAnimation)
                XCTAssertEqual(show.beginTime, landsAt, accuracy: 0.001)
                XCTAssertEqual(show.fromValue as? Int, 0)
                XCTAssertEqual(show.fillMode, .backwards, "unseen until then")
                let blink = try XCTUnwrap(face.eyeLayers.first?.eye.animation(forKey: AgentCharacterView.blinkKey))
                XCTAssertGreaterThanOrEqual(blink.beginTime, landsAt, "then it blinks")
            }

            XCTAssertTrue(steps.durations.contains(NiruxShellView.flightDuration))
            while flier.superview != nil, steps.runNext() {}
            XCTAssertNil(flier.superview, "gone once landed")
            XCTAssertNil(self.flier(in: shell))
        }
    }

    /// The row rebuilt: its new face.
    private func rebuilt(_ task: WorkspaceState, in shell: NiruxShellView, apartFrom old: AgentCharacterView) throws -> AgentCharacterView {
        shell.sidebar.rebuildContent()
        let face = try XCTUnwrap(shell.sidebar.characterViews[task.id])
        XCTAssertNotIdentical(face, old)
        return face
    }

    /// With Reduce motion, the rail folded or its row scrolled out of
    /// sight, nothing flies: the row takes its face at once (the card's
    /// doesn't come in without motion). Movement turned off or the rail
    /// folded mid-flight ends it at once.
    func testNothingFliesWhereNothingMayMove() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let cases: [(name: String, change: () -> Void, faceMoves: Bool)] = [
                ("with Reduce motion", { shell.sideEffects.reducesMotion = { true } }, false),
                ("folded", { shell.toggleSidebar() }, true),
            ]
            for (name, change, faceMoves) in cases {
                mayMove(harness)
                change()
                shell.applyAgentLights()
                let task = try folderTask(name, in: harness)
                let card = try openCard(task, in: harness)
                XCTAssertEqual(card.face.moves, faceMoves, name)
                try XCTUnwrap(card.promoteButton).performClick(nil)
                XCTAssertTrue(task.isResident, name)
                XCTAssertNil(flier(in: shell), name)
            }

            mayMove(harness)
            let late = try folderTask("Late", in: harness)
            try XCTUnwrap(try openCard(late, in: harness).promoteButton).performClick(nil)
            XCTAssertNotNil(flier(in: shell))
            shell.sideEffects.reducesMotion = { true }
            shell.applyAgentLights()
            XCTAssertNil(flier(in: shell), "on its row at once")
            XCTAssertNil(shell.sidebar.characterViews[late.id]?.body.animationKeys(), "shown at once")

            mayMove(harness)
            let folding = try folderTask("Folding", in: harness)
            try XCTUnwrap(try openCard(folding, in: harness).promoteButton).performClick(nil)
            XCTAssertNotNil(flier(in: shell))
            shell.toggleSidebar()
            XCTAssertNil(flier(in: shell), "folded: no row left to land on")

            mayMove(harness)
            harness.window.setContentSize(NSSize(width: 1200, height: 320))
            let list = shell.sidebar.contentScrollView.contentView
            let unseen = try folderTask("Unseen", in: harness)
            for index in 0..<8 { _ = try folderTask("Filler \(index)", in: harness) }
            shell.updateSidebar()
            shell.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(shell.sidebar.contentDocumentView.frame.height, list.bounds.height + 100, "a list that scrolls")
            // Its foot: the list's top out of sight.
            list.scroll(to: NSPoint(x: 0, y: 0))
            try XCTUnwrap(try openCard(unseen, in: harness).promoteButton).performClick(nil)
            let row = try XCTUnwrap(shell.sidebar.characterViews[unseen.id])
            XCTAssertFalse(list.bounds.intersects(row.convert(row.bounds, to: list)), "out of sight")
            XCTAssertNil(flier(in: shell), "out of sight")
        }
    }
}
