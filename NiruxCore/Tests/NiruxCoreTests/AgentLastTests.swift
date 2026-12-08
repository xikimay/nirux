import Foundation
@testable import NiruxCore
import Testing

struct AgentLastTests {
    /// 2026-12-03 22:00 in Paris, a Thursday.
    private let now: TimeInterval = 1_796_331_600
    private let paris = TimeZone(identifier: "Europe/Paris")!

    private func line(_ last: AgentLast) -> String { last.line(now: now, timeZone: paris, locale: Locale(identifier: "en_US")) }

    @Test func itsLineSaysWhenItWokeAndWhatItFound() {
        let morning = now - 13 * 3_600
        let news = line(AgentLast(at: morning, state: .unread, words: "Both quotes are in"))
        #expect(news.hasPrefix("Last: today 9:00") && news.hasSuffix("AM · Both quotes are in"), "\(news)")
        #expect(line(AgentLast(at: morning, state: .nothingNew)).hasSuffix("AM · nothing new"))
        let silent = line(AgentLast(at: morning, state: .read))
        #expect(silent.hasPrefix("Last: today 9:00") && silent.hasSuffix("AM"), "no line came: \(silent)")
        #expect(line(AgentLast(at: now - 37 * 3_600, state: .read, words: "visa approved")).hasPrefix("Last: Wed 9:00"), "within the week")
        #expect(line(AgentLast(at: now - 10 * 86_400, state: .read, words: "visa approved")) == "Last: Nov 23 · visa approved")
    }

    @Test func aWakesNewsIsUnreadUntilItsRowIsOpened() {
        var last = AgentLast.after(nil, wokeAt: now, end: .said("Both quotes are in"))
        #expect(last == AgentLast(at: now, state: .unread, words: "Both quotes are in"))
        let (first, again) = (last.read(), last.read())
        #expect(first && !again, "news once")
        #expect(last == AgentLast(at: now, state: .read, words: "Both quotes are in"))
        var quiet = AgentLast.after(last, wokeAt: now + 60, end: .nothingNew)
        let nothing = quiet.read()
        #expect(!nothing && quiet == AgentLast(at: now + 60, state: .nothingNew), "nothing to read")
        #expect(AgentLast.after(quiet, wokeAt: now + 120, end: .unknown) == AgentLast(at: now + 120, state: .unread), "no line came: something may be new")
    }

    @Test func newsNotReadYetOutlastsAWakeThatFoundNothing() {
        let news = AgentLast(at: now, state: .unread, words: "Both quotes are in")
        #expect(AgentLast.after(news, wokeAt: now + 60, end: .nothingNew) == news)
        #expect(AgentLast.after(news, wokeAt: now + 60, end: .unknown) == news)
        #expect(AgentLast.after(news, wokeAt: now + 60, end: .said("visa approved")) == AgentLast(at: now + 60, state: .unread, words: "visa approved"))
        #expect(AgentLast.after(news, wokeAt: now - 60, end: .said("visa approved")) == news, "an answer that came after a later wake's")
        // A wake that couldn't say what it found: still unread, at the time of the last one.
        let woke = AgentLast(at: now, state: .unread)
        #expect(AgentLast.after(woke, wokeAt: now + 60, end: .nothingNew) == AgentLast(at: now + 60, state: .unread))
        #expect(AgentLast.after(woke, wokeAt: now + 60, end: .unknown) == AgentLast(at: now + 60, state: .unread))
    }

    /// state.json's words: a build that renames one loses the lines kept before it.
    @Test func itReadsBackAsItWasKept() throws {
        let kept = Data(#"{"at":1796331600,"state":"unread","words":"Both quotes are in"}"#.utf8)
        #expect(try JSONDecoder().decode(AgentLast.self, from: kept) == AgentLast(at: now, state: .unread, words: "Both quotes are in"))
        let quiet = Data(#"{"at":1796331600,"state":"nothingNew"}"#.utf8)
        #expect(try JSONDecoder().decode(AgentLast.self, from: quiet) == AgentLast(at: now, state: .nothingNew))
    }
}
