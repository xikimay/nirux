import XCTest
@testable import Nirux

/// Which of the space's anchors a Lead's repo names, in a real window (see
/// LeadToolsFlowTests), and what a folder can't prove.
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

    /// A new repository at `path` whose main holds pull request `number`.
    private func repository(at path: String, merging number: Int) throws -> SpaceAnchor {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try UIFlowHarness.git(["init", "-q", "-b", "main"], at: path)
        try merge(number, into: path)
        return .repository(commonDir: path + "/.git", topLevel: nil)
    }

    /// propose_brick as a Lead calls it: again while Nirux says to try
    /// again, as it does when a loaded runner's git doesn't answer in time.
    /// An answer may take three git reads at their bound (a remote, the base
    /// branch, the proof); the wait, two answers.
    private func propose(_ arguments: [String: Any], in harness: UIFlowHarness, lead: UIFlowHarness.Lead) throws -> (text: String, isError: Bool) {
        let bound = 3 * SpaceKnowledge.gitTimeout
        var answer: (text: String, isError: Bool)?
        try waitUntil("an answer but “try again” (last: \(answer?.text ?? "none"))", timeout: bound) {
            answer = try harness.callLeadTool(LeadTools.proposeBrick, arguments, lead: lead, timeout: bound)
            return answer?.text.localizedCaseInsensitiveContains("try again") == false
        }
        return try XCTUnwrap(answer)
    }

    private func proposedAnchors(in space: String) throws -> [String] {
        try XCTUnwrap(SpaceKnowledge.store(spaceID: space)).load().state.proposals.map(\.brick.scope.anchor)
    }

    /// The space anchors its checkout as a folder too, under the same name
    /// and listed first: one checkout, its repository, named or left out,
    /// even with the folder as the default.
    func testABrickIsAboutTheRepositoryItsCheckoutIsAnchoredAsAFolderToo() throws {
        try UIFlowHarness.run { harness in
            let lead = try harness.makeLead()
            let repository = SpaceAnchor(kind: .gitRepository(commonDir: harness.repo + "/.git"), name: "repo", isDefault: true)
            XCTAssertTrue(harness.shell.workspaceStore.setAnchors([.folder(harness.repo), repository], forProfile: lead.space))
            try merge(7, into: harness.repo)
            let named = try propose(brick("docs index", proof: 7, repo: "repo"), in: harness, lead: lead)
            XCTAssertFalse(named.isError, named.text)
            let unnamed = try propose(brick("search target", proof: 7), in: harness, lead: lead)
            XCTAssertFalse(unnamed.isError, unnamed.text)
            let folder = try XCTUnwrap(SpaceAnchor.folder(harness.repo).key)
            XCTAssertTrue(harness.shell.workspaceStore.makeDefaultAnchor(key: folder, inProfile: lead.space))
            let folderDefault = try propose(brick("readme", proof: 7), in: harness, lead: lead)
            XCTAssertFalse(folderDefault.isError, folderDefault.text)
            XCTAssertEqual(try proposedAnchors(in: lead.space), [repository.key, repository.key, repository.key])
            let unknown = try harness.callLeadTool(LeadTools.proposeBrick, brick("web docs", proof: 7, repo: "web"), lead: lead)
            XCTAssertEqual(unknown.text, "This space has no repository named web: pass repo, or its owner/name on GitHub.")
        }
    }

    /// Two repositories of one name in two places: left out, the default;
    /// named, refused with the paths that name each.
    func testTwoRepositoriesOfOneNameAreToldApartByTheirPaths() throws {
        try UIFlowHarness.run { harness in
            let lead = try harness.makeLead()
            let first = try repository(at: harness.root + "/a/app", merging: 7)
            var second = try repository(at: harness.root + "/b/app", merging: 8)
            second.isDefault = true
            XCTAssertTrue(harness.shell.workspaceStore.setAnchors([first, second], forProfile: lead.space))
            let unnamed = try propose(brick("app docs", proof: 8), in: harness, lead: lead)
            XCTAssertFalse(unnamed.isError, unnamed.text)
            let named = try harness.callLeadTool(LeadTools.proposeBrick, brick("app index", proof: 7, repo: "app"), lead: lead)
            let paths = "\(harness.root)/a/app, \(harness.root)/b/app"
            XCTAssertEqual(named.text, "2 anchors of this space are named app: pass the path of the one you mean (\(paths)).")
            let byPath = try propose(brick("app index", proof: 7, repo: harness.root + "/a/app"), in: harness, lead: lead)
            XCTAssertFalse(byPath.isError, byPath.text)
            XCTAssertEqual(try proposedAnchors(in: lead.space), [second.key, first.key])
        }
    }

    /// owner/name finds the repository whose remote it is, whatever its
    /// folder is called; remotes git can't read are said so.
    func testABrickNamesItsRepositoryByItsRemote() throws {
        try UIFlowHarness.run { harness in
            let lead = try harness.makeLead()
            let widgets = try repository(at: harness.root + "/widgets", merging: 7)
            try UIFlowHarness.git(["remote", "add", "origin", "https://github.com/Acme/Gizmo.git"], at: harness.root + "/widgets")
            XCTAssertTrue(harness.shell.workspaceStore.addAnchor(widgets, toProfile: lead.space))
            let proposed = try propose(brick("gizmo docs", proof: 7, repo: "acme/gizmo"), in: harness, lead: lead)
            XCTAssertFalse(proposed.isError, proposed.text)
            XCTAssertEqual(try proposedAnchors(in: lead.space), [widgets.key])
            let unknown = try propose(brick("gadget docs", proof: 7, repo: "acme/gadget"), in: harness, lead: lead)
            XCTAssertTrue(unknown.text.hasPrefix("Nirux finds no repository of this space on acme/gadget"), unknown.text)

            let broken = try repository(at: harness.root + "/broken", merging: 7)
            try Data("[remote\n".utf8).write(to: URL(fileURLWithPath: harness.root + "/broken/.git/config"))
            XCTAssertTrue(harness.shell.workspaceStore.addAnchor(broken, toProfile: lead.space))
            let unread = try harness.callLeadTool(LeadTools.proposeBrick, brick("gadget docs", proof: 7, repo: "acme/gadget"), lead: lead)
            XCTAssertTrue(unread.text.hasPrefix("Nirux couldn’t read the remotes of broken"), unread.text)
        }
    }

    /// A folder elsewhere with the repository's name: start_task doesn't
    /// pick, and the repository's path starts the task there.
    func testStartTaskTellsTwoPlacesOfOneNameApartByTheirPaths() throws {
        try UIFlowHarness.run { harness in
            let lead = try harness.makeLead()
            let folder = harness.root + "/other/repo"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            let repository = SpaceAnchor(kind: .gitRepository(commonDir: harness.repo + "/.git"), name: "repo", isDefault: true)
            XCTAssertTrue(harness.shell.workspaceStore.setAnchors([.folder(folder), repository], forProfile: lead.space))
            let named = try harness.callLeadTool(LeadTools.startTask, ["description": "Index the docs", "repo": "repo"], lead: lead)
            XCTAssertEqual(named.text, "2 anchors of this space are named repo: pass the path of the one you mean (\(folder), \(harness.repo)).")
            let started = try harness.callLeadTool(
                LeadTools.startTask, ["description": "Index the docs", "repo": harness.repo], lead: lead, timeout: 180
            )
            XCTAssertFalse(started.isError, started.text)
            let task = try XCTUnwrap(harness.shell.workspaces.first { $0.title == "Index the docs" })
            XCTAssertFalse(task.isFolderTask, task.cwd)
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
            XCTAssertEqual(refused.text, "notes is a folder, not a git repository: it has no history to hold PR #7. "
                + "A folder's brick rests on file, text, test, page or said proofs. Or name a git repository of this space with repo.")
            XCTAssertEqual(try proposedAnchors(in: lead.space), [])
        }
    }
}
