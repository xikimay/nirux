import NiruxCore
import XCTest
@testable import NiruxPhoneModel

extension PhoneTaskListTests {
    func testStoppedHistorySurvivesFollowingRelaunchAndReactivationUntilRemoval() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let stopped = (1...11).map { row("paper\($0)", space: "s", order: 0, status: "stopped") }
        let phone = try list()
        await server.list(.rows(stopped))
        await phone.load()
        let home = phone.home(.all, matching: "")
        XCTAssertFalse(home.isEmpty)
        XCTAssertEqual(home.taskCount, 0)
        XCTAssertTrue(home.ordered.isEmpty)
        XCTAssertEqual(home.historyCount, 11)
        XCTAssertEqual(home.history.first?.tasks, phone.tasks)
        let reads = await server.read
        XCTAssertTrue(reads.isEmpty)

        let task = try XCTUnwrap(phone.tasks.first)
        let image = try XCTUnwrap(NiruxCloud.Picture(id: UUID(), format: .jpeg, bytes: Data([1])))
        phone.toggleFollow(task)
        phone.space = "s"
        phone.notes.value.edit("Green", in: task.id)
        phone.notes.attach([image], in: task.id, wait: nil)
        phone.notes.finishSaving()
        let restored = try list()
        defer { restored.notes.finishSaving() }
        await restored.load()
        XCTAssertEqual(restored.home(.followed, matching: "").history.first?.tasks, [task])
        XCTAssertTrue(restored.home(.needsYou, matching: "").isEmpty)
        let followed = await server.read
        XCTAssertEqual(followed, [task.id])

        restored.setSelected(false)
        XCTAssertTrue(restored.home(.all, matching: "").isEmpty)
        let other = try list(device: "other")
        await other.load()
        XCTAssertTrue(other.home(.followed, matching: "").isEmpty)
        XCTAssertFalse(other.notes.value.hasDraft(task.id))
        restored.setSelected(true)
        await server.list(.partial)
        await restored.load()
        XCTAssertTrue(restored.incomplete)
        let active = [row(task.id, space: "s", order: 0)] + stopped.dropFirst()
        for rows in [active, stopped, active] {
            await server.list(.rows(rows))
            await restored.load()
            let updated = restored.home(.all, matching: "")
            XCTAssertEqual(updated.taskCount, rows == stopped ? 0 : 1)
            XCTAssertEqual(updated.historyCount, 11 - updated.taskCount)
            XCTAssertEqual(updated.ordered + updated.history.flatMap(\.tasks), restored.tasks)
            XCTAssertEqual(restored.shownSpace?.id, "s")
            XCTAssertTrue(restored.notes.value.follows(task.id))
            XCTAssertEqual(restored.notes.value.text(task.id), "Green")
            XCTAssertEqual(restored.notes.draftPhotos(task.id, wait: nil).pictures, [image])
        }
        restored.toggleFollow(task)
        XCTAssertTrue(restored.home(.followed, matching: "").isEmpty)
        await server.list(.rows(Array(stopped.dropFirst())))
        await restored.load()
        XCTAssertFalse(restored.tasks.contains { $0.id == task.id })
        XCTAssertEqual(restored.home(.all, matching: "").historyCount, 10)
        let sends = await server.directRequests
        XCTAssertTrue(sends.isEmpty)
    }

    func testHistoryScopesSearchAndLeavesRequestsHandoffsAndAgentsInPlace() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        defer { list.notes.finishSaving() }
        let stopped = row("Old", space: "s", order: 0, status: "stopped")
        let handoff = row("Transfer", space: "s", order: 0, status: "stopped")
            .replacingOccurrences(of: #""wanted":"mac""#, with: #""wanted":"cloud""#)
        let rows = [
            stopped, handoff, row("Elsewhere", space: "b", order: 1, status: "stopped"),
            row("Work", space: "s", order: 0), row("Draft", space: "s", order: 0, status: "idle"),
            row("Unknown", space: "s", order: 0, status: "future"),
            #"{"id":"Legacy","title":"Legacy","owner":"cloud","wanted":"cloud"}"#,
            row("Question", space: "s", order: 0, status: "needs-you"),
            row("Permission", space: "s", order: 0, status: "idle"),
            row("Linked", space: "s", order: 0, status: "stopped"),
            row("Agent", space: "s", order: 0, status: "stopped", role: #"{"kind":"agent"}"#),
            row("Private", space: "s", order: 0, status: "stopped", role: #"{"kind":"lead"}"#)
        ]
        let profiles = [
            card("w", cli: "codex", task: "Linked", status: "stopped"),
            #"{"source":"mac","id":"lead-demo","title":"Lead","space":{"id":"s","name":"Studio","order":0}}"#
        ]
        let permission = #"[{"seq":1,"type":"permission.requested","data":{"requestId":"p","tool":"Read","summary":"poster.txt"}}]"#
        await server.list(.presence(rows, profiles))
        await server.serve(["Permission": permission, "Old": permission])
        await list.load()
        let home = list.home(.all, matching: "")
        XCTAssertEqual(home.agents.map(\.id), ["agent:mac:w", "Agent", "agent:mac:lead-demo"])
        XCTAssertEqual(home.history.flatMap(\.tasks).map(\.id), ["Old", "Elsewhere"])
        XCTAssertEqual(home.groups.flatMap(\.tasks).map(\.id), ["Question", "Permission", "Work", "Transfer", "Draft", "Unknown", "Legacy"])
        XCTAssertEqual(home.taskCount, 7)
        list.space = "s"
        list.toggleFollow(try XCTUnwrap(list.tasks.first))
        await list.load()
        XCTAssertEqual(list.home(.all, matching: "  ").historyCount, 1)
        XCTAssertEqual(list.home(.all, matching: "elsewhere codex").history.first?.space?.id, "b")
        XCTAssertEqual(list.home(.followed, matching: "").historyCount, 1)
        XCTAssertEqual(list.home(.needsYou, matching: "").ordered.map(\.id), ["Question", "Permission"])
        XCTAssertEqual(list.page(in: list.home(.all, matching: ""), selected: nil)?.request.task.id, "Permission")
        list.space = "b"
        let onlyHistory = list.home(.all, matching: "")
        XCTAssertFalse(onlyHistory.isEmpty)
        XCTAssertTrue(onlyHistory.ordered.isEmpty)
        XCTAssertTrue(onlyHistory.agents.isEmpty)
        XCTAssertEqual(onlyHistory.historyCount, 1)
        XCTAssertEqual(list.home(.followed, matching: "old").historyCount, 1)
    }

    func testUnsettledLettersStayVisibleUntilCancelledOrRecovered() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let phone = try list()
        defer { phone.notes.finishSaving() }
        await server.list(.rows([row("paper", space: "s", order: 0, status: "stopped")]))
        await phone.load()
        let address = NiruxCloud.DirectTarget(target: UUID(), mode: .resume)
        func stage() -> NiruxCloud.DirectMessage {
            phone.notes.value.edit("OK", in: "paper")
            let message = NiruxCloud.DirectMessage(id: UUID(), to: address, text: "OK", images: [])
            XCTAssertTrue(phone.notes.value.stage(message, in: "paper"))
            return message
        }
        let held = stage()
        await phone.load()
        XCTAssertEqual(phone.home(.all, matching: "").taskCount, 1)
        phone.notes.value.cancel(held.id)
        XCTAssertEqual(phone.home(.all, matching: "").taskCount, 1)
        phone.notes.value.received(.init(held.id, .cancelled), in: "paper")
        XCTAssertEqual(phone.home(.all, matching: "").historyCount, 1)

        let declined = stage()
        phone.notes.value.received(.init(declined.id, .refused), in: "paper")
        XCTAssertEqual(phone.home(.all, matching: "").taskCount, 1)
        XCTAssertTrue(phone.resolve(phone.localMessage(declined.id, in: "paper"), action: .recover))
        XCTAssertTrue(phone.notes.value.hasDraft("paper"))
        XCTAssertEqual(phone.home(.all, matching: "").historyCount, 1)
        let sends = await server.directRequests
        XCTAssertTrue(sends.isEmpty)
    }

    func testResumeOfferStaysInHistoryUntilAnExplicitSendAndTracksDeliveryWithoutFollowing() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        defer { list.notes.finishSaving() }
        let target = UUID()
        let stopped = row("paper", space: "s", order: 0, status: "stopped").replacingOccurrences(
            of: #""agent":"codex""#, with: #""agent":"codex","directMessagesV1":{"target":"\#(target)","mode":"resume"}"#
        )
        await server.list(.rows([stopped]))
        await list.load()
        let task = try XCTUnwrap(list.home(.all, matching: "").history.first?.tasks.first)
        let address = try XCTUnwrap(list.destination(task.id))
        let message = NiruxCloud.DirectMessage(id: UUID(), to: address, text: "OK", images: [])
        list.notes.value.edit("OK", in: task.id)
        XCTAssertNil(list.enqueue(message, in: task.id))
        try await waitUntil("queued") { list.sendingDirect.isEmpty }
        let direct = #"{"seq":1,"type":"direct.message","data":{"id":"\#(message.id)","target":"\#(target)","mode":"resume","text":"OK","images":[]}}"#
        for (index, state) in ["queued", "claimed", "delivered"].enumerated() {
            let receipt = #"{"seq":\#(index + 2),"type":"direct.receipt","data":{"id":"\#(message.id)","state":"\#(state)"}}"#
            await server.serve([task.id: "[\(direct),\(receipt)]"])
            await list.load()
            let home = list.home(.all, matching: "")
            XCTAssertEqual(home.taskCount, state == "delivered" ? 0 : 1)
            XCTAssertEqual(home.historyCount, 1 - home.taskCount)
        }
        XCTAssertTrue(list.notes.value.letters.isEmpty)
        let sends = await server.directRequests
        XCTAssertEqual(sends, [message.id])
    }
}
