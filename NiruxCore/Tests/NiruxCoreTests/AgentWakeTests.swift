import Foundation
@testable import NiruxCore
import Testing

struct AgentWakeTests {
    /// 2026-12-03 22:00 in Paris.
    private let now: TimeInterval = 1_796_331_600
    private let paris = TimeZone(identifier: "Europe/Paris")!

    private func agent(
        free: Bool = true, launch: Bool = false, resting: TimeInterval? = 60, overBudget: Bool = false, fresh: Bool = true
    ) -> AgentWake.Agent {
        AgentWake.Agent(
            promptFree: free, needsLaunch: launch, restingSince: resting.map { now - $0 }, overBudget: overBudget, startsFreshWhenCold: fresh
        )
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
        func refusal(_ at: String, _ reason: String = "renewal") -> AgentWake.Refusal? {
            if case .failure(let refusal) = AgentWake.noted(at: at, reason: reason, now: now, timeZone: paris) { return refusal }
            return nil
        }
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

    @Test func aReasonIsOneLine() throws {
        let wake = try AgentWake.noted(at: "2026-12-12T09:00", reason: "  renewal\nof the prescription ", now: now, timeZone: paris).get()
        #expect(wake.reason == "renewal of the prescription")
    }

    @Test func itSleepsUntilItsTimeThenWritesAtAFreePromptOnly() {
        let wake = AgentWake(at: now, reason: "r")
        #expect(wake.step(agent(), now: now - 1) == .sleep)
        #expect(wake.step(agent(), now: now) == .write(fresh: false, late: false))
        #expect(wake.step(agent(free: false), now: now) == .wait, "a draft, a dialog or a turn")
        #expect(wake.step(agent(free: false), now: now - 1, byUser: true) == .wait, "Wake Now waits for the prompt too")
        #expect(wake.step(agent(), now: now - 3_600, byUser: true) == .write(fresh: false, late: false))
    }

    @Test func aMissedWakeIsWrittenLateOnce() {
        let wake = AgentWake(at: now - 4 * 60, reason: "r")
        #expect(wake.step(agent(), now: now) == .write(fresh: false, late: false))
        #expect(wake.step(agent(), now: now + 60) == .write(fresh: false, late: true))
        #expect(wake.step(agent(launch: true), now: now + 86_400) == .write(fresh: true, late: true), "Nirux was closed: a new conversation")
    }

    @Test func aColdAgentStartsAfreshWhereItsSpaceAllows() {
        let wake = AgentWake(at: now, reason: "r")
        #expect(wake.step(agent(resting: 3_599), now: now) == .write(fresh: false, late: false))
        #expect(wake.step(agent(resting: 3_600), now: now) == .write(fresh: true, late: false))
        #expect(wake.step(agent(resting: nil), now: now) == .write(fresh: true, late: false), "a rest Nirux didn't see counts as cold")
        #expect(wake.step(agent(resting: 7_200, fresh: false), now: now) == .write(fresh: false, late: false))
        #expect(wake.step(agent(launch: true, fresh: false), now: now) == .write(fresh: true, late: false), "nothing to type into")
    }

    @Test func theWeekBudgetHoldsItButWakeNowGoes() {
        let wake = AgentWake(at: now, reason: "r")
        #expect(wake.step(agent(overBudget: true), now: now) == .hold)
        #expect(wake.step(agent(overBudget: true), now: now - 1) == .sleep)
        #expect(wake.step(agent(overBudget: true), now: now, byUser: true) == .write(fresh: false, late: false))
    }

    @Test func aFailedWriteIsTriedAgainLater() {
        let wake = AgentWake(at: now - 60, reason: "r", failure: .init(at: now - 60, why: "busy"))
        #expect(wake.step(agent(), now: now) == .retryLater)
        #expect(wake.step(agent(), now: now - 60 + 15 * 60) == .write(fresh: false, late: true))
        #expect(wake.step(agent(), now: now, byUser: true) == .write(fresh: false, late: false))
    }

    @Test func itsPromptSaysWhenAndWhy() {
        let wake = AgentWake(at: 1_797_062_400, reason: "prescription renewal")
        let tail = " Read your notes, then end on a question if the user is needed, or note your next wake with wake_me."
        #expect(wake.prompt(now: wake.at + 30, byUser: false, timeZone: paris)
            == "[Nirux] Dec 12 at 09:00. You asked to wake for: prescription renewal." + tail)
        #expect(wake.prompt(now: wake.at + 86_400, byUser: false, timeZone: paris)
            == "[Nirux] You asked to wake on Dec 12 at 09:00 for: prescription renewal. Nirux was closed or the Mac asleep then: "
                + "it is Dec 13 at 09:00 now." + tail)
        #expect(wake.prompt(now: now, byUser: true, timeZone: paris)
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
        #expect(wake.line(now: now, overBudget: true, timeZone: paris, locale: locale) == "Next: Dec 12 · prescription renewal")
        #expect(wake.line(now: wake.at, overBudget: false, timeZone: paris, locale: locale) == "Waking · waits for a free prompt")
        #expect(wake.line(now: wake.at, overBudget: true, timeZone: paris, locale: locale) == "Wake held · past its week budget")
        let failed = AgentWake(at: wake.at, reason: "r", failure: .init(at: wake.at, why: "Try again."))
        #expect(failed.line(now: wake.at, overBudget: true, timeZone: paris, locale: locale) == "Wake failed · Try again.")
        #expect(failed.state(now: wake.at - 1, overBudget: false) == .next)
    }

    @Test func itKeepsItsFailureAcrossASave() throws {
        let wake = AgentWake(at: now, reason: "r", failure: .init(at: now, why: "busy"))
        #expect(try JSONDecoder().decode(AgentWake.self, from: JSONEncoder().encode(wake)) == wake)
    }
}
