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

    func testTheLeadCanStartFromEmptyAndOnlyLinkedSessionsCanNote() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-product-tools-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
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
        XCTAssertEqual([listed(lead), listed(task)], [ProductTools.names, []])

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

        try Data(#"{"workspaces": [{"id": "mac", "profileID": "other"}]}"#.utf8)
            .write(to: folder.appendingPathComponent("state.json"), options: .atomic)
        waitUntil("moved to another space, it lost its task") { told.withLock { $0.last } == "task false" }
        XCTAssertEqual(listed(task), [])
    }

    func testANoteAskedInOneSpaceIsNeverWrittenInTheNext() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            let other = shell.workspaceStore.createProfile(named: "Other", anchors: [], select: false).id
            let (session, agent) = (UUID().uuidString, UUID().uuidString)
            shell.addWorkspace(title: "Mac", cwd: harness.repo, profileID: lead.space, workspaceID: session, initialAgentUUID: agent)
            let workspace = try XCTUnwrap(shell.workspaces.first { $0.id == session })
            let stores = try [lead.space, other].map { try XCTUnwrap(ProductRegister.Store(spaceID: $0)) }
            for store in stores {
                let id = UUID()
                try store.update {
                    try $0.add(.init(title: "Pair two Macs"), id: id, at: Date())
                    try $0.record(.session(id: session, title: "Mac"), on: id, at: Date())
                }
            }
            let before = try stores.map { try $0.load() }

            let folder = URL(fileURLWithPath: harness.root).appendingPathComponent("server")
            let server = context([
                "NIRUX_PROFILE_ID": lead.space, "NIRUX_WORKSPACE_ID": session, "NIRUX_AGENT_UUID": agent,
                NiruxLaunchAuthorization.environmentKey: "launch"
            ], in: folder)
            @MainActor func note(_ text: String, meanwhile: () -> Void = {}) throws -> String {
                let call = try JSONSerialization.data(withJSONObject: [
                    "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                    "params": ["name": ProductTools.productNote, "arguments": ["task": "P-1", "text": text]]
                ] as [String: Any])
                let reply = OSAllocatedUnfairLock(initialState: Data?.none)
                DispatchQueue.global().async {
                    let data = NiruxMCPServer.reply(to: call, context: server)
                    reply.withLock { $0 = data }
                }
                harness.waitUntil("the answer to “\(text)”") {
                    for request in LeadChannel.takeRequests(stateDirectory: folder) {
                        meanwhile()
                        shell.handleLeadRequest(request) { text, isError in
                            LeadChannel.respond(.init(id: request.id, text: text, isError: isError), stateDirectory: folder)
                        }
                    }
                    return reply.withLock { $0 != nil }
                }
                return String(decoding: try XCTUnwrap(reply.withLock { $0 }), as: UTF8.self)
            }
            let refused = try note("Keys rotate") { workspace.profileID = other }
            XCTAssertTrue(refused.contains("your session changed space since it asked"), refused)
            XCTAssertEqual(try stores.map { try $0.load() }, before)

            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(#"{"workspaces": [{"id": "\#(session)", "profileID": "\#(other)"}]}"#.utf8)
                .write(to: folder.appendingPathComponent("state.json"), options: .atomic)
            let noted = try note("Codes expire")
            XCTAssertTrue(noted.contains("Noted on P-1"), noted)
            XCTAssertEqual(try stores[0].load(), before[0])
            let last = try stores[1].load().tasks(ofSession: session).first?.events.last?.change
            XCTAssertEqual(last, .learned(session: session, text: "Codes expire"))
        }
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
            XCTAssertEqual(view.status(item).word, "Delegate")
            view.today(item)
            XCTAssertNil(shell.newTaskPanel, "not before it is taken")
            XCTAssertNil(view.day?.line(item.dayID))
            XCTAssertNotNil(UIFlowHarness.descendant(of: view, as: NSButton.self) { $0.title == "Link…" })
            XCTAssertNotNil(UIFlowHarness.descendant(of: view, as: NSButton.self) { $0.title == "+ Delegate" })
            let work = ["Verify myself…", "Today"]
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
            try shell.recordProductStart(session, title: workspace.title, task: item.id, in: lead.space)
            XCTAssertEqual(try note("Keys rotate").text, "Noted on P-2 for the sessions that follow.")
            XCTAssertFalse(try note("They expire too").isError)
            workspace.profileID = WorkspaceProfile.defaultID
            XCTAssertTrue(try note("From elsewhere").isError, "a space's Product is its own")
            workspace.profileID = lead.space
            XCTAssertTrue(try harness.callLeadTool(ProductTools.proposeProduct, proposal, from: workspace, agentUUID: agent).isError)
            let read = try harness.callLeadTool(ProductTools.readProduct, ["task": "P-2"], lead: lead)
            XCTAssertTrue(read.text.hasSuffix("Noted, newest first:\n- Mac: They expire too\n- Mac: Keys rotate"), read.text)
        }
    }
}
