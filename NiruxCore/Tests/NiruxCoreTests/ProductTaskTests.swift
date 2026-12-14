import Foundation
import NiruxCore
import Testing

struct ProductTaskTests {
    typealias Evidence = ProductTask.Evidence
    typealias Refusal = ProductTask.Refusal

    let seen = ProductTask.Witness(build: "Nightly 2026-12-16", device: "iPhone 16 Pro", note: "Both Macs answer")
    let attest = "Yours · attest “Two Macs answer on a real iPhone”"

    /// The user's task with its brief and three criteria: on main, in a nightly, tried by a person.
    func task() throws -> ProductTask {
        var task = try ProductTask(id: "pair", by: .user, at: 1)
        try task.record(.brief(text: "Pair several Macs with one iPhone."), by: .user, at: 1)
        try task.record(.criterion(id: "merged", text: "Every pull request is on main", means: .merged), by: .user, at: 1)
        try task.record(.criterion(id: "nightly", text: "A nightly carries them", means: .nightly), by: .user, at: 1)
        try task.record(.criterion(id: "tried", text: "Two Macs answer on a real iPhone", means: .attestation), by: .user, at: 1)
        return task
    }

    /// The user's task whose one criterion a person tries.
    func tried() throws -> ProductTask {
        var task = try ProductTask(id: "pair", by: .user, at: 1)
        try task.record(.brief(text: "Pair several Macs with one iPhone."), by: .user, at: 1)
        try task.record(.criterion(id: "tried", text: "Two Macs answer on a real iPhone", means: .attestation), by: .user, at: 1)
        return task
    }

    func url(_ number: Int, repository: String = "r") -> String { "https://github.com/o/\(repository)/pull/\(number)" }

    func session(
        _ id: String, _ state: Evidence.Session.State = .idle, since: TimeInterval = 2, pull: String? = nil, reported: Bool = false
    ) -> Evidence.Session {
        Evidence.Session(workspaceID: id, title: id, state: state, since: since, pullRequest: pull, hasReported: reported)
    }

    func pull(_ number: Int, _ state: Evidence.PullRequest.State, since: TimeInterval = 3, repository: String = "r") -> Evidence.PullRequest {
        Evidence.PullRequest(number: number, url: url(number, repository: repository), state: state, since: since)
    }

    /// One session, idle, its pull request #7 in the state given.
    func mac(_ state: Evidence.PullRequest.State) -> Evidence {
        Evidence(sessions: [session("mac", pull: url(7))], pullRequests: [pull(7, state)])
    }

    @Test func mergedIsNotDeliveredUntilANightlyCarriesItAndAPersonAttests() throws {
        var task = try task()
        #expect(task.reading(Evidence(), at: 2).phrase == "Ready · not started")
        #expect(task.reading(Evidence(sessions: [session("mac", .working)]), at: 2).phrase == "Working · mac")
        var reading = task.reading(mac(.checksRunning), at: 3)
        #expect(reading.state == .waiting && reading.phrase == "Checks running · #7" && reading.station == .build)

        task.settle(mac(.merged), at: 4)
        let merged = task.events
        task.settle(mac(.checksRunning), at: 4)
        #expect(task.events == merged, "a merge is final")
        reading = task.reading(mac(.merged), at: 4)
        #expect(reading.state == .waiting && reading.phrase == "Waiting for the nightly" && reading.since == 4 && reading.station == .proof)
        task.settle(mac(.carried), at: 5)
        reading = task.reading(mac(.carried), at: 5)
        #expect(reading.state == .yours && reading.phrase == attest && reading.station == .proof)
        #expect(task.deliveredAt == nil)

        #expect(throws: Refusal.notAllowed(.delivered)) { try task.record(.delivered, by: .nirux, at: 5) }
        #expect(throws: Refusal.notAllowed(.fact(criterion: "nightly", holds: true))) {
            try task.record(.fact(criterion: "nightly", holds: true), by: .user, at: 5)
        }
        try task.record(.attested(criterion: "tried", witness: seen), by: .user, at: 6)
        task.settle(mac(.carried), at: 6)
        let journal = task.events
        task.settle(mac(.readyToMerge), at: 9)
        #expect(task.events == journal, "settling again records nothing, and nothing follows a nightly")
        reading = task.reading(mac(.readyToMerge), at: 9)
        #expect(reading.state == .delivered && reading.phrase == "Delivered" && reading.since == 6 && reading.station == .proof)
    }

    @Test func aRefutedProofFailsTheTaskUntilAFixIsCarriedAndTriedAgain() throws {
        var task = try task()
        task.settle(mac(.carried), at: 5)
        let broken = ProductTask.Witness(build: "Nightly 2026-12-16", device: "iPhone 16 Pro", note: "The second Mac replaces the first")
        try task.record(.refuted(criterion: "tried", witness: broken), by: .user, at: 6)
        var reading = task.reading(mac(.carried), at: 6)
        #expect(reading.state == .failed && reading.phrase == "Doesn’t work · The second Mac replaces the first" && reading.since == 6)

        let fixing = Evidence(sessions: [session("mac", pull: url(7)), session("fix", .working, since: 7)], pullRequests: [pull(7, .carried)])
        #expect(task.reading(fixing, at: 7).phrase == "Working · fix")
        let fix = { (state: Evidence.PullRequest.State) in
            Evidence(
                sessions: [session("mac", pull: url(7)), session("fix", pull: url(9))], pullRequests: [pull(7, .carried), pull(9, state)]
            )
        }
        task.settle(fix(.merged), at: 8)
        #expect(task.reading(fix(.merged), at: 8).state == .failed, "merged, not yet in a nightly: still what the user saw")
        task.settle(fix(.carried), at: 9)
        reading = task.reading(fix(.carried), at: 9)
        #expect(reading.state == .yours && reading.phrase == attest && reading.since == 8)

        try task.record(.attested(criterion: "tried", witness: seen), by: .user, at: 10)
        task.settle(fix(.carried), at: 10)
        #expect(task.deliveredAt == 10)
        #expect(task.events.contains { $0.change == .refuted(criterion: "tried", witness: broken) })
    }

    @Test func anAttestationOlderThanAMergeIsAskedAgainOnceTheFactsHold() throws {
        var task = try task()
        let half = Evidence(sessions: [session("mac", pull: url(7)), session("ios", .working)], pullRequests: [pull(7, .merged)])
        task.settle(half, at: 4)
        try task.record(.attested(criterion: "tried", witness: seen), by: .user, at: 5)
        let both = { (state: Evidence.PullRequest.State) in
            Evidence(
                sessions: [session("mac", pull: url(7)), session("ios", pull: url(8))], pullRequests: [pull(7, .carried), pull(8, state)]
            )
        }
        task.settle(both(.merged), at: 6)
        #expect(task.criteria.last?.holds == true, "the nightly doesn't carry it yet: nothing new to try")
        task.settle(both(.carried), at: 7)
        #expect(task.deliveredAt == nil)
        #expect(task.reading(both(.carried), at: 7).phrase == attest)
    }

    @Test func newWorkOnADeliveredTaskTakesTheDeliveryBackWhenItLands() throws {
        var task = try tried()
        task.settle(mac(.merged), at: 4)
        try task.record(.attested(criterion: "tried", witness: seen), by: .user, at: 6)
        task.settle(mac(.merged), at: 6)
        #expect(task.deliveredAt == 6)

        let more = { (state: Evidence.Session.State, pulls: [Evidence.PullRequest]) in
            Evidence(
                sessions: [session("mac", pull: url(7)), session("more", state, since: 8, pull: pulls.isEmpty ? nil : url(9))],
                pullRequests: [pull(7, .merged)] + pulls
            )
        }
        var reading = task.reading(more(.working, []), at: 8)
        #expect(reading.state == .working && reading.station == .build)
        reading = task.reading(more(.idle, [pull(9, .checksRunning)]), at: 9)
        #expect(reading.state == .waiting && reading.phrase == "Checks running · #9" && reading.station == .build)
        task.settle(more(.idle, [pull(9, .checksRunning)]), at: 9)
        #expect(task.deliveredAt == 6, "nothing landed yet")
        task.settle(more(.idle, [pull(9, .merged)]), at: 10)
        #expect(task.deliveredAt == nil)
        #expect(task.reading(more(.idle, [pull(9, .merged)]), at: 10).phrase == attest)

        var facts = try self.task()
        facts.settle(mac(.carried), at: 5)
        try facts.record(.attested(criterion: "tried", witness: seen), by: .user, at: 6)
        facts.settle(mac(.carried), at: 6)
        facts.settle(Evidence(sessions: [session("mac", pull: url(7)), session("more", .working)], pullRequests: [pull(7, .carried)]), at: 8)
        #expect(facts.deliveredAt == nil, "its sessions are no longer over")
    }

    @Test func aLeadsBriefIsTheUsersToTakeAndIsNeverDeliveredBefore() throws {
        var task = try ProductTask(id: "widget", by: .lead, at: 1)
        try task.record(.brief(text: "Waiting tasks on the home screen."), by: .lead, at: 1)
        try task.record(.criterion(id: "merged", text: "It is on main", means: .merged), by: .lead, at: 1)
        task.settle(mac(.merged), at: 2)
        #expect(task.criteria[0].holds && task.deliveredAt == nil)
        let linear = Evidence(sessions: [session("mac", pull: url(7))], pullRequests: [pull(7, .merged)], source: "Linear")
        #expect(task.reading(linear, at: 2).phrase == "Yours · a brief from Linear to take")
        #expect(task.reading(mac(.merged), at: 2).phrase == "Yours · a brief from the Lead to take")

        try task.record(.taken, by: .user, at: 3)
        let before = task
        #expect(throws: Refusal.taken) { try task.record(.brief(text: "Another promise"), by: .lead, at: 4) }
        #expect(throws: Refusal.taken) { try task.record(.criterion(id: "more", text: "More", means: .attestation), by: .lead, at: 4) }
        #expect(task == before)
        try task.record(.note(text: "Linear moved it to In Review"), by: .lead, at: 4)
        task.settle(mac(.merged), at: 4)
        #expect(task.deliveredAt == 4)
        try task.record(.brief(text: ""), by: .user, at: 5)
        #expect(task.deliveredAt == nil, "a task without its brief isn't delivered")
    }

    @Test func onlyThePersonAttestsReopensOrDropsAndARefusalChangesNothing() throws {
        var task = try task()
        task.settle(Evidence(sessions: [session("mac")]), at: 2)
        let before = task
        let personal: [ProductTask.Change] = [
            .taken, .attested(criterion: "tried", witness: seen), .refuted(criterion: "tried", witness: seen),
            .reopened(why: "x"), .dropped(why: "x"), .after(task: "other")
        ]
        for author in [ProductTask.Author.lead, .agent, .nirux, .parentTask] {
            for change in personal {
                #expect(throws: Refusal.notAllowed(change)) { try task.record(change, by: author, at: 3) }
            }
        }
        for change in [ProductTask.Change.created, .brief(text: "x"), .criterion(id: "c", text: "x", means: .merged), .note(text: "x")] {
            #expect(throws: Refusal.notAllowed(change)) { try task.record(change, by: .agent, at: 3) }
        }
        for author in [ProductTask.Author.user, .lead, .nirux, .parentTask] {
            #expect(throws: Refusal.notAllowed(.learned(workspaceID: "mac", text: "x"))) {
                try task.record(.learned(workspaceID: "mac", text: "x"), by: author, at: 3)
            }
        }
        #expect(throws: Refusal.notASession("other")) { try task.record(.learned(workspaceID: "other", text: "x"), by: .agent, at: 3) }
        #expect(task == before)
        #expect("\(Refusal.notAllowed(.attested(criterion: "tried", witness: seen)))" == "Only a person attests a proof.")

        try task.record(.learned(workspaceID: "mac", text: "The list reads /pairings"), by: .agent, at: 3)
        for author in [ProductTask.Author.user, .lead, .nirux] { try task.record(.note(text: "x"), by: author, at: 3) }
        try task.record(.dropped(why: "Not this quarter"), by: .user, at: 5)
        #expect(task.reading(Evidence(sessions: [session("mac", .working)]), at: 5).phrase == "Dropped")
    }

    @Test func aChangeMustFitTheTask() throws {
        var task = try task()
        let before = task
        #expect(throws: Refusal.exists("pair")) { try task.record(.created, by: .user, at: 2) }
        #expect(throws: Refusal.takenCriterion("tried")) {
            try task.record(.criterion(id: "tried", text: "Again", means: .attestation), by: .user, at: 2)
        }
        #expect(throws: Refusal.noText) { try task.record(.criterion(id: "blank", text: " ", means: .attestation), by: .user, at: 2) }
        #expect(throws: Refusal.noCriterion("gone")) { try task.record(.attested(criterion: "gone", witness: seen), by: .user, at: 2) }
        #expect(throws: Refusal.readByNirux("merged")) { try task.record(.attested(criterion: "merged", witness: seen), by: .user, at: 2) }
        #expect(throws: Refusal.afterItself) { try task.record(.after(task: "pair"), by: .user, at: 2) }
        #expect(throws: Refusal.nothingToAskAgain) { try task.record(.reopened(why: "x"), by: .user, at: 2) }
        #expect(task == before)
        try task.record(.after(task: "accounts"), by: .user, at: 2)
        #expect(task.after == "accounts")
        try task.record(.after(task: nil), by: .user, at: 2)
        #expect(task.after == nil)

        var none = ProductTask(id: "none")
        #expect(throws: Refusal.noTask("none")) { try none.record(.brief(text: "x"), by: .user, at: 2) }
        none.settle(mac(.carried), at: 2)
        #expect(none.events.isEmpty)
    }

    @Test func aTaskNoSessionWorkedOnIsDeliveredOnAPersonsWord() throws {
        var task = try tried()
        try task.record(.attested(criterion: "tried", witness: seen), by: .user, at: 2)
        task.settle(Evidence(), at: 2)
        let reading = task.reading(Evidence(), at: 3)
        #expect(reading.state == .delivered && reading.station == .proof && reading.since == 2)
    }

    @Test func aBriefWithoutCriteriaIsNeverDelivered() throws {
        var task = try ProductTask(id: "bare", by: .user, at: 1)
        #expect(task.reading(Evidence(), at: 1).phrase == "Yours · write the brief")
        try task.record(.brief(text: "A brief, no criterion."), by: .user, at: 1)
        #expect(task.reading(Evidence(sessions: [session("mac", .working)]), at: 2).state == .working)
        task.settle(mac(.carried), at: 5)
        let reading = task.reading(mac(.carried), at: 5)
        #expect(task.deliveredAt == nil)
        #expect(reading.state == .yours && reading.phrase == "Yours · say what proves it" && reading.station == .brief)
    }

    @Test func whatStopsAnAgentReadsFirstThenWhatFailedThenTheWork() throws {
        let task = try task()
        let sessions = [
            session("ios", .working, since: 5), session("mac", .working, since: 4),
            session("web", .failed("Build failed"), since: 6), session("cli", .needsUser(question: "Five Macs at most?"), since: 7)
        ]
        let pulls = [pull(7, .readyToMerge), pull(8, .checksFailed("test"), since: 8), pull(9, .conflicts, since: 9)]
        var reading = task.reading(Evidence(sessions: sessions, pullRequests: pulls), at: 9)
        #expect(reading.state == .needsUser && reading.phrase == "Needs you · “Five Macs at most?”" && reading.since == 7)
        reading = task.reading(Evidence(sessions: Array(sessions.prefix(3)), pullRequests: pulls), at: 9)
        #expect(reading.state == .failed && reading.phrase == "Build failed" && reading.since == 6)
        reading = task.reading(Evidence(sessions: Array(sessions.prefix(2)), pullRequests: pulls), at: 9)
        #expect(reading.state == .failed && reading.phrase == "Checks failed: test · #8" && reading.since == 8)
        reading = task.reading(Evidence(sessions: Array(sessions.prefix(2)), pullRequests: [pulls[0], pulls[2]]), at: 9)
        #expect(reading.phrase == "Conflicts with main · #9")
        reading = task.reading(Evidence(sessions: Array(sessions.prefix(2)), pullRequests: [pulls[0]]), at: 9)
        #expect(reading.state == .working && reading.phrase == "Working · 2 sessions" && reading.since == 4)
        #expect(task.reading(mac(.readyToMerge), at: 9).phrase == "Ready to merge · #7")
        #expect(task.reading(mac(.inMergeTrain), at: 9).phrase == "In the merge train · #7")
    }

    @Test func aTaskNobodyWorksOnSaysWhatItWaitsFor() throws {
        var task = try task()
        #expect(task.reading(Evidence(planned: ["List the Macs"], awaited: "Accounts"), at: 2).phrase == "After “Accounts”")
        let planned = task.reading(Evidence(planned: ["List the Macs"]), at: 2)
        #expect(planned.state == .yours && planned.phrase == "Yours · start “List the Macs”")
        task.settle(Evidence(sessions: [session("mac")]), at: 3)
        let idle = task.reading(Evidence(sessions: [session("mac")]), at: 9)
        #expect(idle.state == .unattended && idle.phrase == "No one on it" && idle.since == 3)

        let study = try tried()
        #expect(study.reading(Evidence(sessions: [session("mac")]), at: 3).state == .unattended, "idle, and it sent no result")
        #expect(study.reading(Evidence(sessions: [session("mac", reported: true)]), at: 3).phrase == attest)

        task.settle(mac(.checksRunning), at: 4)
        let abandoned = Evidence(closed: ["mac"], pullRequests: [pull(7, .closed)])
        task.settle(abandoned, at: 5)
        #expect(task.criteria.allSatisfy { !$0.holds }, "its work stopped with nothing on main")
        #expect(task.reading(abandoned, at: 9).state == .unattended)
    }

    @Test func aSessionIsOverOnceClosedAndNothingIsConcludedOfOneNobodyNames() throws {
        var task = try task()
        let sessions = [session("mac", pull: url(7)), session("study", reported: true), session("ios", pull: url(8))]
        task.settle(Evidence(sessions: sessions, pullRequests: [pull(7, .carried), pull(8, .readyToMerge)]), at: 4)
        #expect(task.criteria.allSatisfy { !$0.holds })
        let two = Array(sessions.prefix(2))
        task.settle(Evidence(sessions: two, closed: ["ios"], pullRequests: [pull(7, .carried), pull(8, .readyToMerge)]), at: 5)
        #expect(task.criteria.allSatisfy { !$0.holds }, "its session closed, its pull request still open")
        task.settle(Evidence(sessions: two, pullRequests: [pull(7, .carried), pull(8, .closed)]), at: 6)
        #expect(task.criteria.allSatisfy { !$0.holds }, "ios is neither open nor closed: unknown")
        task.settle(Evidence(sessions: two, closed: ["ios"], pullRequests: [pull(7, .carried), pull(8, .closed)]), at: 7)
        #expect(task.criteria.map(\.holds) == [true, true, false])
        #expect(task.sessions == ["mac", "study", "ios"])

        let journal = task.events
        task.settle(Evidence(sessions: two, pullRequests: [pull(7, .carried)]), at: 8)
        #expect(task.events == journal, "a read that lost a session takes nothing back")
        task.settle(Evidence(sessions: two, closed: ["ios"], pullRequests: [pull(7, .carried), pull(8, .checksRunning)]), at: 9)
        #expect(task.criteria.allSatisfy { !$0.holds }, "the closed pull request was opened again")
    }

    @Test func pullRequestsOfTwoRepositoriesWithOneNumberAreTwoAndEachIsReadOnce() throws {
        var task = try task()
        let sessions = [session("mac", pull: url(7)), session("web", pull: url(7, repository: "web"))]
        let evidence = Evidence(
            sessions: sessions + [session("mac", .working)],
            pullRequests: [pull(7, .carried), pull(7, .readyToMerge, repository: "web"), pull(7, .closed, repository: "web")]
        )
        #expect(evidence.sessions == sessions && evidence.pullRequests.count == 2)
        task.settle(evidence, at: 4)
        #expect(task.pullRequests.map(\.standing) == [.carried, .open])
        #expect(task.reading(evidence, at: 4).phrase == "Ready to merge · #7")
    }

    @Test func aPersonReopensATaskAndItsAttestationsAreAskedAgain() throws {
        var task = try task()
        task.settle(mac(.carried), at: 5)
        try task.record(.attested(criterion: "tried", witness: seen), by: .user, at: 6)
        task.settle(mac(.carried), at: 6)
        try task.record(.reopened(why: "It came back"), by: .user, at: 7)
        task.settle(mac(.carried), at: 7)
        #expect(task.deliveredAt == nil)
        #expect(task.reading(mac(.carried), at: 7).phrase == attest)
        #expect(task.events.contains { $0.change == .attested(criterion: "tried", witness: seen) })

        try task.record(.dropped(why: "Wrong scope"), by: .user, at: 8)
        try task.record(.attested(criterion: "tried", witness: seen), by: .user, at: 9)
        task.settle(mac(.carried), at: 9)
        #expect(task.deliveredAt == nil, "a dropped task isn't delivered")
        try task.record(.reopened(why: "Back in scope"), by: .user, at: 10)
        #expect(!task.isDropped && task.reading(mac(.carried), at: 10).phrase == attest)
    }

    @Test func theJournalAloneTellsTheTaskAndALaterBuildsLineLeavesItAlone() throws {
        var task = try task()
        task.settle(mac(.carried), at: 5)
        try task.record(.attested(criterion: "tried", witness: seen), by: .user, at: 6)
        try task.record(.after(task: nil), by: .user, at: 6)
        task.settle(mac(.carried), at: 6)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let lines = try task.events.map { try encoder.encode($0) }
        #expect(
            String(decoding: lines[2], as: UTF8.self)
                == #"{"by":"user","change":{"criterion":{"id":"merged","means":"merged","text":"Every pull request is on main"}},"t":1}"#
        )
        var read = try lines.map { try JSONDecoder().decode(ProductTask.Event.self, from: $0) }
        #expect(ProductTask(id: "pair", events: read) == task)
        #expect(ProductTask(id: "pair", events: read + [read[2]]).criteria.count == 3, "a criterion written twice counts once")

        let later = #"{"t":7,"by":"user","change":{"criterion":{"id":"store","means":"testflight","text":"It is on TestFlight"}}}"#
        read.append(try JSONDecoder().decode(ProductTask.Event.self, from: Data(later.utf8)))
        var kept = ProductTask(id: "pair", events: read)
        #expect(kept.isNewer && kept.deliveredAt == 6)
        #expect(throws: Refusal.newer) { try kept.record(.note(text: "x"), by: .user, at: 8) }
        let more = Evidence(sessions: [session("mac", pull: url(7)), session("more", .working)], pullRequests: [pull(7, .carried)])
        kept.settle(more, at: 8)
        #expect(kept.events == read)
        #expect(kept.reading(more, at: 8).phrase == "Kept by a newer Nirux")
    }
}
