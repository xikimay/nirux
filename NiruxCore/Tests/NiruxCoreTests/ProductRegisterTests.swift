import Foundation
import NiruxCore
import Testing

struct ProductRegisterTests {
    let id = UUID()
    let now = Date(timeIntervalSince1970: 100)
    typealias Problem = ProductRegister.Problem

    @Test func delegationReadsTheCurrentBriefAndKeepsOnlyOpenStepsInBothChoices() throws {
        var register = ProductRegister()
        try register.add(.init(title: "A", detail: "Before"), id: id)
        let item = try #require(register.item(id))
        var plan = Plan()
        try plan.add(.init(id: item.dayID, kind: .todo, title: item.brief.title, by: .user, at: 1, detail: item.delegationDetail), to: .top)
        for title in ["First", "Done", "Last"] {
            try plan.add(.init(id: title, kind: .step, title: title, by: .user, at: 2), to: .under(item.dayID))
        }
        try plan.check("Done", by: .user, at: 3)
        let line = try #require(plan.line(item.dayID))
        try register.edit(id, brief: .init(title: "B", criterion: "Both reply"))
        try register.verify(id, passed: false, note: "One missing", at: now)
        let choice = try register.delegation(for: id, from: line)
        #expect(choice.current == "B\n\nDelivery criterion\nBoth reply\n\nFailed verification\nOne missing\n\n- First\n- Last")
        #expect(choice.planned == "A\n\nBefore\n\n- First\n- Last")
        #expect(choice.planned == line.taskDescription)
        #expect(throws: Problem.self) { try register.delegation(for: UUID(), from: line) }
        try register.verify(id, passed: true, note: "Both replied", at: now)
        try register.deliver(id, version: "1.0", at: now)
        #expect(throws: Problem("This task has already been delivered.")) { try register.delegation(for: id, from: line) }
    }

    @Test func aBriefCanStartBeforeItsCriterionAndNeedsFreshEvidenceToShip() throws {
        var register = ProductRegister()
        var brief = ProductRegister.Brief(title: "Pair two Macs")
        try register.add(brief, id: id)
        #expect(register.item(id)?.stage == .brief)
        #expect(register.item(id)?.delegation == brief.title)
        let first = ProductRegister.Session(id: "ios", title: "Pairing")
        try register.attach(first, to: id)
        #expect(register.item(id)?.stage == .build)
        #expect(throws: Problem.self) { try register.verify(id, passed: true, note: "works", at: now) }
        brief.criterion = "Replies go to the right Mac"
        try register.edit(id, brief: brief)
        #expect(throws: Problem.self) { try register.verify(id, passed: true, note: "\n ", at: now) }
        try register.verify(id, passed: false, note: "Wrong Mac", at: now)
        #expect(register.item(id)?.delegation.contains("Wrong Mac") == true)
        #expect(throws: Problem.self) { try register.deliver(id, version: "v1", at: now) }
        try register.verify(id, passed: true, note: "Device A", at: now)
        try register.attach(first, to: id)
        brief.priority = .high
        try register.edit(id, brief: brief)
        #expect(register.item(id)?.stage == .proof)
        try register.attach(.init(id: "mac", title: "Routing"), to: id)
        #expect(register.item(id)?.sessions.count == 2)
        #expect(throws: Problem.self) { try register.deliver(id, version: "v1", at: now) }
        try register.verify(id, passed: true, note: "Device B", at: now)
        brief.criterion += " even with duplicate names"
        try register.edit(id, brief: brief)
        #expect(register.item(id)?.check == nil)
        #expect(throws: Problem.self) { try register.deliver(id, version: "v1", at: now) }
        try register.verify(id, passed: true, note: "Two identical names", at: now)
        #expect(throws: Problem.self) { try register.deliver(id, version: " ", at: now) }
        try register.deliver(id, version: "v1", at: now)
        #expect(register.item(id)?.stage == .delivered)
        #expect(register.item(id)?.checks.count == 4)
        #expect(throws: Problem.self) { try register.edit(id, brief: brief) }
    }

    @Test func prerequisitesAreAcyclicAndOnlyDeliveryReleasesTheNextCheck() throws {
        var register = ProductRegister()
        let next = UUID()
        let last = UUID()
        for task in [id, next, last] {
            try register.add(.init(title: "Pair", criterion: "Still paired"), id: task)
        }
        try register.setPrerequisites([id], for: next)
        try register.setPrerequisites([next], for: last)
        #expect(throws: Problem.self) { try register.setPrerequisites([last], for: id) }
        #expect(throws: Problem.self) { try register.setPrerequisites([UUID()], for: id) }
        try register.verify(id, passed: true, note: "On device", at: now)
        #expect(throws: Problem.self) { try register.verify(next, passed: true, note: "Too early", at: now) }
        try register.deliver(id, version: "1.0", at: now)
        try register.verify(next, passed: true, note: "On device", at: now)
        #expect(register.item(next)?.stage == .proof)
        #expect(throws: Problem.self) { try register.verify(last, passed: true, note: "Too early", at: now) }
    }

    @Test func linksAreOptionalAndUniqueAcrossAliases() throws {
        var register = ProductRegister()
        let linked = ProductRegister.Brief(title: "A", linearURL: "https://linear.app/team/issue/AB-123/old-title")
        try register.add(linked, id: id)
        #expect(register.item(id)?.matches("ab-123") == true)
        let other = UUID()
        try register.add(.init(title: "B"), id: other)
        for link in ["https://linear.app/team/issue/ab-123", "https://linear.app.evil/team/issue/AB-124", "file:///Users"] {
            #expect(throws: Problem.self) { try register.edit(other, brief: .init(title: "C", linearURL: link)) }
        }
        #expect(register.item(other)?.brief.title == "B")
        #expect(throws: Problem.self) { try register.add(.init(title: " \n"), id: UUID()) }
    }

    @Test func durableAndNeverOverwritesAnUnreadableOrNewerRegister() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("product.json")
        let store = ProductRegister.Store(fileURL: url)
        let saved = try store.update { try $0.add(.init(title: "A"), id: id) }
        #expect(try store.load() == saved)
        let limited = ProductRegister.Store(fileURL: url, maxBytes: 2)
        #expect(throws: Problem.self) { try limited.update { try $0.add(.init(title: "B"), id: UUID()) } }
        #expect(try store.load() == saved)
        for input in ["{", #"{"schemaVersion":2,"register":{"items":[]}}"#] {
            let bytes = Data(input.utf8)
            try bytes.write(to: url)
            #expect(throws: Problem.self) { try store.update { try $0.add(.init(title: "B"), id: UUID()) } }
            #expect(try Data(contentsOf: url) == bytes)
        }
    }
}
