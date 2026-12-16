import AppKit
import os
import XCTest
@testable import Nirux

/// The product tasks' tools: who they are listed to, and what a call changes in Product (docs/design/product.md).
@MainActor
final class ProductToolsTests: XCTestCase {
    private func context(_ environment: [String: String], in folder: URL) -> NiruxMCPServer.Context {
        NiruxMCPServer.Context(
            workingDirectory: folder.path, environment: ["NIRUX_PROFILE_ID": "space"].merging(environment) { $1 },
            stateDirectory: folder, claudeProjects: folder
        )
    }

    func testTheToolsAreListedOnceProductHoldsATaskAndToTheSessionsThatWorkForOne() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-product-tools-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        func save(_ space: String, amongSpaces spaces: String) throws {
            try Data(#"{"workspaces": [{"id": "mac", "profileID": "\#(space)"}], "workspaceProfiles": [\#(spaces)]}"#.utf8)
                .write(to: folder.appendingPathComponent("state.json"), options: .atomic)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try save("space", amongSpaces: #"{"id": "space"}, {"id": "other"}"#)
        let store = try XCTUnwrap(ProductRegister.Store(spaceID: "space", stateDirectory: folder))
        let lead = context(["NIRUX_WORKSPACE_ID": "lead", "NIRUX_AGENT_UUID": "agent", LeadChannel.environmentKey: "1"], in: folder)
        let task = context(["NIRUX_WORKSPACE_ID": "mac", "NIRUX_AGENT_UUID": "agent", NiruxLaunchAuthorization.environmentKey: "launch"], in: folder)
        func listed(_ context: NiruxMCPServer.Context) -> [String] {
            context.appToolDefinitions.compactMap { $0["name"] as? String }.filter(ProductTools.names.contains)
        }
        let told = OSAllocatedUnfairLock(initialState: [String]())
        let watches = [("lead", lead), ("task", task)].flatMap { name, context in
            NiruxMCPServer.watchListing(context) { listing in told.withLock { $0.append("\(name) \(listing.worksOnProduct)") } }
        }
        defer { watches.forEach { $0.cancel() } }
        XCTAssertEqual([listed(lead), listed(task)], [[], []])

        let id = UUID()
        try store.update { try $0.add(.init(title: "Pair two Macs"), id: id, at: Date()) }
        XCTAssertEqual([listed(lead), listed(task)], [ProductTools.names, []])
        waitUntil("the Lead is told of the first task") { told.withLock { $0 } == ["lead true"] }
        try store.update { try $0.record(.session(id: "mac", title: "Mac"), on: id, at: Date()) }
        XCTAssertEqual(listed(task), [ProductTools.productNote])
        waitUntil("its agent is told") { told.withLock { $0 } == ["lead true", "task true"] }

        let defaults = try XCTUnwrap(SpaceDefaultsStore(spaceID: "space", stateDirectory: folder))
        try Data(#"{"team": false}"#.utf8).write(to: defaults.fileURL)
        XCTAssertEqual(listed(task), [ProductTools.productNote], "a note needs no team")
        for (context, tool) in [(lead, ProductTools.readProduct), (task, ProductTools.productNote)] {
            var context = context
            context.leadTimeout = 0.1
            let call = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": ["text": "x"]]] as [String: Any]
            let reply = try XCTUnwrap(NiruxMCPServer.reply(to: JSONSerialization.data(withJSONObject: call), context: context))
            XCTAssertTrue(String(decoding: reply, as: UTF8.self).contains("Nirux didn't take the call"), tool)
        }
        XCTAssertEqual(NiruxMCPServer.toolNames.filter(ProductTools.names.contains), ProductTools.names, "pre-allowed, as the other tools")

        try save("other", amongSpaces: #"{"id": "space"}, {"id": "other"}"#)
        XCTAssertEqual(task.workspaceSpaceID, "other")
        XCTAssertEqual(listed(task), [ProductTools.productNote], "in another space, it still works for its task")
        try save("other", amongSpaces: #"{"id": "other"}"#)
        waitUntil("the space is deleted, and its tasks with it") { told.withLock { $0.last } == "task false" }
        XCTAssertEqual(listed(task), [])
        try XCTUnwrap(ProductRegister.Store(spaceID: "other", stateDirectory: folder)).update {
            try $0.add(.init(title: "Pair two Macs"), id: id, at: Date())
            try $0.record(.session(id: "mac", title: "Mac"), on: id, at: Date())
        }
        waitUntil("its agent is told of its new space's task") { told.withLock { $0.last } == "task true" }
    }

    func testTheLeadProposesTheUserTakesAndTheSessionNotes() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: lead.space))
            let first = UUID()
            try store.update { try $0.add(.init(title: "Sign in"), id: first, at: Date()) }
            shell.changeSpaceDefaults(spaceID: lead.space) { $0.dayPlan = true }
            shell.selectProfile(lead.space)
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            XCTAssertEqual(view.selected?.id, first)

            let proposal = ["title": "Pair two Macs", "criteria": ["Both reply"]] as [String: Any]
            let proposed = try harness.callLeadTool(ProductTools.proposeProduct, proposal, lead: lead)
            XCTAssertFalse(proposed.isError, proposed.text)
            XCTAssertEqual(view.visible.map(\.reference).sorted(), ["P-1", "P-2"], "shown at once")
            XCTAssertEqual(view.selected?.id, first, "the selection stays")
            let refused = try harness.callLeadTool(ProductTools.productNote, ["task": "P-7", "text": "x"], lead: lead)
            XCTAssertEqual(refused.text, "There is no product task P-7: read_product lists them.")
            XCTAssertTrue(refused.isError)

            let item = try XCTUnwrap(view.register.items.last)
            view.select(item.id)
            XCTAssertEqual(view.status(item).word, "To take")
            view.delegate(item)
            view.today(item)
            XCTAssertNil(shell.newTaskPanel, "not before it is taken")
            XCTAssertNil(view.day?.line(item.dayID))
            let work = ["Verify myself…", "Link…", "+ Delegate", "Today"]
            XCTAssertNil(UIFlowHarness.descendant(of: view, as: NSButton.self) { work.contains($0.title) }?.title)
            try XCTUnwrap(UIFlowHarness.descendant(of: view.content, as: NSButton.self) { $0.title == "Take" }).performClick(nil)
            XCTAssertEqual(view.selected?.isTaken, true)
            XCTAssertEqual(try store.load().items.last?.events.last?.change, .taken)
            _ = try harness.callLeadTool(ProductTools.proposeProduct, ["title": "Reply"], lead: lead)
            view.verify(try XCTUnwrap(view.register.items.last))
            XCTAssertEqual(view.selected?.reference, "P-3")
            XCTAssertEqual(view.selected?.isTaken, true, "V takes it too")

            let agent = UUID().uuidString
            let session = UUID().uuidString
            shell.addWorkspace(title: "Mac", cwd: harness.repo, profileID: lead.space, workspaceID: session, initialAgentUUID: agent)
            let workspace = try XCTUnwrap(shell.workspaces.first { $0.id == session })
            @MainActor func note(_ text: String) throws -> (text: String, isError: Bool) {
                try harness.callLeadTool(ProductTools.productNote, ["text": text], from: workspace, agentUUID: agent)
            }
            XCTAssertTrue(try note("Too early").isError)
            shell.attachProductSession(session, to: item.id, in: lead.space)
            XCTAssertEqual(try note("Keys rotate").text, "Noted on P-2 for the sessions that follow.")
            XCTAssertFalse(try note("They expire too").isError)
            XCTAssertTrue(try harness.callLeadTool(ProductTools.proposeProduct, proposal, from: workspace, agentUUID: agent).isError)
            let read = try harness.callLeadTool(ProductTools.readProduct, ["task": "P-2"], lead: lead)
            XCTAssertTrue(read.text.hasSuffix("Noted, newest first:\n- Mac: They expire too\n- Mac: Keys rotate"), read.text)
        }
    }

    func testASessionThatChangedSpaceNotesOnItsOneTaskOrNowhere() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let left = try harness.makeLead().space
            let here = shell.workspaceStore.createProfile(named: "Two", anchors: [], select: false).id
            let stores = try [left, here].map { try XCTUnwrap(ProductRegister.Store(spaceID: $0)) }
            let tasks = [UUID(), UUID()]
            for (store, task) in zip(stores, tasks) { try store.update { try $0.add(.init(title: "Pair two Macs"), id: task, at: Date()) } }
            let agent = UUID().uuidString
            let session = UUID().uuidString
            shell.addWorkspace(title: "Mac", cwd: harness.repo, profileID: left, workspaceID: session, initialAgentUUID: agent)
            let workspace = try XCTUnwrap(shell.workspaces.first { $0.id == session })
            /// What its note changed, by store.
            @MainActor func changed(_ text: String, _ task: String? = nil) throws -> [Bool] {
                let before = try stores.map { try $0.load() }
                let arguments = ["text": text].merging(task.map { ["task": $0] } ?? [:]) { $1 }
                let answer = try harness.callLeadTool(ProductTools.productNote, arguments, from: workspace, agentUUID: agent)
                let changes = try zip(stores, before).map { try $0.load() != $1 }
                XCTAssertEqual(answer.isError, !changes.contains(true), answer.text)
                XCTAssertFalse(answer.text.contains("Two") || answer.text.contains(left) || answer.text.contains(here), answer.text)
                return changes
            }
            shell.attachProductSession(session, to: tasks[0], in: left)
            workspace.profileID = here
            XCTAssertEqual(try changed("Keys rotate"), [true, false], "moved, it still works for its task")
            shell.attachProductSession(session, to: tasks[1], in: here)
            for name in [nil, "P-1"] { XCTAssertEqual(try changed("They expire too", name), [false, false], "P-1 of which space?") }

            let third = UUID()
            try stores[0].update {
                try $0.add(.init(title: "Reply"), id: third, at: Date())
                try $0.record(.session(id: session, title: "Mac"), on: third, at: Date())
            }
            XCTAssertEqual(try changed("Threads split", "P-2"), [true, false])
            XCTAssertEqual(try stores[0].load().item(third)?.briefing?.contains("Threads split"), true)
            let other = shell.workspaceStore.createProfile(named: "Unread", anchors: [], select: false).id
            let unread = try XCTUnwrap(ProductRegister.Store(spaceID: other)).fileURL
            try FileManager.default.createDirectory(at: unread.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{".utf8).write(to: unread)
            XCTAssertEqual(try changed("Codes too", "P-2"), [false, false], "that space may hold another P-2 of its own")
        }
    }
}
