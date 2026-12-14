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

    func session(
        _ id: String, _ state: Evidence.Session.State = .idle, since: TimeInterval = 2, pullRequest: Int? = nil, reported: Bool = false
    ) -> Evidence.Session {
        Evidence.Session(workspaceID: id, title: id, state: state, since: since, pullRequest: pullRequest, hasReported: reported)
    }

    func pull(_ number: Int, _ state: Evidence.PullRequest.State, since: TimeInterval = 3) -> Evidence.PullRequest {
        Evidence.PullRequest(number: number, url: "https://github.com/o/r/pull/\(number)", state: state, since: since)
    }

    /// One session, idle, its pull request #7 merged at 4 and carried by a nightly.
    var carried: Evidence {
        Evidence(sessions: [session("mac", pullRequest: 7)], pullRequests: [pull(7, .over(.merged(at: 4)))], carried: [7])
    }

    @Test func mergedIsNotDeliveredUntilANightlyCarriesItAndAPersonAttests() throws {
        var task = try task()
        #expect(task.reading(Evidence(), at: 2).phrase == "Ready · not started")
        var evidence = Evidence(sessions: [session("mac", .working)])
        #expect(task.reading(evidence, at: 2).phrase == "Working · mac")
        evidence = Evidence(sessions: [session("mac", pullRequest: 7)], pullRequests: [pull(7, .checksRunning)])
        var reading = task.reading(evidence, at: 3)
        #expect(reading.state == .waiting && reading.phrase == "Checks running · #7" && reading.station == .build)

        evidence.pullRequests = [pull(7, .over(.merged(at: 4)))]
        task.settle(evidence, at: 4)
        reading = task.reading(evidence, at: 4)
        #expect(reading.state == .waiting && reading.phrase == "Waiting for the nightly" && reading.since == 4 && reading.station == .proof)
        evidence.carried = [7]
        task.settle(evidence, at: 5)
        reading = task.reading(evidence, at: 5)
        #expect(reading.state == .yours && reading.phrase == attest)
        #expect(task.deliveredAt == nil)

        #expect(throws: Refusal.notAllowed(.delivered)) { try task.record(.delivered, by: .nirux, at: 5) }
        #expect(throws: Refusal.notAllowed(.fact(criterion: "nightly", holds: true))) {
            try task.record(.fact(criterion: "nightly", holds: true), by: .user, at: 5)
        }
        try task.record(.attested(criterion: "tried", witness: seen), by: .user, at: 6)
        task.settle(evidence, at: 6)
        let journal = task.events
        evidence.pullRequests = [pull(7, .over(.merged(at: 9)))]
        task.settle(evidence, at: 9)
        #expect(task.events == journal, "settling again records nothing, and a merge keeps its first time")
        reading = task.reading(evidence, at: 9)
        #expect(reading.state == .delivered && reading.phrase == "Delivered" && reading.since == 6 && reading.station == .proof)
    }

    @Test func aRefutedProofFailsTheTaskUntilAFixIsCarriedAndTriedAgain() throws {
        var task = try task()
        var evidence = carried
        task.settle(evidence, at: 5)
        let broken = ProductTask.Witness(build: "Nightly 2026-12-16", device: "iPhone 16 Pro", note: "The second Mac replaces the first")
        try task.record(.refuted(criterion: "tried", witness: broken), by: .user, at: 6)
        var reading = task.reading(evidence, at: 6)
        #expect(reading.state == .failed && reading.phrase == "Doesn’t work · The second Mac replaces the first" && reading.since == 6)

        evidence.sessions.append(session("fix", .working, since: 7))
        #expect(task.reading(evidence, at: 7).phrase == "Working · fix")
        evidence.sessions[1] = session("fix", pullRequest: 9)
        evidence.pullRequests.append(pull(9, .over(.merged(at: 8))))
        task.settle(evidence, at: 8)
        #expect(task.reading(evidence, at: 8).state == .failed, "merged, not yet in a nightly: still what the user saw")
        evidence.carried = [7, 9]
        task.settle(evidence, at: 9)
        reading = task.reading(evidence, at: 9)
        #expect(reading.state == .yours && reading.phrase == attest && reading.since == 8)

        try task.record(.attested(criterion: "tried", witness: seen), by: .user, at: 10)
        task.settle(evidence, at: 10)
        #expect(task.deliveredAt == 10)
        #expect(task.events.contains { $0.change == .refuted(criterion: "tried", witness: broken) })
    }

    @Test func anAttestationOlderThanTheCodeANightlyCarriesIsAskedAgain() throws {
        var task = try task()
        var evidence = Evidence(sessions: [session("mac", pullRequest: 7), session("ios", .working)], pullRequests: [pull(7, .over(.merged(at: 4)))])
        task.settle(evidence, at: 4)
        try task.record(.attested(criterion: "tried", witness: seen), by: .user, at: 5)
        evidence.sessions[1] = session("ios", pullRequest: 8)
        evidence.pullRequests.append(pull(8, .over(.merged(at: 6))))
        evidence.carried = [7, 8]
        task.settle(evidence, at: 7)
        #expect(task.deliveredAt == nil)
        #expect(task.reading(evidence, at: 7).phrase == attest)
    }

    @Test func newWorkOnADeliveredTaskTakesTheDeliveryBack() throws {
        var task = try task()
        var evidence = carried
        task.settle(evidence, at: 5)
        try task.record(.attested(criterion: "tried", witness: seen), by: .user, at: 6)
        task.settle(evidence, at: 6)
        #expect(task.deliveredAt == 6)
        evidence.sessions.append(session("more", .working, since: 8))
        task.settle(evidence, at: 8)
        #expect(task.deliveredAt == nil)
        #expect(task.reading(evidence, at: 8).state == .working)
    }

    @Test func onlyThePersonTakesAttestsReopensOrDropsAndARefusalChangesNothing() throws {
        var task = try ProductTask(id: "widget", by: .lead, at: 1)
        try task.record(.brief(text: "Waiting tasks on the home screen."), by: .lead, at: 1)
        try task.record(.criterion(id: "tried", text: "It shows on a real iPhone", means: .attestation), by: .lead, at: 1)
        #expect(task.reading(Evidence(source: "Linear"), at: 2).phrase == "Yours · a brief from Linear to take")
        #expect(task.reading(Evidence(), at: 2).phrase == "Yours · a brief from the Lead to take")
        task.settle(Evidence(sessions: [session("mac")]), at: 2)
        let before = task
        let changes: [ProductTask.Change] = [
            .taken, .attested(criterion: "tried", witness: seen), .refuted(criterion: "tried", witness: seen),
            .reopened(why: "x"), .dropped(why: "x"), .after(task: "other")
        ]
        for author in [ProductTask.Author.lead, .agent, .nirux, .parentTask] {
            for change in changes {
                #expect(throws: Refusal.notAllowed(change)) { try task.record(change, by: author, at: 3) }
            }
        }
        for change in [ProductTask.Change.created, .brief(text: "x"), .criterion(id: "c", text: "x", means: .merged)] {
            #expect(throws: Refusal.notAllowed(change)) { try task.record(change, by: .agent, at: 3) }
        }
        #expect(throws: Refusal.notAllowed(.note(text: "x", workspaceID: nil))) { try task.record(.note(text: "x", workspaceID: nil), by: .agent, at: 3) }
        #expect(throws: Refusal.notASession("other")) { try task.record(.note(text: "x", workspaceID: "other"), by: .agent, at: 3) }
        #expect(throws: Refusal.notAllowed(.note(text: "x", workspaceID: "mac"))) {
            try task.record(.note(text: "x", workspaceID: "mac"), by: .lead, at: 3)
        }
        #expect(task == before)

        try task.record(.note(text: "The list reads /pairings", workspaceID: "mac"), by: .agent, at: 3)
        try task.record(.taken, by: .user, at: 4)
        #expect(task.isTaken)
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
        #expect(task == before)
        var none = ProductTask(id: "none")
        #expect(throws: Refusal.noTask("none")) { try none.record(.brief(text: "x"), by: .user, at: 2) }
        none.settle(carried, at: 2)
        #expect(none.events.isEmpty)
    }

    @Test func aBriefWithoutCriteriaStartsASessionAndIsNeverDelivered() throws {
        var task = try ProductTask(id: "bare", by: .user, at: 1)
        #expect(task.reading(Evidence(), at: 1).phrase == "Yours · write the brief")
        try task.record(.brief(text: "A brief, no criterion."), by: .user, at: 1)
        #expect(task.reading(Evidence(sessions: [session("try", .working)]), at: 2).state == .working)
        task.settle(carried, at: 5)
        let reading = task.reading(carried, at: 5)
        #expect(task.deliveredAt == nil)
        #expect(reading.state == .yours && reading.phrase == "Yours · say what proves it" && reading.station == .brief)
    }

    @Test func whatStopsAnAgentReadsFirstThenWhatFailedThenTheWork() throws {
        let task = try task()
        var evidence = Evidence(
            sessions: [
                session("ios", .working, since: 5), session("mac", .working, since: 4),
                session("web", .failed("Build failed"), since: 6), session("cli", .needsUser(question: "Five Macs at most?"), since: 7)
            ],
            pullRequests: [pull(7, .readyToMerge), pull(8, .checksFailed("test"), since: 8), pull(9, .conflicts, since: 9)]
        )
        var reading = task.reading(evidence, at: 9)
        #expect(reading.state == .needsUser && reading.phrase == "Needs you · “Five Macs at most?”" && reading.since == 7)
        evidence.sessions.removeLast()
        reading = task.reading(evidence, at: 9)
        #expect(reading.state == .failed && reading.phrase == "Build failed" && reading.since == 6)
        evidence.sessions.removeLast()
        reading = task.reading(evidence, at: 9)
        #expect(reading.state == .failed && reading.phrase == "Checks failed: test · #8" && reading.since == 8)
        evidence.pullRequests.remove(at: 1)
        #expect(task.reading(evidence, at: 9).phrase == "Conflicts with main · #9")
        evidence.pullRequests.removeLast()
        reading = task.reading(evidence, at: 9)
        #expect(reading.state == .working && reading.phrase == "Working · 2 sessions" && reading.since == 4)
        evidence.sessions = [session("mac", pullRequest: 7)]
        #expect(task.reading(evidence, at: 9).phrase == "Ready to merge · #7")
        evidence.pullRequests = [pull(7, .inMergeTrain)]
        #expect(task.reading(evidence, at: 9).phrase == "In the merge train · #7")
    }

    @Test func aTaskNobodyWorksOnSaysWhatItWaitsFor() throws {
        var task = try task()
        #expect(task.reading(Evidence(planned: ["List the Macs"], awaited: "Accounts"), at: 2).phrase == "After “Accounts”")
        let planned = task.reading(Evidence(planned: ["List the Macs"]), at: 2)
        #expect(planned.state == .yours && planned.phrase == "Yours · start “List the Macs”")
        task.settle(Evidence(sessions: [session("mac")]), at: 3)
        let idle = task.reading(Evidence(sessions: [session("mac")]), at: 9)
        #expect(idle.state == .unattended && idle.phrase == "No one on it" && idle.since == 3)
    }

    @Test func aClosedSessionIsOverAndAClosedPullRequestCountsNoMore() throws {
        var task = try task()
        var evidence = Evidence(
            sessions: [session("mac", pullRequest: 7), session("study", reported: true), session("ios", pullRequest: 8)],
            pullRequests: [pull(7, .over(.merged(at: 4))), pull(8, .readyToMerge)], carried: [7]
        )
        task.settle(evidence, at: 4)
        #expect(task.criteria.allSatisfy { !$0.holds })
        evidence.sessions.removeLast()
        task.settle(evidence, at: 5)
        #expect(task.criteria.allSatisfy { !$0.holds }, "its session closed, its pull request still open")
        evidence.pullRequests[1] = pull(8, .over(.closed))
        task.settle(evidence, at: 6)
        #expect(task.criteria.map(\.holds) == [true, true, false])
        #expect(task.sessions == ["mac", "study", "ios"])
    }

    @Test func aPersonReopensADeliveredOrDroppedTaskAndItsAttestationsAreAskedAgain() throws {
        var task = try task()
        task.settle(carried, at: 5)
        try task.record(.attested(criterion: "tried", witness: seen), by: .user, at: 6)
        task.settle(carried, at: 6)
        try task.record(.reopened(why: "It came back"), by: .user, at: 7)
        task.settle(carried, at: 7)
        #expect(task.deliveredAt == nil)
        #expect(task.reading(carried, at: 7).phrase == attest)
        #expect(task.events.contains { $0.change == .attested(criterion: "tried", witness: seen) })

        try task.record(.dropped(why: "Wrong scope"), by: .user, at: 8)
        try task.record(.attested(criterion: "tried", witness: seen), by: .user, at: 9)
        task.settle(carried, at: 9)
        #expect(task.deliveredAt == nil, "a dropped task isn't delivered")
        try task.record(.reopened(why: "Back in scope"), by: .user, at: 10)
        #expect(!task.isDropped && task.reading(carried, at: 10).phrase == attest)
    }

    @Test func theJournalAloneTellsTheTaskAndKeepsAMeansALaterBuildAdds() throws {
        var task = try task()
        try task.record(.criterion(id: "store", text: "It is on TestFlight", means: .init(rawValue: "testflight")), by: .user, at: 1)
        try task.record(.after(task: "accounts"), by: .user, at: 1)
        task.settle(carried, at: 5)
        try task.record(.attested(criterion: "tried", witness: seen), by: .user, at: 6)
        task.settle(carried, at: 6)
        #expect(task.deliveredAt == nil, "a means this build can't read never holds")

        let lines = try task.events.map { try JSONEncoder().encode($0) }
        let read = try lines.map { try JSONDecoder().decode(ProductTask.Event.self, from: $0) }
        #expect(ProductTask(id: "pair", events: read) == task)
        #expect(String(decoding: lines[1], as: UTF8.self).contains(#""t":1"#))
    }
}
