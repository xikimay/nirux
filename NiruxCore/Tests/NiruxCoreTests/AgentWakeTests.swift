import Foundation
@testable import NiruxCore
import Testing

struct AgentWakeTests {
    /// 2026-12-03 22:00 in Paris.
    private let now: TimeInterval = 1_796_331_600
    private let paris = TimeZone(identifier: "Europe/Paris")!

    private func agent(
        _ terminal: AgentWake.Agent.Terminal = .claude(promptFree: true, openedOnTheWake: false), hold: AgentWake.Hold? = nil, fresh: Bool = false
    ) -> AgentWake.Agent {
        AgentWake.Agent(terminal: terminal, hold: hold, startsFresh: fresh)
    }

    private func refusal(_ at: String, _ reason: String = "renewal", in zone: TimeZone? = nil) -> AgentWake.Refusal? {
        if case .failure(let refusal) = AgentWake.noted(at: at, reason: reason, now: now, timeZone: zone ?? paris) { return refusal }
        return nil
    }

    @Test func aWakeIsReadInLocalTimeOrWithItsOffset() throws {
        let local = try AgentWake.noted(at: "2026-12-12T09:00", reason: "prescription renewal", now: now, timeZone: paris).get()
        #expect(local.at == 1_797_062_400)
        #expect(local.reason == "prescription renewal")
        for text in ["2026-12-12 09:00", "2026-12-12T09:00:00", "2026-12-12T08:00:00Z", "2026-12-12T08:00Z", "2026-12-12T10:00+02:00", " 2026-12-12T09:00 "] {
            #expect((try? AgentWake.noted(at: text, reason: "r", now: now, timeZone: paris).get().at) == local.at, "\(text)")
        }
    }

    @Test func whatItRefusesItSaysWhy() {
        #expect(refusal("2026-12-12") == .unreadableTime, "a day alone: the time is the agent's to give")
        #expect(refusal("tomorrow 9am") == .unreadableTime)
        #expect(refusal("2026-02-30T09:00") == .unreadableTime)
        #expect(refusal("2026-12-03T21:00") == .past)
        #expect(refusal("2026-12-03T22:14") == .tooSoon(earliest: now + 15 * 60))
        #expect(refusal("2026-12-03T22:15") == nil)
        #expect(refusal("2028-01-01T09:00") == .tooFar)
        #expect(refusal("2026-12-12T09:00", " \n ") == .noReason)
        #expect(refusal("2026-12-12T09:00", String(repeating: "a", count: 121)) == .longReason)
        let message = AgentWake.Refusal.tooSoon(earliest: now + 15 * 60).message(now: now, timeZone: paris)
        #expect(message == "A wake is at least 15 minutes away: Dec 3 at 22:15 or later. Nothing was noted.")
        #expect(AgentWake.Refusal.unreadableTime.message(now: now, timeZone: paris).contains("Europe/Paris"))
    }

    /// Paris, 2026: the clocks skip 02:00–03:00 on March 29 and play
    /// 02:00–03:00 twice on October 25.
    @Test func aLocalTimeTheClocksSkipIsRefusedOneTheyPlayTwiceIsItsFirst() throws {
        let earlier = now - 300 * 86_400
        func noted(_ text: String) throws -> TimeInterval {
            try AgentWake.noted(at: text, reason: "r", now: earlier, timeZone: paris).get().at
        }
        if case .failure(let refusal) = AgentWake.noted(at: "2026-03-29T02:30", reason: "r", now: earlier, timeZone: paris) {
            #expect(refusal == .skippedTime)
            #expect(refusal.message(now: earlier, timeZone: paris).hasPrefix("That time doesn't exist in Europe/Paris"))
        } else {
            Issue.record("02:30 doesn't exist on March 29")
        }
        #expect(try noted("2026-03-29T03:30") == 1_774_747_800, "the hour after is there")
        #expect(try noted("2026-10-25T02:30") == 1_792_888_200, "00:30Z, summer time's: the first")
        #expect(try noted("2026-10-25T03:30") == 1_792_895_400)
        #expect(try noted("2026-10-25T02:30:00+01:00") == 1_792_891_800, "an offset says which")
    }

    @Test func aReasonIsOneLineOfVisibleCharacters() throws {
        func reason(_ words: String) throws -> String {
            try AgentWake.noted(at: "2026-12-12T09:00", reason: words, now: now, timeZone: paris).get().reason
        }
        #expect(try reason("  renewal\nof the prescription ") == "renewal of the prescription")
        #expect(try reason("re\u{202E}new\u{200B}al\u{1B}[31m\u{7}") == "renewal[31m", "bidi, zero-width and control characters")
        #expect(refusal("2026-12-12T09:00", "\u{200B}\u{202E}") == .noReason)
        let flags = String(repeating: "🇫🇷", count: 40)
        #expect(flags.count == 40 && flags.unicodeScalars.count == 80)
        #expect(refusal("2026-12-12T09:00", flags + flags) == .longReason, "counted in scalars: 160")
        #expect(refusal("2026-12-12T09:00", String(repeating: "é", count: 120)) == nil)
    }

    @Test func itNotesTheColumnThatAsked() throws {
        let wake = try AgentWake.noted(at: "2026-12-12T09:00", reason: "r", now: now, timeZone: paris, agentUUID: "column").get()
        #expect(wake.agentUUID == "column")
    }

    @Test func itSleepsUntilItsTimeThenWritesAtAFreePromptOnly() {
        let wake = AgentWake(at: now, reason: "r")
        #expect(!wake.isDue(now: now - 1))
        #expect(wake.step(agent(), now: now - 1) == .sleep)
        #expect(wake.step(agent(), now: now) == .write(fresh: false, late: false))
        #expect(wake.step(agent(.claude(promptFree: false, openedOnTheWake: false)), now: now) == .wait, "a draft, a dialog, a question or a turn")
    }

    @Test func wakeNowGoesAtOnceButWaitsForAFreePrompt() {
        var wake = AgentWake(at: now + 86_400, reason: "r", failure: .init(at: now - 60, why: "busy"))
        wake.byUser = true
        #expect(wake.isDue(now: now))
        #expect(wake.step(agent(.claude(promptFree: false, openedOnTheWake: false)), now: now) == .wait)
        #expect(wake.step(agent(hold: .overBudget), now: now) == .write(fresh: false, late: false), "past the budget and a failure")
        #expect(wake.step(agent(.shell), now: now) == .write(fresh: true, late: false), "the user's choice, at their shell")
    }

    @Test func aMissedWakeIsWrittenLateOnce() {
        let wake = AgentWake(at: now - 4 * 60, reason: "r")
        #expect(wake.step(agent(), now: now) == .write(fresh: false, late: false))
        #expect(wake.step(agent(), now: now + 60) == .write(fresh: false, late: true))
    }

    /// The Lead's rule (`ColdLead`) says cold; a paused agent resumes its
    /// conversation unless that rule says cold, an exited terminal starts
    /// one.
    @Test func itStartsAfreshOnlyWhenItsConversationWentColdWhereItsSpaceAllows() {
        let wake = AgentWake(at: now - 3_600, reason: "r")
        #expect(wake.step(agent(fresh: true), now: now) == .write(fresh: true, late: true))
        #expect(wake.step(agent(.paused), now: now) == .resume, "Nirux relaunched: its conversation goes on")
        #expect(wake.step(agent(.paused, fresh: true), now: now) == .write(fresh: true, late: true))
        #expect(wake.step(agent(.exited), now: now) == .write(fresh: true, late: true), "nothing runs to go on")
    }

    @Test func itNeverHangsUpTheUsersShell() {
        let wake = AgentWake(at: now, reason: "r")
        #expect(wake.step(agent(.shell), now: now) == .waitForClaude)
        #expect(wake.state(now: now, hold: nil, atShell: true) == .waitsForClaude)
        #expect(wake.line(now: now, hold: nil, atShell: true, timeZone: paris, locale: Locale(identifier: "en_US"))
            == "Wake is due · Claude is closed")
        let failed = AgentWake(at: now, reason: "r", failure: .init(at: now, why: "claude isn’t installed"))
        #expect(failed.state(now: now, hold: nil, atShell: true) == .waitsForClaude, "nothing tries it again there: Wake Now does")
    }

    @Test func aStartThatAnsweredLateTookIt() {
        let wake = AgentWake(at: now - 20 * 60, reason: "renewal", failure: .init(at: now - 16 * 60, why: "Nirux couldn’t confirm claude started."))
        #expect(wake.step(agent(.claude(promptFree: true, openedOnTheWake: true)), now: now) == .spent)
        let opening = wake.prompt(now: now, timeZone: paris)
        #expect(wake.opens(["claude", "--", "Handover…\n" + opening], timeZone: paris))
        #expect(!wake.opens(["claude", "--resume", "s1"], timeZone: paris))
        var asked = wake
        asked.byUser = true
        #expect(wake.opens([asked.prompt(now: now, timeZone: paris)], timeZone: paris), "Wake Now's words too")
        #expect(wake.counted(in: [], openedWith: ["claude", "--", opening], at: now, timeZone: paris) == [now])
        #expect(wake.counted(in: [], openedWith: [asked.prompt(now: now, timeZone: paris)], at: now, timeZone: paris) == [], "the user's own")
    }

    @Test func theWeekBudgetHoldsIt() {
        let wake = AgentWake(at: now, reason: "r")
        #expect(wake.step(agent(hold: .overBudget), now: now) == .hold)
        #expect(wake.step(agent(hold: .overBudget), now: now - 1) == .sleep)
    }

    /// A local time in Paris.
    private func local(_ text: String) throws -> TimeInterval { try AgentWake.time(text, timeZone: paris).get() }

    /// `count` wakes gone by themselves, ten seconds apart from `first`.
    private func wakes(_ count: Int, from first: TimeInterval) -> [TimeInterval] {
        (0..<count).map { first + Double($0) * 10 }
    }

    /// A day's wakes, all of them, from `first`.
    private func aDaysWakes(from first: String) throws -> [TimeInterval] { wakes(AgentWake.dailyCap, from: try local(first)) }

    private func held(_ wokeAt: [TimeInterval], at time: TimeInterval, overBudget: Bool = false) -> AgentWake.Hold? {
        AgentWake.hold(overBudget: overBudget, wokeAt: wokeAt, now: time, timeZone: paris)
    }

    @Test func itsDaysLastWakeGoesTheNextIsHeld() throws {
        let allButOne = wakes(AgentWake.dailyCap - 1, from: try local("2026-12-03T08:00"))
        #expect(held(allButOne, at: now) == nil)
        let all = AgentWake(at: now, reason: "r").counted(in: allButOne, at: now, timeZone: paris)
        #expect(all == allButOne + [now])
        #expect(held(all, at: now + 900) == .dailyCap)
        let next = AgentWake(at: now + 900, reason: "r")
        #expect(next.step(agent(hold: .dailyCap), now: now + 900) == .hold)
        #expect(next.state(now: now + 900, hold: .dailyCap, atShell: false) == .held(.dailyCap))
        #expect(next.state(now: now + 900, hold: .dailyCap, atShell: true) == .waitsForClaude, "its Continue would start Claude over their shell")
        #expect(next.line(now: now + 900, hold: .dailyCap, atShell: false, timeZone: paris, locale: Locale(identifier: "en_US"))
            == "Needs you · \(AgentWake.dailyCap) wakes today")
    }

    /// Continue and Wake Now: the user's own wake goes past the day's, and
    /// leaves the count as it was.
    @Test func theUsersOwnWakeGoesPastTheDaysAndIsNotCounted() throws {
        let all = try aDaysWakes(from: "2026-12-03T08:00")
        var wake = AgentWake(at: now, reason: "r")
        wake.byUser = true
        #expect(wake.step(agent(hold: .dailyCap), now: now) == .write(fresh: false, late: false))
        #expect(wake.state(now: now, hold: .dailyCap, atShell: false) == .waking)
        #expect(wake.counted(in: all, at: now, timeZone: paris) == all)
        #expect(held(all, at: now + 900) == .dailyCap, "the next one by itself waits again")
    }

    /// A wake held late on a day goes on the next, and counts there.
    @Test func theCountStartsAgainAtLocalMidnight() throws {
        let all = try aDaysWakes(from: "2026-12-03T23:40")
        let midnight = try local("2026-12-04T00:00")
        #expect(held(all, at: midnight - 1) == .dailyCap)
        #expect(held(all, at: midnight) == nil)
        #expect(AgentWake.hold(overBudget: false, wokeAt: all, now: midnight, timeZone: TimeZone(identifier: "UTC")!) == .dailyCap, "23:00 there")
        let late = AgentWake(at: midnight - 600, reason: "r")
        #expect(late.step(agent(), now: midnight) == .write(fresh: false, late: true))
        #expect(late.counted(in: all, at: midnight, timeZone: paris) == [midnight])
    }

    /// Paris, 2026: March 29 is 23 hours long, October 25 is 25.
    @Test func aDayTheClocksChangeIsOneDay() throws {
        let long = try aDaysWakes(from: "2026-10-25T00:05")
        let itsEnd = try local("2026-10-25T23:55")
        #expect(itsEnd - long[0] > 86_400)
        #expect(held(long, at: itsEnd) == .dailyCap)
        #expect(held(long, at: try local("2026-10-26T00:00")) == nil)
        let short = try aDaysWakes(from: "2026-03-29T00:05")
        let itsNext = try local("2026-03-30T00:00")
        #expect(itsNext - short[0] < 86_400)
        #expect(held(short, at: try local("2026-03-29T23:55")) == .dailyCap)
        #expect(held(short, at: itsNext) == nil)
    }

    @Test func theWeekBudgetsLineComesBeforeTheDays() throws {
        let all = try aDaysWakes(from: "2026-12-03T08:00")
        #expect(held(all, at: now, overBudget: true) == .overBudget)
        #expect(held([], at: now, overBudget: true) == .overBudget)
        #expect(held(all, at: now) == .dailyCap, "the budget let pass")
    }

    @Test func aFailedWriteIsTriedAgainLater() {
        let wake = AgentWake(at: now - 60, reason: "r", failure: .init(at: now - 60, why: "busy"))
        #expect(!wake.isDue(now: now))
        #expect(wake.step(agent(), now: now) == .retryLater)
        #expect(wake.isDue(now: now - 60 + 15 * 60))
        #expect(wake.step(agent(), now: now - 60 + 15 * 60) == .write(fresh: false, late: true))
    }

    @Test func itsPromptSaysWhenAndWhy() {
        var wake = AgentWake(at: 1_797_062_400, reason: "prescription renewal")
        let tail = " Read your notes, then end on a question if the user is needed, or note your next wake with wake_me."
        #expect(wake.prompt(now: wake.at + 30, timeZone: paris)
            == "[Nirux] Dec 12 at 09:00. You asked to wake for: prescription renewal." + tail)
        #expect(wake.prompt(now: wake.at + 86_400, timeZone: paris)
            == "[Nirux] You asked to wake on Dec 12 at 09:00 for: prescription renewal. Nirux was closed, the Mac asleep or your wakes held then: "
                + "it is Dec 13 at 09:00 now." + tail)
        wake.byUser = true
        #expect(wake.prompt(now: now, timeZone: paris)
            == "[Nirux] The user wakes you now. You had asked to wake on Dec 12 at 09:00 for: prescription renewal." + tail)
    }

    @Test func itsRowSaysTheTimeTodayTheWeekdayThisWeekElseTheDay() {
        let locale = Locale(identifier: "en_US")
        let tonight = AgentWake(at: now + 3_600, reason: "r").when(now: now, timeZone: paris, locale: locale)
        #expect(tonight.hasPrefix("11:00") && tonight.hasSuffix("PM"), "\(tonight)")
        let tomorrow = AgentWake(at: now + 11 * 3_600, reason: "r").when(now: now, timeZone: paris, locale: locale)
        #expect(tomorrow.hasPrefix("Fri 9:00"), "\(tomorrow)")
        #expect(AgentWake(at: 1_797_062_400, reason: "r").when(now: now, timeZone: paris, locale: locale) == "Dec 12")
        let french = AgentWake(at: now + 11 * 3_600, reason: "r").when(now: now, timeZone: paris, locale: Locale(identifier: "fr_FR"))
        #expect(french.hasPrefix("ven.") && french.hasSuffix("09:00"), "\(french)")
    }

    @Test func itsLineSaysWhereItStands() {
        let wake = AgentWake(at: 1_797_062_400, reason: "prescription renewal")
        let locale = Locale(identifier: "en_US")
        #expect(wake.line(now: now, hold: .overBudget, atShell: true, timeZone: paris, locale: locale) == "Next: Dec 12 · prescription renewal")
        #expect(wake.line(now: wake.at, hold: nil, atShell: false, timeZone: paris, locale: locale) == "Wake waits · prompt busy")
        #expect(wake.line(now: wake.at, hold: .overBudget, atShell: true, timeZone: paris, locale: locale) == "Needs you · over budget")
        let failed = AgentWake(at: wake.at, reason: "r", failure: .init(at: wake.at, why: "Try again."))
        #expect(failed.line(now: wake.at, hold: .overBudget, atShell: false, timeZone: paris, locale: locale) == "Wake failed · Try again.")
        #expect(failed.state(now: wake.at - 1, hold: nil, atShell: false) == .next)
        var asked = wake
        asked.byUser = true
        #expect(asked.state(now: now, hold: .overBudget, atShell: true) == .waking, "Wake Now, days early")
    }

    @Test func itKeepsItsFailureAcrossASave() throws {
        let wake = AgentWake(at: now, reason: "r", agentUUID: "column", byUser: true, failure: .init(at: now, why: "busy"))
        #expect(try JSONDecoder().decode(AgentWake.self, from: JSONEncoder().encode(wake)) == wake)
    }
}
