import Foundation
@testable import NiruxCore
import Testing

/// The space's facts: what an agent gets of them as it starts, what the user
/// says of them after, and what they came to.
struct KnowledgeFactsTests {
    private typealias Brick = ServedKnowledge.Brick
    private static let filters = fact("b-filters", "Les filtres de l'atelier sont des K120/30 B7.", subject: "filtres")
    private static let opening = fact("b-opening", "The workshop opens at 8 on Mondays.", subject: "workshop")
    private static let views = Brick(
        id: "b-views", sentence: "AppKit rewrites a view's backing layer at each layout.", subject: "backing layer",
        anchor: "", name: "repo", paths: ["Sources/Views/**"], proof: "PR #582"
    )

    private static func fact(_ id: String, _ sentence: String, subject: String = "", until: TimeInterval? = nil, macOS: Int? = nil) -> Brick {
        Brick(id: id, sentence: sentence, subject: subject, anchor: "space", name: "this space", paths: [], proof: "the user, 2026-12-04",
              servedUntil: until, macOS: macOS)
    }

    private struct Space {
        let base: KnowledgeHookTests.Space
        let time = Clock()

        final class Clock { var now: TimeInterval = 0 }

        init(_ facts: [Brick] = [KnowledgeFactsTests.filters, KnowledgeFactsTests.opening]) throws {
            base = try KnowledgeHookTests.Space()
            var views = KnowledgeFactsTests.views
            views = Brick(id: views.id, sentence: views.sentence, subject: views.subject, anchor: base.anchor, name: views.name,
                          paths: views.paths, proof: views.proof)
            try base.store.writeServed(ServedKnowledge(bricks: facts + [views]))
        }

        func answer(
            _ agent: KnowledgeHook.Agent, _ payload: [String: Any], howToKeep: String? = nil
        ) -> (texts: [String], uses: [String], event: String?) {
            time.now += 1
            let answer = KnowledgeHook.answer(
                agent: agent, payload: payload, store: base.store, task: "w1", now: time.now, macOS: 27, howToKeep: howToKeep
            ) { $0.hasPrefix("[Nirux") }
            let json = answer.output.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let context = json?["hookSpecificOutput"] as? [String: Any]
            let steps = (json?["injectSteps"] as? [[String: Any]] ?? []).compactMap { ($0["systemMessage"] as? [String: Any])?["systemMessage"] as? String }
            return (steps + [context?["additionalContext"] as? String].compactMap(\.self),
                    answer.uses.map { "\($0.kind.rawValue) \($0.brick)" }, context?["hookEventName"] as? String)
        }

        func claude(_ event: String, session: String = "s1", _ more: [String: Any] = [:]) -> (texts: [String], uses: [String], event: String?) {
            answer(.claude, ["hook_event_name": event, "session_id": session, "cwd": "/"].merging(more) { $1 })
        }

        func agy(_ call: Int = 0, conversation: String = "c1", said: String = "") -> (texts: [String], uses: [String], event: String?) {
            answer(.agy, ["hookEventName": "PreInvocation", "conversationId": conversation, "invocationNum": call, "lastUserInput": said])
        }
    }

    // MARK: As it starts

    @Test func claudeGetsThemOncePerConversationTheNewestFirst() throws {
        let space = try Space()
        let first = space.claude("SessionStart", ["source": "startup"])
        #expect(first.event == "SessionStart")
        #expect(first.texts == ["""
            \(KnowledgeDelivery.factsHeader)
            - [b-opening] The workshop opens at 8 on Mondays. (proof: the user, 2026-12-04)
            - [b-filters] Les filtres de l'atelier sont des K120/30 B7. (proof: the user, 2026-12-04)
            """])
        #expect(first.uses == ["got b-opening", "got b-filters"])
        #expect(space.claude("SessionStart", ["source": "resume"]).texts.isEmpty, "it holds them")
        #expect(space.claude("SessionStart", ["source": "compact"]).texts == first.texts, "it may have lost them")
        #expect(space.claude("SessionStart", session: "s2", ["source": "clear"]).texts == first.texts)
    }

    @Test func aFactKeptSinceComesAlone() throws {
        let space = try Space([Self.filters])
        _ = space.claude("SessionStart", ["source": "startup"])
        try space.base.store.writeServed(ServedKnowledge(bricks: [Self.filters, Self.opening]))
        #expect(space.claude("SessionStart", ["source": "resume"]).uses == ["got b-opening"])
        try space.base.store.writeServed(nil)
        #expect(space.claude("SessionStart", session: "s2", ["source": "startup"]).texts.isEmpty, "the space's switch is off")
    }

    /// A conversation that holds the fact before it reads which one it is.
    @Test func aFactThatChangedSaysWhatItReplaces() throws {
        let space = try Space([Self.filters])
        _ = space.agy()
        var newer = Self.fact("b-newer", "Les filtres de l'atelier sont des K140/20 B9.", subject: "filtres")
        newer.replaces = ["b-between", "b-filters"]
        try space.base.store.writeServed(ServedKnowledge(bricks: [newer]))
        #expect(space.agy(1).texts.first?.hasSuffix("B9. (proof: the user, 2026-12-04) It replaces [b-filters].") == true)
        #expect(space.agy(conversation: "c2").texts.first?.contains("replaces") == false, "one that never read it")
        var loaded = KnowledgeStore.Loaded()
        var chain: [String] = []
        for (day, value) in ["B7", "B8", "B9"].enumerated() {
            let fact = KnowledgeBrickTests.fact("The filters are K120/30 \(value).", replaces: chain.first)
            loaded.keep(fact, now: Double(day))
            chain.insert(fact.id, at: 0)
        }
        #expect(ServedKnowledge.compile(loaded, now: 5, macOS: 27).bricks.map { [$0.id] + ($0.replaces ?? []) } == [chain])
    }

    /// The user undid the change: the one before stands again.
    @Test func aFactThatIsBackSaysWhatItReplaces() throws {
        let space = try Space([Self.filters])
        func given(_ call: Int, _ sentence: String, _ id: String, replaces: [String]? = nil) throws -> String? {
            var fact = Self.fact(id, sentence, subject: "filtres")
            fact.replaces = replaces
            try space.base.store.writeServed(ServedKnowledge(bricks: [fact]))
            let answer = space.agy(call)
            #expect(answer.uses == ["got \(id)"] && space.agy(call).texts.isEmpty)
            return answer.texts.first?.components(separatedBy: ") ").last
        }
        _ = space.agy()
        #expect(try given(1, "B8", "b-8", replaces: ["b-filters"]) == "It replaces [b-filters].")
        #expect(try given(2, "B9", "b-9", replaces: ["b-8", "b-filters"]) == "It replaces [b-8].")
        #expect(try given(3, "B8", "b-8", replaces: ["b-filters"]) == "It replaces [b-9].")
        #expect(try given(4, "B7", "b-filters") == "It replaces [b-8].")
        #expect(try given(5, "B8", "b-8", replaces: ["b-filters"]) == "It replaces [b-filters].", "once more")
        #expect(try given(6, "B7", "b-filters") == "It replaces [b-8].")
        #expect(try given(7, "B10", "b-10", replaces: ["b-filters"]) == "It replaces [b-filters].", "another change")
        // One undone it never read: what it holds is two changes away.
        #expect(try given(8, "B6", "b-6", replaces: ["b-5", "b-10", "b-filters"]) == "It replaces [b-10].")
        #expect(try given(9, "B5", "b-5", replaces: ["b-10", "b-filters"]) == "It replaces [b-6].")
    }

    /// Its share of the budget used, or all of it: the one it holds no
    /// longer stands.
    @Test func aFactThatChangedReachesASessionFullOfFacts() throws {
        let many = (0..<20).map { Self.fact("b-\($0)", String(repeating: "word ", count: 50)) }
        let space = try Space([Self.filters] + many.prefix(1) + [Self.views])
        _ = space.agy()
        try space.base.store.writeServed(ServedKnowledge(bricks: [Self.filters] + many + [Self.views]))
        _ = space.agy(1)
        var newer = Self.fact("b-newer", "Les filtres de l'atelier sont des K140/20 B9.", subject: "filtres")
        newer.replaces = ["b-filters"]
        try space.base.store.writeServed(ServedKnowledge(bricks: many + [Self.views, newer]))
        let told = space.agy(2)
        #expect(told.uses == ["got b-newer"])
        #expect(told.texts.first?.contains("B9. (proof: the user, 2026-12-04) It replaces [b-filters].") == true)
        #expect(space.agy(3).texts.isEmpty)
    }

    /// Its own conversation holds none of them; its task is counted once.
    @Test func aSubagentGetsThemToo() throws {
        let space = try Space()
        let alone = space.claude("SubagentStart", session: "s0", ["agent_id": "a0"])
        #expect(alone.uses == ["got b-opening", "got b-filters"], "its session got none")
        let started = space.claude("SessionStart", ["source": "startup"])
        for agent in ["a1", "a2"] {
            let subagent = space.claude("SubagentStart", ["agent_id": agent])
            #expect(subagent.event == "SubagentStart")
            #expect(subagent.texts == started.texts)
            #expect(subagent.uses.isEmpty)
        }
        #expect(space.claude("SubagentStart", session: "s2").texts.isEmpty, "one without its id")
    }

    @Test func agyGetsThemBeforeAConversationsFirstModelCall() throws {
        let space = try Space()
        let first = space.agy()
        #expect(first.texts.count == 1 && first.texts[0].hasPrefix(KnowledgeDelivery.factsHeader))
        #expect(first.uses == ["got b-opening", "got b-filters"])
        #expect(space.agy(1).texts.isEmpty && space.agy(0).texts.isEmpty)
        // A subagent's conversation, a resumed one: with the bricks of the files it opened.
        _ = space.answer(.agy, ["hookEventName": "PostToolUse", "conversationId": "c2", "error": "",
                                "toolCall": ["name": "read_file", "args": ["Path": space.base.path("Sources/Views/Glass.swift")]]])
        let other = space.agy(conversation: "c2")
        #expect(other.texts.count == 2 && other.texts[0] == first.texts[0] && other.texts[1].contains("[b-views]"))
        #expect(other.uses == ["got b-opening", "got b-filters", "got b-views"])
    }

    /// Even where nothing is served; its record tells the hook's command.
    @Test func anAgyConversationIsToldOnceHowToKeepAFact() throws {
        let space = try Space()
        try space.base.store.writeServed(nil)
        let (user, subagent) = (UUID().uuidString.lowercased(), UUID().uuidString.lowercased())
        func told(_ conversation: String) -> [String] {
            space.answer(.agy, ["hookEventName": "PreInvocation", "conversationId": conversation, "rootConversationId": user, "invocationNum": 0,
                                "lastUserInput": "Bonjour"], howToKeep: "So").texts
        }
        #expect(told(user) == ["So"])
        #expect(told(user).isEmpty && told(subagent).isEmpty)
        let records = try FileManager.default.contentsOfDirectory(atPath: space.base.store.sessionsFolder.path)
        #expect(Set(records) == [KnowledgeSession.agyName(user), KnowledgeSession.agyName(subagent)])
        #expect(space.claude("SessionStart", ["source": "startup"]).texts.isEmpty)
        // A headless one, which the user may go on with: the hook runs again.
        let headless = UUID().uuidString.lowercased()
        #expect(space.agy(conversation: headless).texts.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: space.base.store.sessionsFolder.path).count == 2)
    }

    @Test func oneAgentsMayNoLongerGetIsNotGiven() throws {
        let space = try Space([Self.fact("b-old", "It was so.", until: 1), Self.fact("b-other", "On macOS 26.", macOS: 26), Self.filters])
        #expect(space.claude("SessionStart", ["source": "startup"]).uses == ["got b-filters"])
    }

    /// With the bricks about files after them, a session never gets more than
    /// its budget, and those have their share of it.
    @Test func theyFillWhatIsLeftOfTheBudget() {
        var random = SeededRandom(state: 7)
        for _ in 0..<300 {
            var facts = (0..<Int.random(in: 1...20, using: &random)).map { number in
                Self.fact("b-\(number)", String(repeating: "é", count: Int.random(in: 10...300, using: &random)))
            }
            var session = KnowledgeSession()
            session.delivered["b-before"] = 1
            let changed = Bool.random(using: &random) ? facts.indices.randomElement(using: &random) : nil
            if let changed { facts[changed].replaces = ["b-before"] }
            session.bytes = Int.random(in: 0...KnowledgeDelivery.budget, using: &random)
            let before = session.bytes
            let files = Bool.random(using: &random) ? [Self.views] : []
            let room = min(KnowledgeDelivery.budget - before, KnowledgeDelivery.budget - (files.isEmpty ? 0 : KnowledgeDelivery.filesShare))
            guard let (text, ids) = KnowledgeDelivery.giveFacts(of: ServedKnowledge(bricks: facts + files), to: &session, now: 5, macOS: 27) else {
                #expect(changed == nil && session.bytes == before && session.delivered.count == 1)
                continue
            }
            let first = changed.map { [facts[$0].id] } ?? []
            #expect(session.bytes == before + text.utf8.count && (text.utf8.count <= room || ids == first))
            #expect(Set(session.delivered.keys) == Set(ids + (changed == nil ? ["b-before"] : [])) && ids.count == Set(ids).count)
            let left = facts.filter { !ids.contains($0.id) }
            #expect(ids == first + facts.reversed().map(\.id).filter { ids.contains($0) && !first.contains($0) }, "then the newest first")
            #expect(text.hasSuffix(KnowledgeDelivery.leftOut(left.count)) == !left.isEmpty)
            for fact in left { #expect(text.utf8.count + fact.line.utf8.count + 3 > room, "it had room") }
        }
    }

    /// Whichever came first.
    @Test func aBrickAboutAFileStillReachesASessionFullOfFacts() throws {
        let space = try Space((0..<20).map { Self.fact("b-\($0)", String(repeating: "word ", count: 50)) })
        let read = KnowledgeHookTests.claudeRead(space.base.path("Sources/Views/Glass.swift"))
        #expect(space.claude("SessionStart", ["source": "startup"]).uses.count == 6)
        #expect(space.answer(.claude, read).uses == ["got b-views"])
        #expect(space.claude("SessionStart", ["source": "resume"]).uses.isEmpty, "their share is used")
        #expect(space.answer(.claude, read.merging(["session_id": "s2"]) { $1 }).uses == ["got b-views"])
        #expect(space.claude("SessionStart", session: "s2", ["source": "resume"]).uses.count == 6)
    }

    // MARK: What the user says of them

    @Test func aFactTheUserSaysAgainIsCounted() throws {
        let space = try Space()
        func prompt(_ text: String) -> [String] { space.claude("UserPromptSubmit", session: "s9", ["prompt": text]).uses }
        #expect(prompt("Commande les filtres : ce sont des K120/30 B7, comme toujours.") == ["repeated b-filters"])
        #expect(prompt("Bonjour.\nThe workshop OPENS at 8 on mondays!") == ["repeated b-opening"])
        for other in [
            "Quels filtres pour l'atelier ?", "La référence K120/30 B7, c'est quoi ?", "[Nirux Mission] Les filtres de l'atelier sont des K120/30 B7.",
            "Les filtres\nde l'atelier\nsont des\nK120/30\nB7", "Les filtres de l'atelier sont des K120/30 B9",
            "The workshop no longer opens at 8 on Mondays", "The workshop doesn't open at 8 on Mondays",
            "Les filtres de l'atelier ne sont pas des K120/30 B7", "AppKit rewrites a view's backing layer at each layout.",
            "No, the workshop opens at 8 on Tuesdays", "Thanks. No. The workshop opens at 8 on Tuesdays"
        ] { #expect(prompt(other).isEmpty, "\(other)") }
        // Once the agent has it too, and nothing they say takes it away.
        _ = space.claude("SessionStart", ["source": "startup"])
        func reply(_ text: String) -> [String] { space.claude("UserPromptSubmit", ["prompt": text]).uses }
        #expect(reply("Non, je te l'ai dit : les filtres de l'atelier sont des K120/30 B7.") == ["repeated b-filters"])
        for other in [
            "Non, les filtres de l'atelier sont des K120/30 B9", "No, the workshop opens at 8 on Tuesdays", "No, clean the workshop first",
            "Les filtres de l'atelier sont des K120/30 B7 : c'est une erreur", "Les filtres sont des K120/30 B7 is incorrect",
            "You're wrong, les filtres de l'atelier sont des K120/30 B7"
        ] { #expect(reply(other).isEmpty, "\(other)") }
        #expect(space.agy(said: "The workshop opens at 8 on Mondays").uses == ["got b-opening", "got b-filters", "repeated b-opening"])
        #expect(space.agy(1, said: "The workshop opens at 8 on Mondays").uses.isEmpty, "a later model call of the same turn")
        let subagent = space.answer(.agy, ["hookEventName": "PreInvocation", "conversationId": "c3", "rootConversationId": "c1", "invocationNum": 0,
                                           "lastUserInput": "Check it: the workshop opens at 8 on Mondays"])
        #expect(subagent.uses == ["got b-opening", "got b-filters"], "its agent wrote that")
    }

    /// "Never", "not" or "wrong" in the fact itself deny nothing of it.
    @Test func aFactThatForbidsIsSaidAgainInItsOwnWords() throws {
        let space = try Space([Self.fact("b-friday", "Never push to main on Fridays.", subject: "main")])
        func reply(_ text: String) -> [String] { space.claude("UserPromptSubmit", ["prompt": text]).uses }
        #expect(reply("Never push to main on Fridays!") == ["repeated b-friday"])
        #expect(reply("No, I told you: never push to main on Fridays.") == ["repeated b-friday"])
        #expect(reply("Push to main on Fridays.").isEmpty)
        #expect(reply("Never mind, not on Fridays: push to main").isEmpty)
    }

    @Test func codexSaysWhatTheUserSaidAtItsTurnsEnd() throws {
        let space = try Space()
        func turn(_ messages: [String]) -> [String] {
            space.answer(.codex, ["type": "agent-turn-complete", "thread-id": "t", "input-messages": messages]).uses
        }
        #expect(turn(["Bonjour", "Les filtres sont des K120/30 B7"]) == ["repeated b-filters"])
        #expect(turn(["Les filtres sont des K120/30 B7", "Merci"]).isEmpty, "a turn before")
        #expect(turn(["[Nirux] Les filtres sont des K120/30 B7"]).isEmpty && turn([]).isEmpty)
    }

    // MARK: What they came to

    @Test func thirtyDaysOfASpace() {
        let day: TimeInterval = 86_400
        var loaded = KnowledgeStore.Loaded()
        let facts = ["The filters are K120/30 B7.", "The workshop opens at 8.", "The van is blue."].enumerated().map { number, sentence in
            KnowledgeBrickTests.fact(sentence, subject: "\(number)")
        }
        for fact in facts { loaded.keep(fact, now: 100 * day) }
        _ = loaded.close(facts[2].id, because: "Retired by you.", now: 101 * day)
        let (kept, other, retired) = (facts[0].id, facts[1].id, facts[2].id)
        func use(_ day: Double, _ kind: KnowledgeUse.Kind, _ brick: String, _ task: String) -> KnowledgeUse {
            KnowledgeUse(time: day * 86_400, brick: brick, kind: kind, task: task, agent: "claude")
        }
        let uses = [
            use(101, .got, kept, "w0"), use(105, .got, kept, "w1"), use(106, .got, other, "w1"), use(107, .got, retired, "w2"),
            use(100.01, .repeated, kept, "w1"),
            use(103, .repeated, other, "w1"), use(105, .repeated, kept, "w1"), use(106, .repeated, kept, "w1"), use(107, .repeated, kept, "w2"),
            use(108, .repeated, other, "w1"), use(109, .corrected, kept, "w3"), use(110, .repeated, "b-unknown", "w1")
        ]
        #expect(KnowledgeTally(loaded, uses: uses, now: 110 * day, macOS: 27) == KnowledgeTally(standing: 2, tasks: 3, repeats: 3))
        #expect(KnowledgeTally(loaded, uses: uses, now: 134.5 * day, macOS: 27) == KnowledgeTally(standing: 2, tasks: 2, repeats: 3))
        #expect(KnowledgeTally(loaded, uses: uses, now: 191 * day, macOS: 27) == KnowledgeTally(standing: 0, tasks: 0, repeats: 0))
        #expect(KnowledgeTally(loaded, uses: Array(uses[4...4]), now: 110 * day, macOS: 27).repeats == 0, "as they asked to keep it")
    }

    /// "You" is the agent, to an agent.
    @Test func aProofNamesTheUserToAnAgent() {
        let proofs: [Proof] = [.typed(quote: "a", day: "2026-12-04"), .said(quote: "a", day: "2026-12-04"), .written(day: "2026-12-04"),
                               .document(name: "étiquette boîte.png", sha256: "0"), .pullRequest(12)]
        #expect(proofs.map(\.cited) == Array(repeating: "the user, 2026-12-04", count: 3) + ["a picture or PDF of theirs", "PR #12"])
    }
}
