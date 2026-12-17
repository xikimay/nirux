import AppKit
import XCTest
@testable import Nirux

@MainActor
final class ProductAutomationTests: XCTestCase {
    func testProductExample() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: shell.activeProfileID))
            let titles = ["Search", "Keyboard shortcuts", "Offline mode", "Export", "Quick switch",
                          "Reply from the phone", "Session history", "Lead across repositories", "Product automation"]
            let now = Date()
            let register = try store.update { register in
                for title in titles {
                    try register.add(.init(title: title, criteria: ["Works on both devices"]), id: UUID(), by: .lead, at: now)
                }
            }
            let mac = "https://github.com/example/mac/pull/42"
            let web = "https://github.com/example/web/pull/42"
            let a = String(repeating: "a1", count: 20), b = String(repeating: "b2", count: 20)
            try store.update { current in
                for index in 5...8 {
                    let task = register.items[index]
                    let sessions = index == 7 ? ["Mac Lead", "Web Lead"] : [titles[index]]
                    try current.associate(sessions.map { .init(id: $0, title: $0) }, on: task.id, by: .lead, at: now)
                }
                let reply = register.items[5].id
                try current.record(.checked(criterion: "Works on both devices", passed: true, seen: .init(note: "Reply received")), on: reply, at: now)
                try current.record(.delivered(version: "1.2"), on: reply, at: now)
                try current.settle(register.items[6].id, [.init(number: 7, url: "https://github.com/example/mac/pull/7", state: .merged)], at: now)
                try current.settle(register.items[7].id, [
                    .init(number: 42, url: mac, state: .carried, head: a, tests: [.init("Mac tests", .passed)], build: 202612160100),
                    .init(number: 42, url: web, state: .open, head: b, tests: [.init("Web tests", .failed)])
                ], at: now)
                try current.settle(register.items[8].id, [.init(number: 9, url: "https://github.com/example/mac/pull/9", state: .open,
                                                               head: b, tests: [.init("Mac tests", .pending)])], at: now)
            }
            shell.mergeWaitLookUp = { _ in .success(nil) }
            shell.productCheck = { _, _ in nil }
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            view.setFrameSize(NSSize(width: 1060, height: 800))
            view.select(register.items[7].id)
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(view.register.items.suffix(4).map(\.stage), [.delivered, .proof, .build, .build])
            XCTAssertEqual(view.selected?.sessions.count, 2)
            XCTAssertEqual(view.selected?.pullRequests.map(\.url), [mac, web])
            XCTAssertEqual(view.status(try XCTUnwrap(view.selected)).word, "Fix CI")
            if let file = ProcessInfo.processInfo.environment["PRODUCT_EXAMPLE"] {
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: file))
            }
        }
    }

    func testLeadFromEmptyRetrySubtaskFixAndTechnicalWork() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: lead.space))
            let first: [String: Any] = ["description": "Reply from phone", "product": [
                "key": "phone", "title": "Phone replies", "criteria": ["Both answer"], "launch": "phone-1"
            ] as [String: Any]]
            let answer = try harness.callLeadTool(LeadTools.startTask, first, lead: lead)
            XCTAssertFalse(answer.isError, answer.text)
            let saved = try store.load()
            let session = try XCTUnwrap(saved.items.first?.sessions.first)
            let parent = try XCTUnwrap(shell.workspaces.first { $0.id == session.id })
            let agent = try XCTUnwrap(parent.columns.first?.agentUUID)
            let count = shell.workspaces.count
            let retry = try harness.callLeadTool(LeadTools.startTask, first, lead: lead)
            XCTAssertTrue(retry.text.contains(session.id), retry.text)
            XCTAssertEqual(shell.workspaces.count, count)
            XCTAssertEqual(try store.load(), saved)
            XCTAssertTrue(try harness.callLeadTool(LeadTools.startTask, first, from: parent, agentUUID: agent).isError)
            let child = try harness.callLeadTool(LeadTools.startTask, ["description": "Test phone replies"], from: parent, agentUUID: agent)
            XCTAssertFalse(child.isError, child.text)
            let fix = try harness.callLeadTool(LeadTools.startTask, [
                "description": "Fix reply", "product": ["task": "P-1", "launch": "phone-2"]
            ], lead: lead)
            XCTAssertFalse(fix.isError, fix.text)
            let updated = try store.load()
            XCTAssertEqual(updated.items.count, 1)
            XCTAssertEqual(updated.items.first?.sessions.count, 3)
            XCTAssertFalse(try XCTUnwrap(updated.items.first).events.contains { $0.by == .user })
            let technical = try harness.callLeadTool(LeadTools.startTask, ["description": "Inspect the logs"], lead: lead)
            XCTAssertFalse(technical.isError, technical.text)
            XCTAssertEqual(try store.load(), updated)
        }
    }

    func testProposalCancellationFailedStartAndP9Recovery() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: lead.space))
            try store.update { register in
                for n in 1...9 { try register.add(.init(title: "Request \(n)"), id: UUID(), by: .lead, at: Date()) }
            }
            let request: [String: Any] = ["description": "Automate Product", "product": ["task": "P-9", "launch": "tracking"]]
            let bad: [String: Any] = ["description": "Automate Product", "product": ["task": "P-9", "launch": "wrong-repo"]]
            let failure = try harness.callLeadTool(LeadTools.startTask, bad.merging(["repo": "missing"]) { $1 }, lead: lead)
            XCTAssertTrue(failure.isError)
            XCTAssertTrue(try harness.callLeadTool(LeadTools.startTask, bad, lead: lead).isError, "a different repo needs a different launch")
            XCTAssertEqual(try store.load().items.last?.stage, .brief)
            shell.changeSpaceDefaults(spaceID: lead.space) { $0.leadStartsTasks = false }
            for _ in 0..<2 {
                let proposed = try harness.callLeadTool(LeadTools.startTask, request, lead: lead)
                XCTAssertFalse(proposed.isError, proposed.text)
            }
            XCTAssertTrue(shell.pendingLeadProposals.isEmpty)
            try XCTUnwrap(shell.newTaskPanel).cancelAction(nil)
            XCTAssertNil(shell.newTaskPanel)
            XCTAssertEqual(try store.load().items.last?.sessions, [])
            _ = try harness.callLeadTool(LeadTools.startTask, request, lead: lead)
            let panel = try XCTUnwrap(shell.newTaskPanel)
            let reservation = try XCTUnwrap(panel.productStart)
            harness.waitUntil("repository available") { panel.info != nil }
            panel.startAction(nil)
            harness.waitUntil("P-9 received its session", timeout: .gitWork) {
                (try? store.load().items.last?.sessions.first?.id) == reservation.workspace
            }
            XCTAssertEqual(try store.load().items.count, 9)
            XCTAssertEqual(try store.load().items.last?.events.last?.by, .nirux)
            let again = try harness.callLeadTool(LeadTools.startTask, request, lead: lead)
            XCTAssertTrue(again.text.contains(reservation.workspace), again.text)
            XCTAssertNil(shell.newTaskPanel)
        }
    }

    func testProposedLinkIsCheckedAgainInProductAndUndoSurvivesALeadRetry() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: lead.space))
            let id = UUID()
            try store.update { try $0.add(.init(title: "History"), id: id, by: .lead, at: Date()) }
            let session = UUID().uuidString
            shell.addWorkspace(title: "History", cwd: harness.repo, profileID: lead.space, workspaceID: session, activate: false)
            let workspace = try XCTUnwrap(shell.workspaces.first { $0.id == session })
            let other = shell.workspaceStore.createProfile(named: "Other", anchors: [], select: false).id
            let request: [String: Any] = ["task": "P-1", "sessions": [session], "suggest": true]
            let proposed = try harness.callLeadTool(ProductTools.linkProduct, request, lead: lead)
            XCTAssertFalse(proposed.isError, proposed.text)
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            view.select(id)
            @MainActor func press(_ title: String, line: UInt = #line) throws {
                try XCTUnwrap(UIFlowHarness.button(titled: title, in: view.inspector), title, line: line).performClick(nil)
            }
            XCTAssertEqual(view.status(try XCTUnwrap(view.selected)).word, "Review links")
            workspace.profileID = other
            try press("Link")
            XCTAssertEqual(try store.load().item(id)?.sessions, [])
            workspace.profileID = lead.space
            try press("Link")
            XCTAssertEqual(try store.load().item(id)?.sessions.map(\.id), [session])
            try press("Undo links")
            XCTAssertTrue(try harness.callLeadTool(ProductTools.linkProduct, request, lead: lead).isError)
            XCTAssertEqual(try store.load().item(id)?.sessions, [])
            XCTAssertEqual(try store.load().item(id)?.suggestions, [])
        }
    }

    func testClosedSessionsInTwoRepositoriesFollowTheirOwnCommitsWithoutTheView() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: lead.space))
            let other = shell.workspaceStore.createProfile(named: "Other", anchors: [], select: false).id
            let elsewhere = try XCTUnwrap(ProductRegister.Store(spaceID: other))
            for file in [store, elsewhere] {
                try file.update { register in
                    for n in 1...8 { try register.add(.init(title: "Request \(n)"), id: UUID(), by: .lead, at: Date()) }
                }
            }
            let mac = "https://github.com/acme/mac/pull/42", web = "https://github.com/acme/web/pull/42"
            let sha = String(repeating: "a", count: 40), next = String(repeating: "b", count: 40)
            for (id, space, url) in [("mac", lead.space, mac), ("web", lead.space, web), ("other", other, web)] {
                shell.sessionLedger.record(.init(
                    agent: .codex, sessionID: id, event: .turnComplete, source: nil, timestamp: 100,
                    agentProcess: .init(pid: 100, startedAt: 1), name: nil, cwd: harness.repo, transcriptPath: nil,
                    checkout: .init(branch: id, worktreeRoot: harness.repo, mainCheckout: nil, repository: nil, head: sha),
                    pullRequest: .init(number: 42, url: url, state: "OPEN"), workspaceID: id, workspaceTitle: "Lead changes",
                    agentUUID: id, columnIndex: 0
                ), spaceID: space)
            }
            shell.sessionLedger.closeSessions(notRunningIn: [:], at: 101)
            @MainActor func link(_ ids: [String], task: String = "P-8") throws -> Bool {
                try harness.callLeadTool(ProductTools.linkProduct, ["task": task, "sessions": ids], lead: lead).isError
            }
            XCTAssertTrue(try link(["mac", "other"]))
            XCTAssertEqual(try store.load().items.last?.sessions, [])
            XCTAssertFalse(try link(["mac", "web"]))
            XCTAssertFalse(try link(["mac", "web"]))
            XCTAssertFalse(try link(["mac"], task: "P-7"))
            XCTAssertEqual(try store.load().items[6].sessions, [])
            XCTAssertEqual(try store.load().items[6].suggestions.first?.id, "mac")
            XCTAssertEqual(try elsewhere.load().items.last?.sessions, [])
            XCTAssertNil(shell.productRegister)
            shell.sideEffects.appIsActive = { true }
            shell.mergeWaitLookUp = { url in .success(.init(number: 42, state: .open, url: url, head: sha)) }
            shell.productCheck = { url, head in head == sha ? [.init("Tests", url == mac ? .failed : .skipped)] : nil }
            @MainActor func refresh() throws -> ProductTask {
                shell.refreshProductEvidence(at: max(Date(), shell.nextProductRead))
                harness.waitUntil("Product read completed") { shell.productReads.isEmpty }
                return try XCTUnwrap(store.load().items.last)
            }
            let failed = try refresh()
            XCTAssertEqual(failed.sessions.count, 2)
            XCTAssertEqual(failed.pullRequests.flatMap(\.tests).map(\.result), [.failed, .skipped])
            shell.mergeWaitLookUp = { url in .success(.init(number: 42, state: .merged, url: url, head: url == mac ? next : sha)) }
            shell.productCheck = { url, head in head == (url == mac ? next : sha) ? [.init("Tests", .passed)] : nil }
            let cache = URL(fileURLWithPath: harness.root).appendingPathComponent("changelog.json")
            let data = try JSONEncoder().encode(Changelog(entries: [
                .init(pullRequest: 42, title: "Lead", why: nil, kind: .new, build: 202612160100)
            ]))
            try data.write(to: cache)
            shell.changelogStore = ChangelogStore(feed: "https://github.com/acme/mac/releases/download/nightly/appcast.xml",
                                                  cache: cache, load: { _ in data }, onChange: {})
            let merged = try refresh()
            XCTAssertEqual(merged.pullRequests.map(\.head), [next, sha])
            XCTAssertEqual(merged.pullRequests.map(\.build), [202612160100, nil])
            XCTAssertEqual(merged.pullRequests.flatMap(\.tests).map(\.result), [.passed, .passed])
            XCTAssertEqual(merged.stage, .proof)
            XCTAssertNil(merged.delivery)
            XCTAssertEqual(try refresh(), merged)
        }
    }
}
