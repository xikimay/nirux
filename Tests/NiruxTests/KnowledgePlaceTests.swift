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

    /// Narrow, a click opens the brick over the piles, with its proofs and
    /// its buttons; Esc goes back to the piles.
    func testANarrowPlaceOpensABrickOverThePiles() throws {
        try UIFlowHarness.run { harness in
            let proposals = [brick("dock", isValidated: false, in: harness), brick("swell", isValidated: false, in: harness)]
            let (view, store) = try open(harness, bricks: [brick("tide", in: harness)], proposals: proposals)
            view.setFrameSize(NSSize(width: 600, height: 620))
            view.layoutSubtreeIfNeeded()
            XCTAssertTrue(view.inspector.isHidden)
            let block = try XCTUnwrap(blocks(in: view.list).first { $0.toolTip?.hasPrefix("Swell") == true })
            block.performClick(nil)
            XCTAssertTrue(view.list.isHidden)
            XCTAssertFalse(view.inspector.isHidden)
            XCTAssertTrue(texts(in: view.inspector).contains { $0.field.stringValue == "docs/search-target.txt" }, "its proof")
            view.cancelOperation(nil)
            XCTAssertFalse(view.list.isHidden)
            view.select(proposals[1].id)
            try XCTUnwrap(UIFlowHarness.button(titled: "Validate", in: view.inspector)).performClick(nil)
            harness.waitUntil("the validation", timeout: .gitWork) { !view.isDeciding && view.selectedCard?.isProposal == false }
            XCTAssertNotNil(store.load().bricks[proposals[1].id])
        }
    }

    /// Review in a narrow window opens the brick at once: its keys work there,
    /// and Close closes once nothing is left to read.
    func testKeysDecideTheBrickANarrowPlaceOpensOn() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let proposals = [brick("dock", isValidated: false, in: harness), brick("swell", isValidated: false, in: harness)]
            _ = try open(harness, bricks: [], proposals: proposals)
            shell.dismissKnowledge()
            shell.knowledgeSelections = [:]
            harness.window.setContentSize(NSSize(width: 700, height: 620))
            shell.layoutSubtreeIfNeeded()
            shell.showKnowledge(selecting: proposals[1].id)
            let view = try XCTUnwrap(shell.knowledgeView)
            harness.waitUntil("the proposal") { view.selectedCard?.id == proposals[1].id }
            XCTAssertTrue(view.list.isHidden)
            for left in [[proposals[0].id], []] {
                try key("x", in: harness)
                @MainActor func shows() -> Bool { view.bricks?.loaded.pending.map(\.id) == left }
                // Right behind the write: a key pressed then finds the next proposal, or waits.
                NiruxShellView.knowledgeQueue.async {
                    DispatchQueue.main.async { @MainActor in XCTAssertTrue(view.isDeciding || shows()) }
                }
                harness.waitUntil("\(left) left", timeout: .gitWork) { !view.isDeciding && shows() }
            }
            view.cancelOperation(nil)
            XCTAssertNil(shell.knowledgeView)
        }
    }

    /// The place closed and opened again while a decision is written shows it.
    func testAPlaceOpenedDuringADecisionShowsIt() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let proposal = brick("dock", isValidated: false, in: harness)
            let (view, _) = try open(harness, bricks: [], proposals: [proposal])
            let written = DispatchSemaphore(value: 0)
            NiruxShellView.knowledgeQueue.async { written.wait() }
            defer { written.signal() }
            try key("v", in: harness)
            XCTAssertTrue(view.isDeciding)
            shell.dismissKnowledge()
            shell.showKnowledge()
            harness.waitUntil("the proposal, still") { shell.knowledgeView?.selectedCard?.isProposal == true }
            written.signal()
            harness.waitUntil("the brick", timeout: .gitWork) { shell.knowledgeView?.selectedCard?.isProposal == false }
        }
    }

    func testADecisionWrittenLeavesTheKeyboardWhereItWent() throws {
        try UIFlowHarness.run { harness in
            let (view, _) = try open(harness, bricks: [], proposals: [brick("dock", isValidated: false, in: harness)])
            try key("v", in: harness)
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 80, height: 24))
            harness.shell.addSubview(field)
            harness.window.makeFirstResponder(field)
            harness.waitUntil("the brick", timeout: .gitWork) { view.selectedCard?.isProposal == false }
            XCTAssertNotNil(field.currentEditor())
        }
    }

    /// Review from the search, or a button drawn again under the keyboard.
    func testTheKeyboardComesBackToThePlace() throws {
        try UIFlowHarness.run { harness in
            let proposal = brick("dock", isValidated: false, in: harness)
            let (view, _) = try open(harness, bricks: [], proposals: [proposal])
            harness.window.makeFirstResponder(view.search)
            harness.shell.showKnowledge(selecting: proposal.id)
            XCTAssertIdentical(harness.window.firstResponder, view)

            let button = try XCTUnwrap(UIFlowHarness.button(titled: "Validate", in: view.inspector))
            XCTAssertTrue(harness.window.makeFirstResponder(button))
            XCTAssertIdentical(harness.window.firstResponder, button)
            view.render()
            XCTAssertIdentical(harness.window.firstResponder, view)
        }
    }

    /// The next proposal shows from its sentence, wherever the last was read.
    func testTheNextBrickIsReadFromItsTop() throws {
        try UIFlowHarness.run { harness in
            let proposals = [brick("dock", isValidated: false, in: harness), brick("swell", isValidated: false, in: harness)]
            let (view, _) = try open(harness, bricks: [], proposals: proposals)
            harness.window.setContentSize(NSSize(width: 1000, height: 240))
            harness.shell.layoutSubtreeIfNeeded()
            let top = { view.inspector.contentView.bounds.minY }
            view.inspector.page.scroll(NSPoint(x: 0, y: 80))
            XCTAssertGreaterThan(top(), 0)
            let shown = view.selectedCard?.id
            try key("x", in: harness)
            harness.waitUntil("the next proposal", timeout: .gitWork) { !view.isDeciding && view.selectedCard?.id != shown }
            XCTAssertEqual(top(), 0)
        }
    }

    /// Without a task in front, no editor would show the file.
    func testAProofOpensOnlyWithATaskInFront() throws {
        try UIFlowHarness.run { harness in
            let (view, _) = try open(harness, bricks: [brick("tide", in: harness)])
            @MainActor func proof() throws -> ProductChoice {
                try XCTUnwrap(view.inspector.page.subviews.compactMap { $0 as? ProductChoice }.first {
                    $0.accessibilityLabel()?.hasPrefix(UIFlowHarness.searchTarget) == true
                })
            }
            XCTAssertTrue(try proof().isEnabled)
            let workspaces = harness.shell.workspaces
            harness.shell.workspaces = []
            defer { harness.shell.workspaces = workspaces }
            view.render()
            XCTAssertFalse(try proof().isEnabled)
        }
    }

    func testABrickSaysWhenTheSpaceGivesNone() throws {
        try UIFlowHarness.run { harness in
            let (view, _) = try open(harness, bricks: [brick("tide", in: harness)])
            @MainActor func says(_ words: String) -> Bool { texts(in: view.inspector).contains { $0.field.stringValue.hasPrefix(words) } }
            XCTAssertTrue(says("They get it when"))
            harness.shell.changeSpaceDefaults(spaceID: view.space.id) { $0.knowledgeBricks = false }
            view.read()
            harness.waitUntil("the switch off") { view.bricks?.serves == false }
            XCTAssertTrue(says("They get none of this space’s bricks"))
        }
    }

    /// Which facts an agent starts with, and what the bricks came to.
    func testTheFactsOfTheSpaceSayHowAgentsGetThem() throws {
        try UIFlowHarness.run { harness in
            let facts = (0..<14).map { number in
                KnowledgeBrick(
                    sentence: "Machine \(number) takes a K\(100 + number)/30 B7 filter" + String(repeating: ", checked again each month", count: 7) + ".",
                    subject: "machine \(number)", scope: .space, proofs: [.typed(quote: "Keep my filters", day: "2026-12-26")],
                    validatedAt: Date().timeIntervalSince1970 + Double(number)
                )
            }
            let (view, store) = try open(harness, bricks: facts)
            @MainActor func says(_ words: String, in part: NSView) -> Bool { texts(in: part).contains { $0.field.stringValue.hasPrefix(words) } }
            view.select(try XCTUnwrap(facts.last).id)
            XCTAssertTrue(says("They get it as they start, or find it", in: view.inspector))
            view.select(facts[0].id)
            XCTAssertTrue(says("They find it when they search", in: view.inspector), "the newest fill the start")
            XCTAssertTrue(says("Last 30 days: no task got one", in: view.list))
            let now = Date().timeIntervalSince1970
            KnowledgeUse.append([
                .init(time: now, brick: facts[0].id, kind: .got, task: "w1", agent: "claude"),
                .init(time: now + 7_200, brick: facts[0].id, kind: .repeated, task: "w1", agent: "claude")
            ], in: store)
            view.read()
            harness.waitUntil("the uses") { says("Last 30 days: 1 task got one or more of them. You had to repeat one once.", in: view.list) }
            XCTAssertTrue(says("It reached 1 task.", in: view.inspector))
        }
    }

    /// A recheck that ends as Review opens the place reads it again: still on
    /// the brick asked for.
    func testAReadMeanwhileKeepsTheBrickAskedFor() throws {
        try UIFlowHarness.run { harness in
            let bricks = [brick("tide", in: harness), brick("dock", in: harness)]
            let (view, _) = try open(harness, bricks: bricks)
            let asked = try XCTUnwrap(bricks.first { $0.id != view.selectedCard?.id }).id
            view.reveal(asked)
            view.read()
            harness.waitUntil("the brick asked for") { view.selectedCard?.id == asked }
        }
    }

    /// Each says what was seen of it, "unknown" when nothing looked. An earlier
    /// Nirux kept that a proof failed, not which: none it checks is said found.
    func testAProofSaysWhatWasChecked() {
        let proofs: [Proof] = [.text(path: "a.swift", text: "let a"), .typed(quote: "Keep it", day: "2026-12-26"), .said(quote: "Keep it", day: "2026-12-26")]
        func words(_ state: BrickState) -> [String] { proofs.enumerated().map { state.mark(of: $1, at: $0).word } }
        var state = BrickState()
        XCTAssertEqual(words(state), ["text found", "typed by you", "unknown"])
        state.failedAt = 1
        XCTAssertEqual(words(state), ["one of these broke", "typed by you", "unknown"])
        state.failedProofs = [0]
        XCTAssertEqual(words(state), ["not found", "typed by you", "unknown"])
    }

    /// "It Changed…" keeps the first brick, closed, under a new one the user wrote; Undo takes that back.
    func testAFactThatChangedIsReplacedByWhatTheUserWrites() throws {
        try UIFlowHarness.run { harness in
            let fact = KnowledgeBrick(
                sentence: "The filters are K120/30 B7.", subject: "filters", scope: .space, proofs: [.typed(quote: "Keep my filters", day: "2026-12-26")], validatedAt: 1
            )
            let (view, store) = try open(harness, bricks: [fact])
            var answers = ["Two sentences. In one brick.", "The filters are K140/20 B9."]
            var asked: [String] = []
            harness.shell.sideEffects.runModal = { alert in
                asked.append(alert.informativeText)
                let text = alert.accessoryView?.subviews.lazy.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }.first
                text?.string = answers.removeFirst()
                return .alertFirstButtonReturn
            }
            try XCTUnwrap(UIFlowHarness.button(titled: "It Changed…", in: view.inspector)).performClick(nil)
            harness.waitUntil("the new brick") { !view.isDeciding && view.selectedCard?.brick?.sentence == "The filters are K140/20 B9." }
            XCTAssertTrue(asked.last?.contains("one sentence") == true, "\(asked)")
            let loaded = store.load()
            XCTAssertEqual(loaded.state(of: fact.id).replacedBy, view.selectedCard?.id)
            XCTAssertEqual(loaded.bricks[fact.id]?.sentence, fact.sentence, "never edited")
            view.decisions?.undo()
            harness.waitUntil("the first brick") { view.bricks.map { $0.loaded.state(of: fact.id).closedAt == nil } == true }
            let undone = store.load()
            XCTAssertEqual(undone.bricks.count, 1)
            XCTAssertNil(undone.state(of: fact.id).closedAt)
        }
    }

    private func blocks(in view: NSView) -> [BrickBlock] {
        view.subviews.flatMap { ($0 as? BrickBlock).map { [$0] } ?? blocks(in: $0) }
    }

    /// Every text under `view`, with what it is drawn on.
    private func texts(in view: NSView, on fill: NSColor = Theme.Color.base) -> [(field: NSTextField, fill: NSColor)] {
        let fill = (view as? BrickBlock)?.fill ?? fill
        return ((view as? NSTextField).map { [($0, fill)] } ?? []) + view.subviews.flatMap { texts(in: $0, on: fill) }
    }

    /// 4.5 to 1 at least, on a selected or a broken brick too.
    func testEveryTextReads() throws {
        func luminance(_ color: NSColor) throws -> CGFloat {
            let rgb = try XCTUnwrap(color.usingColorSpace(.sRGB))
            let parts = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent].map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return zip(parts, [0.2126, 0.7152, 0.0722]).reduce(0) { $0 + $1.0 * $1.1 }
        }
        try UIFlowHarness.run { harness in
            let base = brick("tide", in: harness)
            let bricks = [base, brick("hour", on: base, in: harness), brick("alarm", in: harness), brick("dock", in: harness)]
            let (view, store) = try open(harness, bricks: bricks, proposals: [brick("swell", isValidated: false, in: harness)])
            var loaded = store.load()
            loaded.state.bricks[base.id]?.failedAt = 2
            loaded.state.bricks[base.id]?.failedProofs = [0]
            loaded.state.bricks[bricks[3].id]?.closedAt = 2
            try store.save(loaded.state, now: 2)
            view.read()
            harness.waitUntil("the broken proof") { view.bricks?.loaded.state == loaded.state }
            view.toggle(.retired)
            let ids = view.stops.flatMap(\.ids)
            XCTAssertEqual(Set(ids), Set(bricks.map(\.id) + loaded.pending.map(\.id)))
            for id in ids {
                view.select(id)
                let shown = texts(in: view.list, on: Theme.Color.canvas) + texts(in: view.inspector)
                for (field, fill) in shown {
                    let text = field.attributedStringValue
                    text.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: text.length)) { color, _, _ in
                        guard let color = (color as? NSColor) ?? field.textColor, let ink = try? luminance(color), let ground = try? luminance(fill)
                        else { return XCTFail("no colour: \(field.stringValue)") }
                        let contrast = (max(ink, ground) + 0.05) / (min(ink, ground) + 0.05)
                        XCTAssertGreaterThanOrEqual(contrast, 4.5, "“\(field.stringValue)” with \(id) selected")
                    }
                }
            }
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

            let product = try XCTUnwrap(ProductRegister.Store(spaceID: shell.activeProfileID)).fileURL
            try Data("{".utf8).write(to: product)
            shell.showProductRegister()
            XCTAssertNil(shell.productRegister)
            XCTAssertIdentical(shell.knowledgeView, view, "Product can’t open: the place stays")
            try FileManager.default.removeItem(at: product)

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
