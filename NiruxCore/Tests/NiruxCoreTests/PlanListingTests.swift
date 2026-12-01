import Foundation
import NiruxCore
import Testing

struct PlanListingTests {
    @Test func thePlanListsInItsOwnOrderThenTheOtherTasksInTheirs() throws {
        var plan = Plan()
        var count = 0
        let make = { () -> String in count += 1; return "l\(count)" }
        let pages = Plan.Task(workspaceID: "pages", title: "feat/pages")
        let closed = Plan.Task(workspaceID: "closed", title: "feat/closed")
        _ = try plan.add(["kind": "session", "feature": "Export PDF"], task: pages, newID: make, at: 1)
        _ = try plan.add(["kind": "session", "feature": "Export PDF"], task: closed, newID: make, at: 1)
        _ = try plan.add(["kind": "lead", "title": "Check the renders", "feature": "Export PDF"], task: nil, newID: make, at: 1)
        _ = try plan.add(["kind": "todo", "title": "Reply to the printer"], task: nil, newID: make, at: 1)
        _ = try plan.add(["kind": "lead", "title": "Run the noon train"], task: nil, newID: make, at: 1)
        _ = try plan.add(["kind": "session", "title": "Fonts"], task: nil, newID: make, at: 1)
        _ = try plan.add(["kind": "session", "feature": "Pricing"], task: Plan.Task(workspaceID: "grid", title: "feat/grid"), newID: make, at: 1)
        _ = try plan.add(["kind": "todo", "title": "Choose the offers", "feature": "Pricing"], task: nil, newID: make, at: 1)
        _ = try plan.steps(["add": ["Reproduce"]], of: Plan.Task(workspaceID: "fix", title: "fix/crash"), tasks: { _ in nil }, newID: make, at: 1)

        let features = plan.lines.filter { $0.kind == .feature }
        let export = try #require(features.first)
        let pricing = try #require(features.last)
        let lead = try #require(plan.line("l4"))
        let todo = try #require(plan.line("l5"))
        let fonts = try #require(plan.line("l7"))
        let listing = plan.listing(tasks: ["other", "fix", "grid", "pages"], folded: [pricing.id])
        #expect(listing.entries == [
            .feature(export, isFolded: false),
            .task(workspaceID: "pages", inFeature: true),
            .line(lead, inFeature: true),
            .line(todo, inFeature: false),
            .line(fonts, inFeature: false),
            .feature(pricing, isFolded: true),
            .task(workspaceID: "fix", inFeature: false)
        ])
        #expect(listing.otherTasks == ["other"], "grid stays in its folded feature")
        #expect(listing.leadLines.map(\.title) == ["Run the noon train"])
        let noLeadRow = plan.listing(tasks: ["other", "fix", "grid", "pages"], folded: [pricing.id], leadLinesApart: false)
        #expect(noLeadRow.leadLines.isEmpty)
        #expect(noLeadRow.entries[4] == .line(try #require(plan.line("l6")), inFeature: false), "in its place, after the to-do")
    }

    /// A planned session started outside any feature lights up in its place, and a task under a to-do lists after it.
    @Test func aTaskOutsideAnyFeatureTakesItsLinesPlace() throws {
        var plan = Plan()
        try plan.add(Plan.Line(id: "a", kind: .todo, title: "Reply to Marc", by: .user, at: 1), to: .top)
        try plan.add(Plan.Line(id: "b", kind: .session, title: "Release notes", by: .lead, at: 1), to: .top)
        try plan.add(Plan.Line(id: "c", kind: .todo, title: "Call the printer", by: .user, at: 1), to: .top)
        try plan.add(Plan.Line(id: "d", kind: .session, title: "Quote", by: .lead, at: 1, workspaceID: "quote"), to: .under("c"))
        try plan.link("b", toWorkspace: "notes", by: .nirux)
        try plan.add(Plan.Line(id: "e", kind: .lead, title: "Run the train", by: .lead, at: 1), to: .top)
        try plan.add(Plan.Line(id: "f", kind: .session, title: "Train", by: .lead, at: 1, workspaceID: "train"), to: .under("e"))
        let listing = plan.listing(tasks: ["checkout", "quote", "notes", "train"], folded: [])
        #expect(listing.entries == [
            .line(try #require(plan.line("a")), inFeature: false),
            .task(workspaceID: "notes", inFeature: false),
            .line(try #require(plan.line("c")), inFeature: false),
            .task(workspaceID: "quote", inFeature: false),
            .task(workspaceID: "train", inFeature: false)
        ])
        #expect(listing.leadLines.map(\.id) == ["e"], "under the Lead's row, its task in the line's place")
        #expect(listing.otherTasks == ["checkout"])
    }

    @Test func linesUnderLinesListWithTheirFeatureAndAFoldKeepsTheTasksShown() throws {
        var plan = Plan()
        try plan.add(Plan.Line(id: "f", kind: .feature, title: "Export", by: .user, at: 1), to: .top)
        try plan.add(Plan.Line(id: "t", kind: .todo, title: "Pick the fonts", by: .user, at: 1), to: .under("f"))
        try plan.add(Plan.Line(id: "s", kind: .session, title: "Embed", by: .lead, at: 1, workspaceID: "embed"), to: .under("t"))
        try plan.add(Plan.Line(id: "p", kind: .session, title: "Subset", by: .lead, at: 1), to: .under("t"))
        try plan.add(Plan.Line(id: "o", kind: .todo, title: "Reply", by: .user, at: 1), to: .top)
        try plan.add(Plan.Line(id: "q", kind: .session, title: "Send it", by: .lead, at: 1), to: .under("o"))
        let feature = try #require(plan.line("f"))
        let todo = try #require(plan.line("t"))
        let reply = try #require(plan.line("o"))
        let open = plan.listing(tasks: ["embed", "other"], folded: [])
        #expect(open.entries == [
            .feature(feature, isFolded: false), .line(todo, inFeature: true), .task(workspaceID: "embed", inFeature: true),
            .line(try #require(plan.line("p")), inFeature: true), .line(reply, inFeature: false),
            .line(try #require(plan.line("q")), inFeature: false)
        ])
        #expect(open.otherTasks == ["other"])
        let folded = plan.listing(tasks: ["embed", "other"], folded: ["f"], shown: ["embed"])
        #expect(folded.entries.prefix(2) == [.feature(feature, isFolded: true), .task(workspaceID: "embed", inFeature: true)])
    }

    @Test func theIslandSaysTheLeadsLineNowTheUsersToDosThenWhatComesNext() throws {
        var plan = Plan()
        try plan.add(Plan.Line(id: "f", kind: .feature, title: "Export", by: .user, at: 1), to: .top)
        try plan.add(Plan.Line(id: "a", kind: .lead, title: "Check the renders", by: .lead, at: 1), to: .under("f"))
        try plan.add(Plan.Line(id: "t", kind: .todo, title: "Reply to the printer", by: .user, at: 1), to: .top)
        try plan.add(Plan.Line(id: "b", kind: .lead, title: "Run the noon train", by: .lead, at: 1), to: .top)
        try plan.add(Plan.Line(id: "p", kind: .session, title: "Page texts", by: .lead, at: 1, after: "t"), to: .top)
        try plan.add(Plan.Line(id: "d", kind: .todo, title: "Pick the offers", by: .user, at: 1), to: .top)
        try plan.check("d", by: .user, at: 2)
        let island = plan.island
        #expect(island.now?.id == "a")
        #expect(island.toDos.map(\.id) == ["t"])
        #expect(island.next.map(\.id) == ["b", "p"])
        try plan.check("a", by: .lead, at: 3)
        #expect(plan.island.now?.id == "b")
    }

    /// By feature, in the order the Lead first proposed into each: a line under a feature's line goes into it, and a
    /// feature the plan doesn't have yet says so until a line taken makes it.
    @Test func theIslandSortsProposalsByTheFeatureTheyGoInto() throws {
        var plan = Plan()
        try plan.add(Plan.Line(id: "m", kind: .todo, title: "Mock the offers", by: .user, at: 1), to: .feature(title: "Pricing page", id: "f"))
        try plan.add(Plan.Line(id: "x", kind: .todo, title: "Reply to the printer", by: .user, at: 1), to: .top)
        func propose(_ id: String, _ kind: Plan.Line.Kind, to place: Plan.Place) throws {
            try plan.propose(Plan.Line(id: id, kind: kind, title: id, by: .lead, at: 2), to: place)
        }
        try propose("p1", .lead, to: .feature(title: "pricing page", id: "g"))
        try propose("p2", .todo, to: .top)
        try propose("p3", .session, to: .feature(title: "Sync", id: "s"))
        try propose("p4", .step, to: .under("m"))
        try propose("p5", .step, to: .under("x"))
        try propose("p6", .lead, to: .feature(title: "SYNC", id: "t"))
        let groups = { plan.island.proposed.map { [$0.feature ?? "none", $0.isNewFeature ? "new" : "", $0.proposals.map(\.id).joined(separator: " ")] } }
        #expect(groups() == [["Pricing page", "", "p1 p4"], ["none", "", "p2 p5"], ["Sync", "new", "p3 p6"]])
        try plan.take("p3", by: .user)
        #expect(groups().last == ["Sync", "", "p6"])
    }
}