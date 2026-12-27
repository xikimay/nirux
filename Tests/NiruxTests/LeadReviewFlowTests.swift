import AppKit
import NiruxCore
import XCTest
@testable import Nirux

/// A space's bricks on its Lead's row (NiruxShellView+LeadReview), in a real
/// window on throwaway state (see UIFlowHarness).
@MainActor
final class LeadReviewFlowTests: XCTestCase {
    private func review(_ shell: NiruxShellView) -> LeadReview? {
        shell.sidebar.lastInfos.first(where: \.isLead)?.leadReview
    }

    /// Proposed by the Lead, offered on its row, opened in Knowledge on the
    /// brick itself, and dismissed there: the row is quiet again.
    func testAProposedBrickIsReviewedFromTheLeadsRow() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            let proposed = try harness.callLeadTool(LeadTools.proposeBrick, [
                "sentence": "The search target lives in the docs folder.", "subject": "search target", "paths": ["docs/**"],
                "proofs": [["kind": "file", "path": UIFlowHarness.searchTarget]]
            ], lead: lead, timeout: 3 * SpaceKnowledge.gitTimeout)
            XCTAssertFalse(proposed.isError, proposed.text)
            XCTAssertEqual(review(shell), LeadReview(bricks: 1))
            XCTAssertEqual(shell.sidebar.navigation.waitingBricks, 1)

            harness.perform(["Review Brick…"], in: try XCTUnwrap(shell.sidebar.leadReviewMenu?(lead.space)))
            harness.waitUntil("the brick selected") { shell.knowledgeView?.selectedCard?.title == "Search target" }
            let view = try XCTUnwrap(shell.knowledgeView)
            try XCTUnwrap(UIFlowHarness.button(titled: "Dismiss", in: view)).performClick(nil)
            harness.waitUntil("the dismissal") { !view.isDeciding && self.review(shell) == LeadReview() }
            XCTAssertNil(shell.sidebar.leadReviewMenu?(lead.space))
        }
    }

    /// What waited before Nirux started shows before any recheck, and stays
    /// while the state can't be read.
    func testTheRowSaysWhatWaitedAlready() throws {
        try UIFlowHarness.run { harness in
            let lead = try harness.makeLead()
            let store = try XCTUnwrap(SpaceKnowledge.store(spaceID: lead.space))
            var loaded = store.load()
            loaded.state.proposals = [BrickProposal(brick: KnowledgeBrick(
                sentence: "The index lives in the docs folder.", subject: "index",
                scope: .init(anchor: "git:" + harness.repo + "/.git", name: "repo", paths: ["docs/**"]), proofs: [.file(path: "docs/index.txt")]
            ), proposedAt: 1)]
            try store.save(loaded.state, now: 1)
            harness.shell.waitingBricks = [:]
            harness.shell.updateSidebar()
            XCTAssertEqual(review(harness.shell), LeadReview(bricks: 1))

            try Data("{".utf8).write(to: store.folder.appendingPathComponent("state.json"))
            harness.perform(["Review Brick…"], in: try XCTUnwrap(harness.shell.sidebar.leadReviewMenu?(lead.space)))
            XCTAssertEqual(review(harness.shell), LeadReview(bricks: 1))
        }
    }

    /// A proof that failed its check shows on the row, unless agents get no
    /// brick: Review opens that brick, or nothing once another window closed it.
    func testABrokenProofIsReviewedFromTheLeadsRow() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            let store = try XCTUnwrap(SpaceKnowledge.store(spaceID: lead.space))
            try store.add(KnowledgeBrick(
                sentence: "The index lives in the docs folder.", subject: "index",
                scope: .init(anchor: "git:" + harness.repo + "/.git", name: "repo", paths: ["docs/**"]),
                proofs: [.file(path: "docs/gone.txt")], validatedAt: 1
            ))
            shell.recheckKnowledge(spaceIDs: [lead.space])
            harness.waitUntil("the check", timeout: .gitWork) { self.review(shell) == LeadReview(brokenProofs: 1) }

            let unserved = SpaceKnowledge.waiting(spaceID: lead.space, serves: false)
            XCTAssertEqual(unserved?.broken, [])
            XCTAssertEqual(unserved?.standing, 1, "Knowledge still shows it")

            let menu = try XCTUnwrap(shell.sidebar.leadReviewMenu?(lead.space))
            harness.perform(["Review Broken Proof…"], in: menu)
            harness.waitUntil("the brick selected") { shell.knowledgeView?.selectedCard?.title == "Index" }
            shell.dismissKnowledge()

            var loaded = store.load()
            XCTAssertTrue(loaded.close(try XCTUnwrap(loaded.waiting?.broken.first), because: "Closed by you.", now: 2))
            try store.save(loaded.state, now: 2)
            harness.perform(["Review Broken Proof…"], in: menu)
            XCTAssertNil(shell.knowledgeView)
            XCTAssertEqual(review(shell), LeadReview())
        }
    }
}
