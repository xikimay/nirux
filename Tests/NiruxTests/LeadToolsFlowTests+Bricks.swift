import XCTest
@testable import Nirux

/// propose_brick in a real window (see LeadToolsFlowTests): which of the
/// space's anchors a brick is about, and what a folder can't prove.
extension LeadToolsFlowTests {
    private func brick(_ subject: String, proof number: Int, repo: String? = nil) -> [String: Any] {
        var arguments: [String: Any] = [
            "sentence": "The \(subject) lives in the docs folder.", "subject": subject, "paths": ["docs/**"],
            "proofs": [["kind": "pull_request", "number": number]]
        ]
        arguments["repo"] = repo
        return arguments
    }

    /// Merges pull request `number` into `repository`'s main, as GitHub
    /// words it.
    private func merge(_ number: Int, into repository: String) throws {
        let identity = ["-c", "user.name=Test", "-c", "user.email=test@example.com"]
        try UIFlowHarness.git(identity + ["commit", "-q", "--allow-empty", "-m", "Merge pull request #\(number) from me/docs"], at: repository)
    }

    private func proposedAnchors(in space: String) throws -> [String] {
        try XCTUnwrap(SpaceKnowledge.store(spaceID: space)).load().state.proposals.map(\.brick.scope.anchor)
    }

    /// The space anchors its checkout as a folder too, under the same name
    /// and listed first: its name, or none, means the repository.
    func testABrickIsAboutTheRepositoryAFolderSharesItsNameWith() throws {
        try UIFlowHarness.run { harness in
            let lead = try harness.makeLead()
            let repository = SpaceAnchor(kind: .gitRepository(commonDir: harness.repo + "/.git"), name: "repo", isDefault: true)
            XCTAssertTrue(harness.shell.workspaceStore.setAnchors([.folder(harness.repo), repository], forProfile: lead.space))
            try merge(7, into: harness.repo)
            let named = try harness.callLeadTool(LeadTools.proposeBrick, brick("docs index", proof: 7, repo: "repo"), lead: lead)
            XCTAssertFalse(named.isError, named.text)
            let unnamed = try harness.callLeadTool(LeadTools.proposeBrick, brick("search target", proof: 7), lead: lead)
            XCTAssertFalse(unnamed.isError, unnamed.text)
            XCTAssertEqual(try proposedAnchors(in: lead.space), [repository.key, repository.key])
        }
    }

    /// owner/name finds the repository whose remote it is, whatever its
    /// folder is called.
    func testABrickNamesItsRepositoryByItsRemote() throws {
        try UIFlowHarness.run { harness in
            let lead = try harness.makeLead()
            let widgets = harness.root + "/widgets"
            try FileManager.default.createDirectory(atPath: widgets, withIntermediateDirectories: false)
            try UIFlowHarness.git(["init", "-q", "-b", "main"], at: widgets)
            try merge(7, into: widgets)
            try UIFlowHarness.git(["remote", "add", "origin", "https://github.com/Acme/Gizmo.git"], at: widgets)
            let anchor = SpaceAnchor.repository(commonDir: widgets + "/.git", topLevel: nil)
            XCTAssertTrue(harness.shell.workspaceStore.addAnchor(anchor, toProfile: lead.space))
            let proposed = try harness.callLeadTool(LeadTools.proposeBrick, brick("gizmo docs", proof: 7, repo: "acme/gizmo"), lead: lead)
            XCTAssertFalse(proposed.isError, proposed.text)
            XCTAssertEqual(try proposedAnchors(in: lead.space), [anchor.key])
            let unknown = try harness.callLeadTool(LeadTools.proposeBrick, brick("gadget docs", proof: 7, repo: "acme/gadget"), lead: lead)
            XCTAssertTrue(unknown.isError)
            XCTAssertTrue(unknown.text.hasPrefix("No repository of this space has a remote on acme/gadget"), unknown.text)
        }
    }

    /// A folder has no history: the refusal says what to change, not to try
    /// again.
    func testAFolderCantHoldAPullRequestProof() throws {
        try UIFlowHarness.run { harness in
            let lead = try harness.makeLead()
            let notes = harness.root + "/notes"
            try FileManager.default.createDirectory(atPath: notes, withIntermediateDirectories: false)
            XCTAssertTrue(harness.shell.workspaceStore.addAnchor(.folder(notes), toProfile: lead.space))
            let refused = try harness.callLeadTool(LeadTools.proposeBrick, brick("notes", proof: 7, repo: "notes"), lead: lead)
            XCTAssertTrue(refused.isError)
            XCTAssertTrue(refused.text.hasPrefix("notes is a folder, not a git repository"), refused.text)
            XCTAssertEqual(try proposedAnchors(in: lead.space), [])
        }
    }
}
