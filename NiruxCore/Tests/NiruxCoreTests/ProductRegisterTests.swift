import Foundation
import NiruxCore
import Testing

struct ProductRegisterTests {
    let id = UUID()
    let now = Date(timeIntervalSince1970: 100)
    typealias Problem = ProductRegister.Problem

    @Test func delegationReadsTheCurrentBriefAndKeepsOnlyOpenStepsInBothChoices() throws {
        var register = ProductRegister()
        try register.add(.init(title: "A", detail: "Before"), id: id, at: now)
        let item = try #require(register.item(id))
        var plan = Plan()
        try plan.add(.init(id: item.dayID, kind: .todo, title: item.brief.title, by: .user, at: 1, detail: item.delegationDetail), to: .top)
        for title in ["First", "Done", "Last"] {
            try plan.add(.init(id: title, kind: .step, title: title, by: .user, at: 2), to: .under(item.dayID))
        }
        try plan.check("Done", by: .user, at: 3)
        let line = try #require(plan.line(item.dayID))
        try register.edit(id, brief: .init(title: "B", criteria: ["Both reply"]), at: now)
        try register.check(id, "Both reply", false, "One missing", at: now)
        let choice = try register.delegation(for: id, from: line)
        #expect(choice.current == "B\n\nDelivery criterion\nBoth reply\n\nFailed verification\nOne missing\n\n- First\n- Last")
        #expect(choice.planned == "A\n\nBefore\n\n- First\n- Last")
        #expect(choice.planned == line.taskDescription)
        #expect(throws: Problem.self) { try register.delegation(for: UUID(), from: line) }
        try register.check(id, "Both reply", true, "Both replied", at: now)
        try register.record(.delivered(version: "1.0"), on: id, at: now)
        #expect(throws: Problem("This task has already been delivered.")) { try register.delegation(for: id, from: line) }
    }

    @Test func aBriefCanStartBeforeItsCriterionAndNeedsFreshEvidenceToShip() throws {
        var register = ProductRegister()
        var brief = ProductRegister.Brief(title: "Pair two Macs")
        try register.add(brief, id: id, at: now)
        #expect(register.item(id)?.stage == .brief)
        #expect(register.item(id)?.delegation == brief.title)
        let first = ProductTask.Change.session(id: "ios", title: "Pairing")
        try register.record(first, on: id, at: now)
        #expect(register.item(id)?.stage == .build)
        let criterion = "Replies go to the right Mac"
        #expect(throws: Problem.self) { try register.check(id, criterion, true, "works", at: now) }
        brief.criteria = [.init(criterion)]
        try register.edit(id, brief: brief, at: now)
        #expect(throws: Problem.self) { try register.check(id, criterion, true, "\n ", at: now) }
        try register.check(id, criterion, false, "Wrong Mac", at: now)
        #expect(register.item(id)?.delegation.contains("Wrong Mac") == true)
        #expect(register.item(id)?.stage == .build)
        #expect(throws: Problem.self) { try register.record(.delivered(version: "v1"), on: id, at: now) }
        try register.check(id, criterion, true, "Device A", at: now)
        let checked = register.item(id)?.events
        try register.record(first, on: id, at: now)
        try register.edit(id, brief: brief, at: now)
        #expect(register.item(id)?.events == checked, "what changes nothing adds nothing")
        brief.priority = .high
        try register.edit(id, brief: brief, at: now)
        #expect(register.item(id)?.stage == .proof)
        try register.record(.session(id: "mac", title: "Routing"), on: id, at: now)
        #expect(register.item(id)?.sessions.count == 2)
        #expect(throws: Problem.self) { try register.record(.delivered(version: "v1"), on: id, at: now) }
        try register.check(id, criterion, true, "Device B", at: now)
        brief.detail = "Even with duplicate names"
        try register.edit(id, brief: brief, at: now)
        #expect(register.item(id)?.check == nil)
        #expect(throws: Problem.self) { try register.record(.delivered(version: "v1"), on: id, at: now) }
        try register.check(id, criterion, true, "Two identical names", at: now)
        #expect(throws: Problem.self) { try register.record(.delivered(version: " "), on: id, at: now) }
        try register.record(.delivered(version: "v1"), on: id, at: now)
        #expect(register.item(id)?.stage == .delivered)
        #expect(register.item(id)?.checks.count == 4)
        #expect(throws: Problem.self) { try register.edit(id, brief: brief, at: now) }
    }

    @Test func prerequisitesAreAcyclicAndOnlyDeliveryReleasesTheNextCheck() throws {
        var register = ProductRegister()
        let next = UUID()
        let last = UUID()
        for task in [id, next, last] {
            try register.add(.init(title: "Pair", criteria: ["Still paired"]), id: task, at: now)
        }
        try register.record(.after(tasks: [id]), on: next, at: now)
        try register.record(.after(tasks: [next]), on: last, at: now)
        #expect(throws: Problem.self) { try register.record(.after(tasks: [last]), on: id, at: now) }
        #expect(throws: Problem.self) { try register.record(.after(tasks: [UUID()]), on: id, at: now) }
        try register.check(id, "Still paired", true, "On device", at: now)
        #expect(throws: Problem("Deliver P-1 first.")) { try register.check(next, "Still paired", true, "Too early", at: now) }
        try register.record(.delivered(version: "1.0"), on: id, at: now)
        try register.check(next, "Still paired", true, "On device", at: now)
        #expect(register.item(next)?.stage == .proof)
        #expect(throws: Problem.self) { try register.check(last, "Still paired", true, "Too early", at: now) }
        try register.record(.dropped(why: "Not this quarter"), on: next, at: now)
        try register.check(last, "Still paired", true, "Nothing to wait for", at: now)
    }

    @Test func linksAreOptionalAndUniqueAcrossAliases() throws {
        var register = ProductRegister()
        let linked = ProductRegister.Brief(title: "A", linearURL: "https://linear.app/team/issue/AB-123/old-title")
        try register.add(linked, id: id, at: now)
        #expect(register.item(id)?.matches("ab-123") == true)
        let other = UUID()
        try register.add(.init(title: "B"), id: other, at: now)
        for link in ["https://linear.app/team/issue/ab-123", "https://linear.app.evil/team/issue/AB-124", "file:///Users"] {
            #expect(throws: Problem.self) { try register.edit(other, brief: .init(title: "C", linearURL: link), at: now) }
        }
        #expect(throws: Problem.self) { try register.record(.linked(url: linked.linearURL), on: other, at: now) }
        #expect(register.item(other)?.brief.title == "B", "a refused edit changes nothing")
        #expect(throws: Problem.self) { try register.add(.init(title: " \n"), id: UUID(), at: now) }
    }

    @Test func durableAndNeverOverwritesAnUnreadableOrNewerRegister() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("product.json")
        let store = ProductRegister.Store(fileURL: url)
        let saved = try store.update { try $0.add(.init(title: "A"), id: id, at: now) }
        #expect(try store.load() == saved)
        let limited = ProductRegister.Store(fileURL: url, maxBytes: 2)
        #expect(throws: Problem.self) { try limited.update { try $0.add(.init(title: "B"), id: UUID(), at: now) } }
        #expect(try store.load() == saved)
        for input in ["{", #"{"schemaVersion":5,"register":{"items":[]}}"#] {
            let bytes = Data(input.utf8)
            try bytes.write(to: url)
            #expect(throws: Problem.self) { try store.update { try $0.add(.init(title: "B"), id: UUID(), at: now) } }
            #expect(try Data(contentsOf: url) == bytes)
        }
    }
}
extension ProductRegister {
    mutating func check(_ id: UUID, _ criterion: String, _ passed: Bool, _ note: String, at date: Date) throws {
        try record(.checked(criterion: criterion, passed: passed, seen: .init(note: note)), on: id, at: date)
    }
}
