import CryptoKit
import NiruxCore
import XCTest
@testable import NiruxPhoneModel

@MainActor
final class PhoneTaskListTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let server = TaskServer()

    private func files() -> NoteFiles {
        // Why: macOS can deny complete protection even in a writable temporary directory.
        NoteFiles(root: root, defaults: UserDefaults(suiteName: root.lastPathComponent)!, protection: [])
    }

    private func list(device: String = "one", storage: NoteFiles? = nil, gone: @escaping (String?) -> Void = { _ in }) throws -> TaskList {
        let phone = NiruxCloud.PairedPhone(.init(
            server: URL(string: "https://example.invalid")!, device: device, secret: "unused",
            token: .init(clientID: "test", clientSecret: "test")
        ))
        let token = try JSONDecoder().decode(NiruxCloud.DeviceToken.self, from: Data(#"{"token":"test","expiresAt":"2099-12-10T11:00:00.000Z"}"#.utf8))
        let link = PhoneLink(phone, key: P256.Signing.PrivateKey(), token: token, transport: { [server] in try await server.answer($0) })
        let list = TaskList(link: link, gone: gone)
        list.notes.restore(phone, in: storage ?? files())
        return list
    }

    func testBenchmarkTaskGroups() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["NIRUX_PERF_BENCH"] == "1")
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        await server.list(.many)
        await list.load()
        for space in [nil, "space3"] as [String?] {
            list.space = space
            benchmark("iPhone · 500 tasks · \(space ?? "all")", expected: space == nil ? 500 : 63) {
                list.groups(.all, matching: "").reduce(0) { $0 + $1.tasks.count }
            }
        }
    }

    func testSpaceSelectionFallsBackToAllAndSearchSpansSpaces() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        await server.list(.spaces)
        await list.load()
        list.space = "s"
        XCTAssertEqual(list.shownSpace?.name, "Renamed")
        XCTAssertEqual(list.found("  ").map(\.id), ["a", "c"])
        XCTAssertEqual(list.found("outside").map(\.id), ["b"])
        XCTAssertEqual(list.groups(.all, matching: "").flatMap(\.tasks).map(\.id), ["a", "c"])
        await server.list(.all)
        await list.load()
        XCTAssertNil(list.shownSpace)
        XCTAssertEqual(list.shown.map(\.id), ["a", "b"])
    }

    func testTheRecordedPermissionSurvivesPagingAndImmediateClosureUntilAcknowledged() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let permission = #"{"seq":1,"type":"permission.requested","data":{"requestId":"p1","tool":"Bash","summary":"swift test"}}"#
        let question = #"{"seq":2,"type":"wait.opened","data":{"wait":"w1"}}"#
        let closed = #"{"seq":4,"type":"wait.closed","data":{"wait":"p1","by":3}}"#
        for status in [200, 409] {
            for (chosen, recorded) in [(false, true), (true, false), (true, true), (false, false)] {
                let list = try list()
                await server.serve(["a": "[\(permission),\(question)]"])
                await list.load()
                let groups = list.groups(.all, matching: "")
                let request = try XCTUnwrap(list.page(in: groups, selected: nil)?.request)
                XCTAssertEqual(request.id, Asked(task: "a", wait: "p1"))
                let result = #"{"seq":3,"type":"permission.answered","data":{"requestId":"p1","allow":\#(recorded)}}"#
                let decision = recorded ? "Allow" : "Deny"
                let refusal = #"{"error":"\#(decision) was already recorded"}"#
                await server.record(status == 200 ? result : refusal, status: status, then: "[\(permission),\(question),\(result),\(closed)]")
                let command = NiruxCloud.Command.permission(wait: request.wait.id, allow: chosen)
                let waits = list.waits(request.task)
                let accepted = await list.answer(request.task, command, wait: request.wait, among: waits)
                XCTAssertEqual(accepted, chosen == recorded)
                XCTAssertTrue(list.isAnswered(request.wait, in: request.task))
                let repeated = await list.answer(request.task, command, wait: request.wait, among: waits)
                XCTAssertFalse(repeated)
                XCTAssertEqual(list.page(in: groups, selected: request.id)?.request.wait.id, "w1")
                try await waitUntil("the permission closed and the refresh cleared its refusal") {
                    list.waits(request.task).map(\.id) == ["w1"] && list.refusal(request.wait, in: request.task) == nil
                }
                XCTAssertEqual(list.page(in: groups, selected: request.id)?.total, 1)
                if chosen != recorded {
                    let conflict = try XCTUnwrap(list.permissionConflicts.first)
                    XCTAssertEqual(conflict.id, request.id)
                    XCTAssertEqual(conflict.title, "A")
                    XCTAssertEqual(conflict.summary, "swift test")
                    XCTAssertEqual(conflict.chosen, chosen)
                    XCTAssertEqual(conflict.recorded, recorded)
                    list.acknowledge(conflict)
                }
                XCTAssertTrue(list.permissionConflicts.isEmpty)
                let sent = await server.commands
                XCTAssertEqual(sent, 1)
            }
        }
    }

    func testAGenericConflictDoesNotInventAPermissionDecision() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        let journal = #"[{"seq":1,"type":"permission.requested","data":{"requestId":"p1","tool":"Bash","summary":"swift test"}}]"#
        await server.serve(["a": journal])
        await list.load()
        let request = try XCTUnwrap(list.page(in: list.groups(.all, matching: ""), selected: nil)?.request)
        await server.record(#"{"error":"this permission request is no longer open"}"#, status: 409, then: journal)
        let command = NiruxCloud.Command.permission(wait: request.wait.id, allow: false)
        let accepted = await list.answer(request.task, command, wait: request.wait, among: list.waits(request.task))
        XCTAssertFalse(accepted)
        XCTAssertFalse(list.isAnswered(request.wait, in: request.task))
        XCTAssertNotNil(list.refusal(request.wait, in: request.task))
        XCTAssertTrue(list.permissionConflicts.isEmpty)
        let sent = await server.commands
        XCTAssertEqual(sent, 1)
    }

    func testRequestCardKeepsTheTaskAndWaitTogetherThroughFilteringAndAnswersFromElsewhere() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let list = try list()
        let ask = #"{"seq":1,"type":"wait.opened","data":{"wait":"w"}}"#
        let permission = #"{"seq":2,"type":"permission.requested","data":{"requestId":"p","tool":"Bash","summary":"git push"}}"#
        let done = #"{"seq":3,"type":"message","data":{"from":"user","text":"ok","answers":"w"}}"#
        let denied = #"{"seq":4,"type":"permission.answered","data":{"requestId":"p","allow":false}}"#
        await server.serve(["a": "[\(ask),\(permission)]", "b": "[\(ask)]"])
        await list.load()
        let groups = list.groups(.all, matching: "")
        let first = try XCTUnwrap(list.page(in: groups, selected: nil))
        XCTAssertEqual(first.total, 3)
        XCTAssertEqual(first.request.id, Asked(task: "a", wait: "w"))
        let second = try XCTUnwrap(list.page(in: groups, selected: first.next?.id))
        XCTAssertEqual(second.number, 2)
        XCTAssertTrue(second.request.wait.pushesOrMerges)
        let third = try XCTUnwrap(list.page(in: groups, selected: second.next?.id))
        XCTAssertEqual(third.request.id, Asked(task: "b", wait: "w"))
        XCTAssertEqual(third.next?.id, first.request.id)
        let reordered = [TaskList.Group(space: nil, agents: [], tasks: list.tasks.reversed())]
        XCTAssertEqual(list.page(in: reordered, selected: third.request.id)?.number, 1)
        list.toggleFollow(third.request.task)
        defer { list.notes.finishSaving() }
        let followed = list.groups(.followed, matching: "")
        let only = try XCTUnwrap(list.page(in: followed, selected: first.request.id))
        XCTAssertEqual(only.request.id, third.request.id)
        XCTAssertNil(only.next)
        await server.serve(["a": "[\(ask),\(permission),\(done)]", "b": "[\(ask),\(done)]"])
        await list.load()
        let last = try XCTUnwrap(list.page(in: groups, selected: third.request.id))
        XCTAssertEqual(last.total, 1)
        XCTAssertEqual(last.request.id, second.request.id)
        await server.serve(["a": "[\(ask),\(permission),\(done),\(denied)]", "b": "[\(ask),\(done)]"])
        await list.load()
        let receipt = try XCTUnwrap(list.page(in: groups, selected: last.request.id))
        XCTAssertTrue(list.isAnswered(receipt.request.wait, in: receipt.request.task))
        XCTAssertNil(list.page(in: [], selected: receipt.request.id))
    }

    func testAnUnreadableTaskKeepsBothDraftsAndItsFollowAcrossRelaunchUntilACompleteListDropsIt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try list()
        await first.load()
        first.toggleFollow(try XCTUnwrap(first.tasks.first))
        first.notes.value.edit("composer", in: "a")
        first.notes.value.edit("sheet", in: "a", wait: "w")
        let saved = first.notes.value
        await server.list(.unknownOwner)
        await first.load()
        XCTAssertEqual(first.tasks.map(\.id), ["b"])
        first.notes.finishSaving()
        let next = try list()
        XCTAssertEqual(next.notes.value, saved)
        await server.list(.all)
        await next.load()
        XCTAssertEqual(next.notes.value, saved)
        await server.list(.removed)
        await next.load()
        next.notes.finishSaving()
        XCTAssertEqual(try list().notes.value, PhoneNotes())
    }

    func testTheFirstSuccessfulReadOfAStoppedTaskSetsItsStartingPosition() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try list()
        await server.stop()
        await first.load()
        let task = try XCTUnwrap(first.tasks.first)
        first.toggleFollow(task)
        await server.history(nil)
        await first.load()
        XCTAssertNotNil(first.failure)
        first.notes.finishSaving()
        let next = try list()
        defer { next.notes.finishSaving() }
        await server.history(2)
        await next.load()
        XCTAssertEqual(next.journal(of: task).count, 2)
        XCTAssertFalse(next.hasNews(task))
        await server.history(3)
        await next.load()
        XCTAssertTrue(next.hasNews(task))
    }

    func testAFollowBeforeTheTaskStopsKeepsItsLastMessageUnread() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try list()
        defer { first.notes.finishSaving() }
        await first.load()
        let task = try XCTUnwrap(first.tasks.first)
        first.toggleFollow(task)
        await server.stop()
        await server.history(3)
        await first.load()
        XCTAssertTrue(first.hasNews(task))
    }

    func testAnUnpairRetriesOnlyItsOwnFileAfterLosingTheListAndRelaunching() async throws {
        defer {
            UserDefaults.standard.removePersistentDomain(forName: root.lastPathComponent)
            try? FileManager.default.removeItem(at: root)
        }
        let other = try list(device: "two")
        other.notes.value.edit("preserve", in: "b")
        other.notes.finishSaving()
        for remote in [false, true] {
            let storage = files()
            var removed = false
            var paired: TaskList? = try list(storage: storage) { _ in removed = true }
            weak var old = paired
            let file = storage.file(for: try XCTUnwrap(paired?.link.phone))
            paired?.notes.value.edit("private", in: "a")
            paired?.notes.finishSaving()
            let directory = storage.directory.path
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory) }
            if remote {
                await server.list(.revoked)
                await paired?.load()
                XCTAssertTrue(removed)
            } else {
                paired?.notes.erase()
            }
            paired = nil
            XCTAssertNil(old)
            XCTAssertTrue(storage.needsCleanup)
            let restarted = files()
            XCTAssertTrue(restarted.needsCleanup)
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory)
            if remote { restarted.retry() }
            XCTAssertFalse(files().needsCleanup)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            XCTAssertEqual(try list(device: "two").notes.value.text("b"), "preserve")
        }
    }

    func testAnUnreadableFileIsNeverOverwrittenAndEitherUnpairRemovesOnlyThatPairing() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let other = try list(device: "two")
        other.notes.value.edit("keep", in: "a")
        other.notes.finishSaving()
        for remote in [false, true] {
            let first = try list()
            first.notes.value.edit("private", in: "a")
            first.notes.finishSaving()
            let folder = root.appending(path: "TaskNotes")
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            let file = try XCTUnwrap(files.first { (try? String(contentsOf: $0, encoding: .utf8))?.contains("private") == true })
            let broken = Data(#"{"positions":"unknown","drafts":{"a":{"":"private"}}}"#.utf8)
            try broken.write(to: file)
            var removed = false
            let again = try list { _ in removed = true }
            XCTAssertNotNil(again.notes.failure)
            again.notes.value.edit("new", in: "a")
            again.notes.finishSaving()
            XCTAssertEqual(try Data(contentsOf: file), broken)
            if remote {
                await server.list(.revoked)
                await again.load()
                XCTAssertTrue(removed)
            } else {
                again.notes.erase()
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            XCTAssertEqual(try list(device: "two").notes.value.text("a"), "keep")
        }
    }
}

private actor TaskServer {
    enum Listing { case all, unknownOwner, removed, revoked, spaces, many }
    private var listing = Listing.all
    private var stopped = false
    private var count: Int? = 2
    private var journals: [String: String] = [:]

    private var recorded: (text: String, status: Int)?
    private(set) var commands = 0

    func record(_ answer: String, status: Int, then journal: String) {
        recorded = (answer, status)
        commands = 0
        journals["a"] = journal
    }

    func serve(_ pages: [String: String]) { journals = pages }

    func list(_ listing: Listing) { self.listing = listing }
    func stop() { stopped = true }
    func history(_ count: Int?) { self.count = count }

    func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        func response(_ text: String, _ status: Int = 200) -> (Data, URLResponse) {
            (Data(text.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        switch url.lastPathComponent {
        case "commands":
            commands += 1
            let result = try XCTUnwrap(recorded)
            return response(result.text, result.status)
        case "tasks":
            if listing == .many {
                let tasks = (0..<500).map { i in
                    #"{"id":"\#(i)","owner":"mac","wanted":"mac","title":"My task \#(i)","status":"stopped","space":{"id":"space\#(i % 8)","order":\#(i % 8),"name":"Name \#(i % 8)"}}"#
                }
                return response("[" + tasks.joined(separator: ",") + "]")
            }
            if listing == .spaces {
                return response("""
                    [{"id":"a","owner":"mac","wanted":"mac","title":"A","space":{"id":"s","name":"Old","order":1}},
                     {"id":"b","owner":"mac","wanted":"mac","title":"Outside"},
                     {"id":"c","owner":"mac","wanted":"mac","title":"C","space":{"id":"s","name":"Renamed","order":1}}]
                    """)
            }
            if listing == .revoked { return response(#"{"error":"device not found"}"#, 404) }
            let owner = listing == .unknownOwner ? "future" : "mac"
            let status = stopped ? "stopped" : "working"
            let a = #"{"id":"a","title":"A","owner":"\#(owner)","wanted":"mac","status":"\#(status)"}"#
            let b = #"{"id":"b","title":"B","owner":"cloud","wanted":"cloud","status":"working"}"#
            return response(listing == .removed ? "[\(b)]" : "[\(a),\(b)]")
        case "journal":
            if let page = journals[url.deletingLastPathComponent().lastPathComponent] { return response(page) }
            guard url.path.contains("/a/") else { return response("[]") }
            guard let count else { throw URLError(.notConnectedToInternet) }
            let messages = (1...count).map { #"{"seq":\#($0),"type":"message","data":{"from":"agent","text":"Hello"}}"# }
            return response("[" + messages.joined(separator: ",") + "]")
        default: throw URLError(.badURL)
        }
    }
}
