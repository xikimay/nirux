import XCTest
@testable import Nirux

final class MergeQueueSetupTests: XCTestCase {
    private func setup(
        required: [String] = [], merged: [[String: GitHub.CheckResult]] = [["test": .success, "lint": .success], ["test": .success, "lint": .failure]],
        statuses: Set<String> = [], workflows: [String] = ["main.yml", "test.yml"], _ change: (inout MergeQueueSetup) -> Void = { _ in }
    ) -> MergeQueueSetup {
        var setup = MergeQueueSetup(repository: "acme/widgets", baseBranch: "main")
        setup.required = required
        setup.merged = merged.map { runs in
            .init(runs: runs.sorted { $0.key < $1.key }.map { GitHub.Check(name: $0.key, workflowName: "Tests", result: $0.value, startedAt: nil, url: nil) }, statuses: statuses)
        }
        setup.workflows = workflows
        change(&setup)
        return setup
    }

    private func refusal(_ body: () throws -> BoardConfig) -> String? {
        do { _ = try body() } catch { return (error as? LeadTools.ArgumentProblem)?.message }
        return nil
    }

    func testItWaitsForWhatGitHubRequiresElseForWhatIsAlwaysGreen() throws {
        XCTAssertEqual(try setup(required: ["lint"]).fill(nil, checks: [], postMergeWorkflow: .unset).requiredChecks, ["lint"])
        let config = try setup().fill(nil, checks: [], postMergeWorkflow: .unset)
        XCTAssertEqual(config, BoardConfig(repository: "acme/widgets", baseBranch: "main", requiredChecks: ["test"]))
        XCTAssertEqual(try setup().fill(nil, checks: ["lint"], postMergeWorkflow: .unset).requiredChecks, ["test", "lint"])
        XCTAssertEqual(try setup().fill(BoardConfig(requiredChecks: []), checks: [], postMergeWorkflow: .unset), config, "saved with none")
    }

    /// The queue never takes a commit status for green: it would wait for ever.
    func testACommitStatusIsLeftToGitHub() throws {
        let setup = setup(required: ["ci/legacy", "test"], statuses: ["ci/legacy"])
        let config = try setup.fill(nil, checks: [], postMergeWorkflow: .noWorkflow)
        XCTAssertEqual(config.requiredChecks, ["test"])
        XCTAssertTrue(setup.text(config).contains("Left out: ci/legacy"), setup.text(config))
        XCTAssertNotNil(refusal { try setup.fill(nil, checks: ["ci/legacy"], postMergeWorkflow: .unset) })
    }

    /// Required, but by none of the last pull requests: it may be either.
    func testARequiredNameNeverSeenIsLeftOutAndSaid() throws {
        let setup = setup(required: ["test", "e2e"])
        let config = try setup.fill(nil, checks: [], postMergeWorkflow: .noWorkflow)
        XCTAssertEqual(config.requiredChecks, ["test"])
        XCTAssertTrue(setup.text(config).contains("Left out: e2e"), setup.text(config))
        let asked = try setup.fill(config, checks: ["e2e"], postMergeWorkflow: .unset)
        XCTAssertEqual(asked.requiredChecks, ["test", "e2e"])
        XCTAssertFalse(setup.text(asked).contains("Left out"), setup.text(asked))
        let new = try XCTUnwrap(refusal { try self.setup(required: ["e2e"], merged: []).fill(nil, checks: [], postMergeWorkflow: .noWorkflow) })
        XCTAssertTrue(new.contains("GitHub requires “e2e”"), new)
    }

    /// A run "(selected)" counts for a check only where its full run isn't there, as the queue reads it.
    func testASelectedRunNeverHidesTheFullOne() throws {
        let both = setup(merged: [["test": .skipped, "test (selected)": .success]])
        XCTAssertEqual(both.alwaysGreen, [])
        let literal = setup(required: ["test (selected)"], merged: [["test (selected)": .success]])
        XCTAssertEqual(try literal.fill(nil, checks: [], postMergeWorkflow: .unset).requiredChecks, ["test (selected)"])
        let selected = setup(merged: [["test (selected)": .success, "lint": .success]])
        XCTAssertEqual(try selected.fill(nil, checks: ["test (selected)"], postMergeWorkflow: .unset).requiredChecks, ["lint", "test"])
    }

    /// Skipped or not run, GitHub may merge without it; the queue would stop.
    func testACheckThatIsNotAlwaysGreenIsSaid() throws {
        let setup = setup(required: ["e2e", "test"], merged: [["test": .success, "e2e": .success, "ios": .success], ["test": .success, "e2e": .skipped]])
        let config = try setup.fill(nil, checks: ["ios"], postMergeWorkflow: .noWorkflow)
        XCTAssertEqual(config.requiredChecks, ["e2e", "test", "ios"])
        XCTAssertTrue(setup.text(config).contains("(skipped, failed or not run): e2e, ios."), setup.text(config))
    }

    func testOnlyWhatGitHubHasIsTaken() throws {
        let check = try XCTUnwrap(refusal { try setup().fill(nil, checks: ["tset"], postMergeWorkflow: .unset) })
        XCTAssertTrue(check.contains("“tset”") && check.contains("“lint”, “test”"), check)
        let file = try XCTUnwrap(refusal { try setup().fill(nil, checks: [], postMergeWorkflow: .workflow("deploy.yml")) })
        XCTAssertTrue(file.contains("It has main.yml, test.yml."), file)
        XCTAssertNotNil(refusal { try setup(merged: []).fill(nil, checks: [], postMergeWorkflow: .noWorkflow) }, "no check to wait for")
        XCTAssertNotNil(refusal { try setup { $0.canMerge = false }.fill(nil, checks: [], postMergeWorkflow: .noWorkflow) })
        XCTAssertNotNil(refusal { try setup { $0.mergeMethods = [] }.fill(nil, checks: [], postMergeWorkflow: .noWorkflow) })
        XCTAssertEqual(try setup { $0.mergeMethods = [.squash] }.fill(nil, checks: [], postMergeWorkflow: .noWorkflow).mergeMethod, .squash)
    }

    func testTheWorkflowAfterAMergeIsNeverGuessed() throws {
        let setup = setup()
        let config = try setup.fill(nil, checks: [], postMergeWorkflow: .unset)
        XCTAssertEqual(config.postMergeWorkflow, .unset)
        XCTAssertTrue(setup.text(config).contains("main has main.yml, test.yml."), setup.text(config))
        XCTAssertEqual(try setup.fill(config, checks: [], postMergeWorkflow: .workflow("main.yml")).postMergeWorkflow, .workflow("main.yml"))
    }

    func testWhatTheUserChoseStays() throws {
        let saved = BoardConfig(repository: "acme/widgets", baseBranch: "main", requiredChecks: ["docs"], postMergeWorkflow: .noWorkflow, mergeMethod: .squash)
        var filled = saved
        filled.requiredChecks = ["docs", "lint", "test"]
        XCTAssertEqual(try setup(required: ["lint"]).fill(saved, checks: ["test"], postMergeWorkflow: .unset), filled)
        XCTAssertNotNil(refusal { try setup().fill(saved, checks: [], postMergeWorkflow: .workflow("main.yml")) })
        var narrowed = saved
        narrowed.requiredChecks = ["Tests / test"]
        XCTAssertEqual(try setup(required: ["test"]).fill(narrowed, checks: [], postMergeWorkflow: .unset), narrowed, "one workflow's test")
        narrowed.requiredChecks = ["build / test"]
        XCTAssertEqual(
            try setup(required: ["test"]).fill(narrowed, checks: [], postMergeWorkflow: .unset).requiredChecks, ["build / test", "test"], "another check"
        )
        XCTAssertTrue(setup().isReady(saved))
        let linear = setup { $0.mergeMethods = [.merge] }
        XCTAssertFalse(linear.isReady(saved), "GitHub refuses the method the user chose")
        XCTAssertTrue(linear.text(saved).contains("squash, which GitHub refuses on main"), linear.text(saved))
        filled.checksTimeoutMinutes = 0
        XCTAssertNotNil(refusal { try setup().fill(filled, checks: [], postMergeWorkflow: .unset) })
    }

    // MARK: - gh

    /// Each answer by a part of its path; 404 for the rest.
    private static func gh(_ answers: [String: String]) -> GitHub.CLI.Runner {
        { call in
            let line = call.arguments.joined(separator: " ")
            guard let answer = answers.filter({ line.hasSuffix($0.key) || line.contains($0.key) && !line.hasSuffix("/protection") }).max(by: { $0.key.count < $1.key.count })?.value else {
                return .success(.init(status: 1, standardOutput: Data(#"{"message": "Not Found", "status": "404"}"#.utf8), standardError: Data("gh: Not Found (HTTP 404)".utf8)))
            }
            return .success(.init(status: 0, standardOutput: Data(answer.utf8), standardError: Data()))
        }
    }

    static let answers = [
        "repos/Acme/widgets/branches/": #"{"protection": {"required_status_checks": {"contexts": ["test"]}}}"#,
        "repos/Acme/widgets/rules/": #"[{"type": "required_status_checks", "parameters": {"required_status_checks": [{"context": "lint"}, {"context": "test"}]}}, {"type": "required_linear_history"}]"#,
        "pr list": #"[{"statusCheckRollup": [{"__typename": "CheckRun", "name": "test", "workflowName": "Tests", "status": "COMPLETED", "conclusion": "SUCCESS"}, {"__typename": "StatusContext", "context": "ci/legacy", "state": "SUCCESS"}]}]"#,
        "graphql": #"{"data": {"repository": {"mergeQueue": null}}}"#,
        "contents/.github/workflows": #"[{"type": "file", "name": "test.yml"}, {"type": "file", "name": "README.md"}, {"type": "dir", "name": "lib"}]"#
    ]

    private func read(_ facts: String?, base: String? = nil, _ more: [String: String] = MergeQueueSetupTests.answers) throws -> MergeQueueSetup {
        // The repository's own path is every other one's start: asked last.
        let gh = Self.gh(more)
        return try MergeQueueSetup.read(XCTUnwrap(GitHubRepository(ownerAndName: "Acme/widgets")), named: "Acme/widgets", baseBranch: base) { call in
            guard call.arguments.last == "repos/Acme/widgets", let facts else { return gh(call) }
            return .success(.init(status: 0, standardOutput: Data(facts.utf8), standardError: Data()))
        }
    }

    func testItReadsTheRepositoryFromGitHub() throws {
        let facts = #"{"full_name": "Acme/Widgets", "default_branch": "trunk", "allow_squash_merge": true, "permissions": {"push": true}}"#
        let setup = try read(facts)
        XCTAssertEqual(setup.baseBranch, "trunk")
        XCTAssertEqual(setup.required, ["test", "lint"])
        XCTAssertEqual(setup.mergeMethods, [.squash], "its history is linear")
        XCTAssertEqual(setup.workflows, ["test.yml"])
        XCTAssertEqual(setup.seen, ["test"])
        XCTAssertEqual(setup.merged.first?.statuses, ["ci/legacy"])
        XCTAssertEqual(setup.unread, [.merging], "GitHub keeps allow_merge_commit from this account")
        // No rulesets, no workflows: GitHub answers 404.
        let bare = try read(facts, base: "next", Self.answers.filter { $0.key.hasSuffix("branches/") || ["pr list", "graphql"].contains($0.key) })
        XCTAssertEqual(bare.baseBranch, "next")
        XCTAssertEqual(bare.required, ["test"])
        XCTAssertEqual(bare.workflows, [])
    }

    func testAClassicProtectionsLinearHistoryIsRead() throws {
        let facts = #"{"full_name": "Acme/widgets", "default_branch": "main", "allow_merge_commit": true, "allow_squash_merge": true}"#
        var answers = Self.answers
        answers["repos/Acme/widgets/rules/"] = "[]"
        answers["repos/Acme/widgets/branches/"] = #"{"protection": {"enabled": true}}"#
        let hidden = try read(facts, answers)
        XCTAssertEqual(hidden.mergeMethods, [.merge, .squash])
        XCTAssertEqual(hidden.unread, [.merging])
        answers["branches/main/protection"] = #"{"required_linear_history": {"enabled": true}}"#
        let seen = try read(facts, answers)
        XCTAssertEqual(seen.mergeMethods, [.squash])
        XCTAssertEqual(seen.unread, [])
    }

    func testWhatGitHubKeepsToItselfIsNotNone() throws {
        let setup = setup(workflows: []) { $0.unread = [.rulesets, .workflows] }
        let text = setup.text(try setup.fill(nil, checks: [], postMergeWorkflow: .unset))
        XCTAssertFalse(text.contains("GitHub requires none") || text.contains("has no workflow"), text)
        XCTAssertTrue(text.contains("can't read the rulesets, the workflows of main"), text)
    }

    /// A 403 is a refusal, except from a plan that has no rulesets.
    func testARefusedReadIsTold() throws {
        for (message, unread) in [("Resource not accessible by personal access token", Set([MergeQueueSetup.Unread.rulesets])),
                                  ("Upgrade to GitHub Pro or make this repository public to enable this feature.", [])] {
            let setup = try MergeQueueSetup.read(XCTUnwrap(GitHubRepository(ownerAndName: "Acme/widgets")), named: "Acme/widgets", baseBranch: nil) { call in
                if call.arguments.last == "repos/Acme/widgets" {
                    let facts = #"{"full_name": "Acme/widgets", "default_branch": "main", "allow_merge_commit": true}"#
                    return .success(.init(status: 0, standardOutput: Data(facts.utf8), standardError: Data()))
                }
                guard call.arguments.contains(where: { $0.contains("/rules/") }) else { return Self.gh(Self.answers)(call) }
                return .success(.init(status: 1, standardOutput: Data(#"{"message": "\#(message)", "status": "403"}"#.utf8), standardError: Data("gh: \(message) (HTTP 403)".utf8)))
            }
            XCTAssertEqual(setup.unread, unread, message)
        }
    }

    func testARenamedRepositoryOrAMissingBranchIsRefused() {
        XCTAssertThrowsError(try read(#"{"full_name": "Acme/gadgets", "default_branch": "main"}"#)) {
            XCTAssertTrue(($0 as? LeadTools.ArgumentProblem)?.message.contains("Acme/gadgets") == true, "\($0)")
        }
        XCTAssertThrowsError(try read(#"{"full_name": "Acme/widgets", "default_branch": "main"}"#, [:])) {
            guard case GitHub.CLI.Failure.refused(status: 404?, _) = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try read(nil, [:]))
    }

    /// The queue would stop as it starts.
    func testABaseWithGitHubsOwnQueueIsRefused() {
        for (path, answer) in [
            "repos/Acme/widgets/rules/": #"[{"type": "merge_queue"}]"#, "graphql": #"{"data": {"repository": {"mergeQueue": {"id": "MQ_1"}}}}"#
        ] {
            var answers = Self.answers
            answers[path] = answer
            XCTAssertThrowsError(try read(#"{"full_name": "Acme/widgets", "default_branch": "main"}"#, answers), path) {
                XCTAssertTrue(($0 as? LeadTools.ArgumentProblem)?.message.contains("GitHub's own merge queue") == true, "\($0)")
            }
        }
    }

    /// As the queue reads them: "test (selected)" stands in for `test`, and nothing waits for what runs once merged.
    func testOnlyWhatRanBeforeTheMergeCountsUnderItsFullName() throws {
        var answers = Self.answers
        answers["pr list"] = #"""
            [{"mergedAt": "2026-01-02T10:00:00Z", "statusCheckRollup": [
              {"name": "test (selected)", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-01-02T09:00:00Z"},
              {"name": "cleanup", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-01-02T10:00:03Z"}
            ]}]
            """#
        XCTAssertEqual(try read(#"{"full_name": "Acme/widgets", "default_branch": "main"}"#, answers).alwaysGreen, ["test"])
    }
}
