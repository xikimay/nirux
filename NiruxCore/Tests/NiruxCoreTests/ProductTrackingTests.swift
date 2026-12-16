import Foundation
import NiruxCore
import Testing

struct ProductTrackingTests {
    private let at = Date(timeIntervalSince1970: 100)
    private let id = UUID()
    private var request: [String: Any] {
        ["key": "reply", "title": "Phone replies", "criteria": ["The reply arrives"], "launch": "reply-mac"]
    }

    @Test func aLaunchSurvivesAnInterruptionAndAReplayCannotChangeItsWork() throws {
        var register = ProductRegister()
        let first = try register.reserve(request, signature: "work", taskID: id, workspace: "mac", at: at)
        let interrupted = try JSONDecoder().decode(ProductRegister.self, from: JSONEncoder().encode(register))
        register = interrupted
        #expect(register.item(id)?.stage == .brief)
        #expect(register.item(id)?.sessions == [])
        #expect(try register.reserve(request, signature: "work", taskID: UUID(), workspace: "retry", at: at) == first)
        #expect(register == interrupted)
        for (change, signature) in [(["title": "Other"], "work"), (["key": "other"], "work"), ([:], "other")] {
            #expect(throws: ProductRegister.Problem.self) {
                try register.reserve(request.merging(change) { $1 }, signature: signature, taskID: UUID(), workspace: "retry", at: at)
            }
        }
        #expect(register == interrupted)
        for _ in 0..<2 { try register.started(.init(id: first.workspace, title: "Mac"), on: first.task, at: at) }
        let other = try register.reserve(["task": "P-1", "launch": "reply-ios"], signature: "port", taskID: UUID(), workspace: "ios", at: at)
        try register.started(.init(id: other.workspace, title: "Phone"), on: other.task, at: at)
        let task = try #require(register.item(id))
        #expect(task.sessions.map(\.id) == ["mac", "ios"])
        #expect(task.events.allSatisfy { $0.by == .lead || $0.by == .nirux })
        #expect(!task.isTaken && task.isEngaged && task.stage == .build)
        #expect(try register.delegation(for: id).current.contains("The reply arrives"))
        #expect(throws: ProductRegister.Problem.self) { try register.edit(id, brief: .init(title: "Other"), by: .lead, at: at) }
    }

    @Test func linksAreReversibleAndTheOriginalFileIsRecoverable() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProductRegister.Store(fileURL: directory.appendingPathComponent("product.json"))
        let before = try store.update { try $0.add(.init(title: "History"), id: id, by: .lead, at: at) }
        let bytes = try Data(contentsOf: store.fileURL)
        let links = ["mac", "ios"].map { ProductRegister.Session(id: $0, title: "History") }
        for _ in 0..<2 {
            try store.update { try $0.associate(links, on: id, by: .lead, at: at) }
        }
        #expect(try Data(contentsOf: store.previousURL) == bytes)
        #expect(try store.load().item(id)?.sessions == links)
        try store.update {
            try $0.settle(id, [.init(number: 7, url: "https://github.com/o/r/pull/7", state: .merged)], at: at)
            try $0.record(.note(text: "Keep me"), on: id, by: .lead, at: at)
        }
        try store.update { try $0.undoLinks(on: id, at: at) }
        let undone = try #require(store.load().item(id))
        #expect(undone.sessions.isEmpty && undone.pullRequests.isEmpty && !undone.isEngaged)
        #expect(undone.brief == before.item(id)?.brief)
        #expect(undone.events.contains { $0.change == .note(text: "Keep me") })
        #expect(!undone.canUndoLinks)
        #expect(throws: ProductRegister.Problem.self) {
            try store.update { try $0.associate(links, on: id, by: .lead, at: at) }
        }
        #expect(try store.load().item(id) == undone)
        #expect(try Data(contentsOf: store.previousURL) == bytes)
    }

    @Test func onlyAPersonCanResolveSuggestedLinks() throws {
        var register = ProductRegister()
        try register.add(.init(title: "History"), id: id, by: .lead, at: at)
        let links = ["one", "two"].map { ProductRegister.Session(id: $0, title: "History") }
        try register.associate(links, on: id, by: .lead, suggest: true, at: at)
        let suggested = register
        try register.associate(links, on: id, by: .lead, at: at)
        #expect(register == suggested)
        #expect(register.item(id)?.suggestions == links)
        #expect(register.item(id)?.sessions == [])
        for author in [ProductTask.Author.lead, .agent, .nirux] {
            #expect(throws: ProductRegister.Problem.self) { try register.record(.declined(session: "one"), on: id, by: author, at: at) }
        }
        #expect(throws: ProductRegister.Problem.self) { try register.associate(links, on: id, by: .agent, at: at) }
        try register.record(.declined(session: "one"), on: id, at: at)
        #expect(throws: ProductRegister.Problem.self) { try register.associate(links, on: id, by: .lead, at: at) }
        try register.associate([links[1]], on: id, by: .user, at: at)
        #expect(register.item(id)?.suggestions == [])
        #expect(register.item(id)?.sessions == [links[1]])
    }

    @Test func aNewHeadClearsOldVerdictsAndOnlyAPersonCanDeliver() throws {
        var register = ProductRegister()
        let start = try register.reserve(request, signature: "work", taskID: id, workspace: "mac", at: at)
        try register.started(.init(id: start.workspace, title: "Mac"), on: id, at: at)
        let url = "https://github.com/o/r/pull/9"
        let criterion = "The reply arrives"
        let check = ProductTask.Change.checked(criterion: criterion, passed: true, seen: .init(note: "On the phone"))
        func update(_ sha: String, _ result: ProductTask.TestRun.Result?, build: Int? = nil) throws {
            let pull = ProductTask.Evidence.PullRequest(number: 9, url: url, state: build == nil ? .open : .carried,
                head: sha, tests: result.map { [.init("Tests", $0)] }, build: build)
            try register.settle(id, [pull], at: at)
        }
        try update("one", .passed)
        try register.record(check, on: id, at: at)
        try update("two", nil)
        #expect(register.item(id)?.pullRequests.first?.tests == [])
        #expect(register.item(id)?.check == nil)
        for result in [ProductTask.TestRun.Result.pending, .skipped, .failed, .passed] {
            try update("two", result)
            let current = register
            try update("two", result)
            #expect(register == current)
            #expect(register.item(id)?.pullRequests.first?.tests.first?.result == result)
        }
        try update("two", .passed, build: 202612160100)
        #expect(register.item(id)?.stage == .proof)
        #expect(register.item(id)?.pullRequests.first?.build == 202612160100)
        let delivery = ProductTask.Change.delivered(version: "1.0")
        #expect(throws: ProductRegister.Problem.self) { try register.record(delivery, on: id, at: at) }
        for author in [ProductTask.Author.lead, .agent, .nirux] {
            #expect(throws: ProductRegister.Problem.self) { try register.record(check, on: id, by: author, at: at) }
        }
        try register.record(check, on: id, at: at)
        for author in [ProductTask.Author.lead, .agent, .nirux] {
            #expect(throws: ProductRegister.Problem.self) { try register.record(delivery, on: id, by: author, at: at) }
        }
        try register.record(delivery, on: id, at: at)
        #expect(register.item(id)?.stage == .delivered)
    }
}
