import Foundation
import NiruxCore
import Testing

struct ProductTaskTests {
    typealias Evidence = ProductTask.Evidence
    typealias Problem = ProductRegister.Problem
    typealias Change = ProductTask.Change

    let id = UUID()
    let tried = "Two Macs answer on a real iPhone"
    let shipped: [ProductTask.Criterion] = [.init("On main", means: .merged), .init("In a nightly", means: .nightly)]

    func at(_ time: Double) -> Date { Date(timeIntervalSince1970: time) }

    /// One task the user wrote, with a session linked.
    func register(_ criteria: [ProductTask.Criterion]) throws -> ProductRegister {
        var register = ProductRegister()
        try register.add(.init(title: "Pair several Macs", criteria: criteria), id: id, at: at(1))
        try register.record(.session(id: "mac", title: "Mac"), on: id, at: at(1))
        return register
    }

    func pull(_ number: Int, _ state: Evidence.PullRequest.State, merged: Double? = nil, repository: String = "r") -> Evidence.PullRequest {
        .init(number: number, url: "https://github.com/o/\(repository)/pull/\(number)", state: state, mergedAt: merged.map(at))
    }

    /// Settles the task, then reads it.
    func read(_ register: inout ProductRegister, _ pulls: [Evidence.PullRequest], at time: Double) throws -> ProductTask.Reading {
        try register.settle(id, pulls, at: at(time))
        return try #require(register.item(id)).reading(Evidence(pullRequests: pulls))
    }

    func check(_ register: inout ProductRegister, _ passed: Bool = true, at time: Double) throws {
        try register.check(id, tried, passed, "The second Mac replaces the first", at: at(time))
    }

    @Test func aMergeLeadsToProofAndOnlyAPersonConfirmsTheDelivery() throws {
        var register = try register(shipped + [.init(tried)])
        #expect(try read(&register, [pull(7, .checksRunning)], at: 2).word == "Checks")
        #expect(register.item(id)?.stage == .build)
        var reading = try read(&register, [pull(7, .merged, merged: 3)], at: 4)
        #expect(reading.word == "Nightly" && reading.state == .waiting && reading.since == at(3))
        #expect(register.item(id)?.stage == .proof)

        let merged = register
        for state in [Evidence.PullRequest.State.checksRunning, .closed, .merged] { _ = try read(&register, [pull(7, state)], at: 5) }
        #expect(register == merged, "a merge is final")

        #expect(try read(&register, [pull(7, .carried)], at: 5).word == "To verify")
        #expect(throws: Problem("Verify the current brief before delivery.")) { try register.record(.delivered(version: "1.2"), on: id, at: at(5)) }
        try check(&register, at: 6)
        reading = try read(&register, [pull(7, .carried)], at: 7)
        #expect(reading.word == "Verified" && reading.state == .yours && reading.since == at(6))
        #expect(register.item(id)?.delivery == nil && register.item(id)?.stage == .proof, "proven, not delivered")

        try register.record(.delivered(version: "1.2"), on: id, at: at(8))
        #expect(try read(&register, [pull(7, .carried)], at: 9).phrase == "1.2")
        let later = [pull(9, .merged, merged: 10), pull(8, .merged, merged: 2)]
        #expect(try read(&register, later, at: 11).phrase == "1.2 · #9 came after")
        #expect(register.item(id)?.stage == .delivered, "newer code is told, and takes nothing back")
    }

    @Test func factsAloneAreNeverADelivery() throws {
        var register = try register(shipped)
        let reading = try read(&register, [pull(7, .carried, merged: 2)], at: 3)
        #expect(reading.word == "Verified" && reading.state == .yours)
        #expect(register.item(id)?.delivery == nil)
        #expect(register.item(id)?.isProven == true)
        _ = try read(&register, [pull(8, .checksRunning)], at: 4)
        #expect(register.item(id)?.isProven == false, "a pull request is open again")

        var bare = try self.register([])
        #expect(try read(&bare, [pull(7, .carried, merged: 2)], at: 3).word == "Merged")
        #expect(throws: Problem.self) { try bare.record(.delivered(version: "1"), on: id, at: at(4)) }
    }

    @Test func aCheckSpeaksForTheCodeItSaw() throws {
        var register = try register([.init(tried)])
        _ = try read(&register, [pull(7, .merged, merged: 3)], at: 4)
        try check(&register, at: 5)
        #expect(try read(&register, [pull(7, .merged), pull(8, .open)], at: 6).word == "PR open")
        #expect(register.item(id)?.check?.passed == true, "nothing newer merged yet")
        #expect(try read(&register, [pull(8, .merged, merged: 5)], at: 7).word == "To verify", "merged at the very moment of the check")
        #expect(register.item(id)?.checks.count == 1, "the old check stays in the history")

        try check(&register, at: 9)
        let checked = register
        _ = try read(&register, [pull(9, .merged, merged: 8)], at: 10)
        #expect(register.item(id)?.check == checked.item(id)?.check, "merged before the check, seen after it")
        _ = try read(&register, [pull(10, .merged)], at: 11)
        #expect(register.item(id)?.check != nil, "first seen merged, at no known time: nothing is concluded")
        _ = try read(&register, [pull(11, .open)], at: 12)
        _ = try read(&register, [pull(11, .merged)], at: 13)
        #expect(register.item(id)?.check == nil, "Nirux saw it open, then merged")
    }

    @Test func aFailedCheckStaysUntilTheFixIsWhereItCanBeTried() throws {
        var register = try register(shipped + [.init(tried)])
        _ = try read(&register, [pull(7, .carried, merged: 2)], at: 3)
        try check(&register, false, at: 4)
        var reading = try read(&register, [], at: 5)
        #expect(reading.word == "Retry" && reading.state == .failed && reading.phrase == "Its last check failed")
        #expect(register.item(id)?.stage == .build && register.item(id)?.unchecked?.text == tried)
        #expect(try read(&register, [pull(9, .merged, merged: 6)], at: 7).word == "Retry", "no nightly carries the fix yet")
        reading = try read(&register, [pull(9, .carried)], at: 8)
        #expect(reading.word == "To verify" && register.item(id)?.stage == .proof)
    }

    @Test func severalCriteriaAreCheckedOneByOne() throws {
        var register = try register([.init(tried), "The list survives a restart"])
        try check(&register, at: 2)
        #expect(register.item(id)?.check == nil && register.item(id)?.unchecked?.text == "The list survives a restart")
        try register.check(id, "The list survives a restart", false, "Empty", at: at(3))
        #expect(register.item(id)?.check?.passed == false)
        #expect(register.item(id)?.delegation.hasSuffix("Delivery criteria\n\(tried)\nThe list survives a restart\n\nFailed verification\nEmpty") == true)
        try register.check(id, "The list survives a restart", true, "Two Macs", at: at(4))
        #expect(register.item(id)?.check?.seen.note == "Two Macs" && register.item(id)?.isProven == true)
        #expect(throws: Problem.self) { try register.edit(id, brief: .init(title: "Pair", criteria: ["One", "One "]), at: at(5)) }
    }

    @Test func criteriaAreEditedOnePerLineAndTextLeftAsItWasKeepsThemWhole() {
        var brief = ProductRegister.Brief(title: "Pair", criteria: ["Two Macs\n\nOn a real iPhone", .init("In a nightly", means: .nightly)])
        let before = brief
        brief.setCriteria(from: brief.criteriaText)
        #expect(brief == before)
        brief.setCriteria(from: "Two Macs\n \n On a real iPhone")
        #expect(brief.criteria == ["Two Macs", "On a real iPhone", .init("In a nightly", means: .nightly)])
    }

    @Test func theHistoryTellsWhoDidWhat() throws {
        var register = try register([.init(tried)])
        let seen = ProductTask.Witness(note: " Both answer\n", build: "Nightly", device: "iPhone 16")
        try register.record(.checked(criterion: tried, passed: true, seen: seen), on: id, at: at(2))
        _ = try read(&register, [pull(7, .merged, merged: 3)], at: 4)
        try check(&register, at: 5)
        try register.record(.delivered(version: " 1.2 "), on: id, at: at(6))
        #expect(register.item(id)?.events.dropFirst(2).map(\.story) == [
            "You linked the session “Mac”",
            "You checked “\(tried)” · Both answer · Nightly · iPhone 16",
            "Nirux read #7: merged",
            "Nirux asks “\(tried)” again: it was checked before the last merge",
            "You checked “\(tried)” · The second Mac replaces the first",
            "You confirmed the delivery in 1.2"
        ])
        #expect(register.item(id)?.events.last?.when == at(6))
    }

    @Test func eachChangeIsItsAuthorsToMake() throws {
        var register = try register([.init(tried)])
        let before = register
        let personal: [Change] = [
            .after(tasks: []), .taken, .session(id: "x", title: "x"), .checked(criterion: tried, passed: true, seen: .init(note: "x")),
            .delivered(version: "1"), .reopened(why: "x"), .dropped(why: "x")
        ]
        for author in [ProductTask.Author.lead, .agent, .nirux, .parentTask] {
            for change in personal { #expect(throws: Problem.self) { try register.record(change, on: id, by: author, at: at(2)) } }
        }
        for author in [ProductTask.Author.agent, .nirux] {
            #expect(throws: Problem.self) { try register.edit(id, brief: .init(title: "Other"), by: author, at: at(2)) }
            #expect(throws: Problem.self) { try register.record(.note(text: "x"), on: id, by: author, at: at(2)) }
            #expect(throws: Problem.self) { try register.add(.init(title: "Other"), id: UUID(), by: author, at: at(2)) }
        }
        for author in [ProductTask.Author.user, .lead, .nirux] {
            #expect(throws: Problem.self) { try register.record(.learned(session: "mac", text: "x"), on: id, by: author, at: at(2)) }
            #expect(throws: Problem.self) { try register.record(.again(criterion: tried), on: id, by: author, at: at(2)) }
        }
        #expect(throws: Problem.self) { try register.record(.learned(session: "other", text: "x"), on: id, by: .agent, at: at(2)) }
        #expect(register == before, "a refused change leaves the task as it was")
        try register.record(.learned(session: "mac", text: "The list reads /pairings"), on: id, by: .agent, at: at(2))
        #expect(register.item(id)?.events.last?.by == .agent)
    }

    @Test func theLeadsBriefIsTheUsersToTake() throws {
        var register = ProductRegister()
        try register.add(.init(title: "Widget"), id: id, by: .lead, at: at(1))
        try register.edit(id, brief: .init(title: "Home screen widget", priority: .high), by: .lead, at: at(2))
        #expect(register.item(id)?.reading(Evidence()).word == "To take")
        var written = register
        try register.record(.taken, on: id, at: at(3))
        #expect(register.item(id)?.reading(Evidence()).word == "")
        try written.edit(id, brief: .init(title: "My words"), at: at(3))
        for var register in [register, written] {
            #expect(register.item(id)?.isTaken == true)
            #expect(throws: Problem.self) { try register.edit(id, brief: .init(title: "The Lead's again"), by: .lead, at: at(4)) }
            try register.record(.note(text: "Linear has more"), on: id, by: .lead, at: at(4))
        }
    }

    @Test func whatStopsAnAgentReadsFirstThenWhatFailedThenTheWork() throws {
        var register = try register([.init(tried)])
        let pulls = [pull(7, .readyToMerge), pull(8, .checksFailed("test")), pull(9, .conflicts)]
        try register.settle(id, pulls, at: at(2))
        try register.check(id, tried, false, "It doesn’t", at: at(3))
        let task = try #require(register.item(id))
        let sessions: [Evidence.Session] = [
            .init(title: "Mac", state: .working, since: at(5)), .init(title: "iOS", state: .working, since: at(4)),
            .init(title: "Web", state: .failed("rate limited"), since: at(6)), .init(title: "CLI", state: .needsUser(question: "Five Macs at most?"), since: at(7))
        ]
        func reads(_ count: Int, _ pulls: [Evidence.PullRequest], awaited: String? = nil) -> ProductTask.Reading {
            task.reading(Evidence(sessions: Array(sessions.prefix(count)), pullRequests: pulls, isPlanned: true, awaited: awaited))
        }
        #expect(reads(4, pulls).phrase == "Five Macs at most?" && reads(4, pulls).state == .needsUser && reads(4, pulls).since == at(7))
        #expect(reads(3, pulls).phrase == "Web · rate limited" && reads(3, pulls).since == at(6))
        #expect(reads(2, pulls).phrase == "test failed on #8")
        #expect(reads(2, [pulls[0], pulls[2]]).word == "Conflicts")
        #expect(reads(2, [pulls[0]]).phrase == "2 sessions are working" && reads(2, [pulls[0]]).since == at(4))
        #expect(reads(0, [pulls[0]]).word == "Retry")
    }

    @Test func aNightlyProvesOnlyWhatItsRepositoryMergedBefore() throws {
        func isProven(_ pulls: Evidence.PullRequest...) throws -> Bool? {
            var register = try register(shipped)
            _ = try read(&register, pulls, at: 9)
            return register.item(id)?.isProven
        }
        let carried = pull(1, .carried, merged: 3)
        #expect(try isProven(carried, pull(2, .merged, merged: 3)) == false, "one train, the same second")
        #expect(try isProven(pull(2, .merged, merged: 3), carried) == false, "in either order")
        #expect(try isProven(carried, pull(2, .merged)) == false, "merged nobody knows when")
        #expect(try isProven(pull(2, .merged), pull(4, .carried, merged: 10)) == true, "before it was seen at least")
        #expect(try isProven(carried, pull(2, .merged, merged: 4), pull(3, .carried, merged: 5, repository: "web")) == false)
        #expect(try isProven(carried, pull(2, .merged, merged: 4), pull(4, .carried, merged: 5)) == true)
    }

    @Test func aNightlyCarriesWhatItsRepositoryShipsAndNothingElse() throws {
        var register = try register(shipped)
        _ = try read(&register, [pull(7, .merged, merged: 2), pull(3, .merged, merged: 2, repository: "web")], at: 3)
        #expect(register.item(id)?.awaited?.means == .nightly && register.item(id)?.isProven == false)
        _ = try read(&register, [pull(7, .carried), pull(8, .merged, merged: 4)], at: 5)
        #expect(register.item(id)?.isProven == false, "#8 is in no nightly yet")
        _ = try read(&register, [pull(8, .carried)], at: 6)
        #expect(register.item(id)?.isProven == true, "the web repository has no nightly to wait for")
        _ = try read(&register, [pull(9, .merged, merged: 7)], at: 8)
        #expect(register.item(id)?.isProven == false)
        _ = try read(&register, [pull(10, .carried, merged: 9)], at: 10)
        #expect(register.item(id)?.isProven == true, "#9 merged into #10's branch: no changelog lists it")
    }

    @Test func aLinkFollowsItsLinearIssueByTheIdThatNeverChanges() throws {
        func issue(_ id: String, _ key: String, slug: String = "pair") throws -> LinearIssue {
            let json = #"{"id":"\#(id)","identifier":"\#(key)","url":"https://linear.app/demo/issue/\#(key)/\#(slug)","title":"Pair","#
                + #""state":{"id":"s1","name":"Todo"},"team":{"id":"t1","name":"Demo"}}"#
            return try JSONDecoder().decode(LinearIssue.self, from: Data(json.utf8))
        }
        func brief(_ title: String, _ key: String) -> ProductRegister.Brief { .init(title: title, linearURL: "https://linear.app/Demo/issue/\(key)") }
        var register = ProductRegister()
        let other = UUID()
        try register.add(brief("Pair", "dem-12"), id: id, at: at(1))
        try register.add(brief("Other", "DEM-13"), id: other, at: at(1))
        let link = try #require(register.item(id)?.brief.linear), otherLink = try #require(register.item(other)?.brief.linear)
        #expect(link.workspace == "demo" && link.key == "DEM-12")
        let read = try #require(register.item(id))
        try register.identify(id, as: issue("b2", "DEM-13"), through: otherLink, at: at(2))
        #expect(register.item(id) == read, "an answer about another link")
        try register.identify(id, as: issue("a1", "DEM-12"), through: link, at: at(2))
        let followed = register
        try register.identify(id, as: issue("a1", "DEM-12", slug: "pair-two-macs"), through: link, at: at(3))
        #expect(register == followed, "a new title is no news")
        try register.identify(id, as: issue("a1", "OPS-4"), through: link, at: at(4))
        let moved = try #require(register.item(id))
        #expect(moved.issue?.key == "OPS-4" && moved.brief == read.brief, "it changed team")
        #expect(moved.events.last?.by == .nirux && moved.course == read.course && !moved.isRewritten(since: read))
        #expect(moved.reading(.init()).since == read.reading(.init()).since)

        #expect(throws: Problem("OPS-4 already belongs to P-1 · Pair.")) { try register.identify(other, as: issue("a1", "OPS-4"), through: otherLink, at: at(5)) }
        #expect(throws: Problem.self, "under its new key too") { try register.edit(other, brief: brief("Other", "OPS-4"), at: at(5)) }

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ProductRegister.Store(fileURL: folder.appendingPathComponent("product.json"))
        func schema() throws -> Int? {
            (try JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any])?["schemaVersion"] as? Int
        }
        try store.update { try $0.add(brief("Pair", "DEM-12"), id: id, at: at(1)) }
        #expect(try schema() == 2, "a build that doesn't know Linear still reads it")
        try store.update { $0 = register }
        #expect(try schema() == 3 && store.load() == register)
        try register.edit(id, brief: brief("Pair", "DEM-14"), at: at(6))
        #expect(register.item(id)?.issue == nil, "another link, another issue")
    }

    @Test func whatNiruxNotesIsNobodysChange() throws {
        var register = try register([.init(tried)])
        let read = try #require(register.item(id))
        try register.settle(id, [pull(7, .merged, merged: 2)], at: at(3))
        #expect(register.item(id) != read && register.item(id)?.isRewritten(since: read) == false)
        try register.record(.note(text: "Seen on two Macs"), on: id, at: at(4))
        #expect(register.item(id)?.isRewritten(since: read) == false, "nor does a note")
        try register.record(.priority(to: .low), on: id, at: at(4))
        #expect(register.item(id)?.isRewritten(since: read) == true)
    }

    @Test func aBriefWaitsForOneFactBesideItsChecks() throws {
        var brief = ProductRegister.Brief(title: "Pair", criteria: [.init(tried)])
        brief.fact = .merged
        brief.fact = .nightly
        brief.setCriteria(from: "\(tried)\nIt restarts")
        #expect(brief.criteria.map(\.means) == [.attestation, .attestation, .nightly])
        #expect(brief.criteriaText == "\(tried)\nIt restarts")
        brief.fact = nil
        #expect(brief.criteria.map(\.means) == [.attestation, .attestation])
    }

    @Test func aTaskNobodyWorksOnSaysWhatItWaitsFor() throws {
        var register = try register([.init(tried)])
        func word(_ pulls: [Evidence.PullRequest] = [], planned: Bool = false, awaited: String? = nil) -> String? {
            register.item(id)?.reading(Evidence(pullRequests: pulls, isPlanned: planned, awaited: awaited)).word
        }
        #expect(word() == "Idle" && word(planned: true) == "Today" && word(planned: true, awaited: "P-2") == "After P-2")
        try register.settle(id, [pull(7, .open)], at: at(2))
        #expect(word([pull(7, .readyToMerge)], awaited: "P-2") == "To merge" && word() == "PR open")
        try register.settle(id, [pull(7, .closed)], at: at(3))
        #expect(register.item(id)?.stage == .build && word() == "Idle", "closed without a merge")
        try register.settle(id, [pull(7, .open), pull(7, .merged, merged: 3, repository: "web")], at: at(4))
        #expect(register.item(id)?.pullRequests.map(\.standing) == [.open, .merged], "one number in two repositories, one opened again")
        #expect(register.item(id)?.isMerged == false)
    }

    @Test func aPersonReopensADeliveredTaskToTryItAgainAndADroppedOneAsItWas() throws {
        var register = try register([.init(tried)])
        #expect(throws: Problem.self) { try register.record(.reopened(why: "x"), on: id, at: at(2)) }
        try check(&register, at: 2)
        try register.record(.dropped(why: "Wrong scope"), on: id, at: at(3))
        #expect(register.item(id)?.reading(Evidence()).state == .dropped)
        #expect(throws: Problem.self) { try register.record(.delivered(version: "1"), on: id, at: at(3)) }
        #expect(throws: Problem.self) { try register.record(.reopened(why: " "), on: id, at: at(4)) }
        try register.record(.reopened(why: "Back in scope"), on: id, at: at(4))
        #expect(register.item(id)?.check?.passed == true, "it comes back with its proofs")
        try register.record(.delivered(version: "1"), on: id, at: at(5))
        try register.record(.reopened(why: "It came back"), on: id, at: at(6))
        #expect(register.item(id)?.delivery == nil && register.item(id)?.check == nil && register.item(id)?.checks.count == 1)
        #expect(register.item(id)?.stage == .build)
    }
}
