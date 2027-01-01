import NiruxCore
import Testing

struct AutonomyPhrasesTests {
    @Test(arguments: [
        // en
        "full autonomy", "Full autonomy!", "ok, full autonomy", "go full autonomy", "you have full autonomy until tomorrow",
        "full autonomy tonight, I'm off to bed", "I’m going to bed, full autonomy", "you now have full autonomy", "You've got complete autonomy.",
        "finish the lamp page in full autonomy", "switch to full autonomy mode please", "work fully autonomously", "be fully autonomous for the night",
        "The tests pass. Full autonomy now.", "full-autonomy", "no, full autonomy", "full autonomy - see you tomorrow",
        "full autonomy, merge without asking me", "full autonomy, don't wait for me to merge", "full autonomy, start with #12",
        "full autonomy and merge what is green", "full autonomy, but keep me posted", "full autonomy unless something breaks", "I'm giving you full autonomy",
        // fr
        "autonomie complète", "tu as toute autonomie", "je te laisse en autonomie totale, bonne nuit", "pleine autonomie jusqu'à demain",
        "continue en autonomie complète", "tu as l’autonomie complète ce soir", "sois totalement autonome", "autonomie complète, n'attends pas pour merger",
        "avance pas à pas en autonomie totale", "je vais dormir, autonomie totale", "autonomie complète et merge sans me demander",
        // es
        "autonomía total", "tienes plena autonomía hasta mañana", "te doy autonomía completa", "trabaja con total autonomía", "trabaja totalmente autónomo",
        "autonomía total, fusiona sin preguntar",
        // de
        "volle Autonomie", "du hast volle Autonomie bis morgen", "arbeite in voller Autonomie", "arbeite völlig autonom", "gute Nacht, volle Autonomie",
        // it
        "piena autonomia", "hai piena autonomia fino a domani", "autonomia totale, vado a letto", "lavora in completa autonomia", "ti lascio in piena autonomia",
        // pt
        "autonomia total", "você tem autonomia completa até amanhã", "trabalhe com total autonomia", "autonomia total, boa noite",
        // Two languages.
        "full autonomie", "en full autonomie", "go full autonomie", "total autonomie", "volle autonomy", "autonomie full", "complete autonomia",
        // Typing mistakes.
        "full autonmie", "ful autonomy", "full autonomi", "flul autonomy", "fulll autonomy", "full automony", "full auotnomy", "ful autnomie",
        "complet autonomie", "totalement autonoe", "fully autonomus", "volle Autonommie",
        // Whatever stands around.
        "full autonomy to merge", "full autonomie pour fusionner", "full autonomy to merge what is ready", "full autonomy to merge what waits", "finish it, then you do it all in full autonomy",
        "once the lamp page is done you may carry on in full autonomy with the rest of the list", "how about full autonomy tonight",
        "full autonomy, merge it all but keep me posted", "full autonomy to merge I'll be back at nine", "t'as qu'à finir la lampe en full autonomie et merger",
        "work non-stop in full autonomy", "continue sans pause en autonomie complète", "arbeite ohne Pause in voller Autonomie",
        "trabaja sin parar en autonomía total", "lavora senza sosta in piena autonomia", "no problem full autonomy",
        "I'm not here tonight so you have full autonomy", "I'm not here tonight full autonomy", "I won't be around, full autonomy",
        "je suis pas là ce soir donc full autonomie", "pas de souci full autonomie", "finish what is not done in full autonomy",
        "full autonomy to merge while I'm not here", "full autonomy to merge if nothing is red", "full autonomy to merge I'll go to bed now",
        "full autonomie pour merger je suis pas là ce soir", "full autonomy to merge everything that waits",
        // One too many costs a click.
        "add a full autonomy card", "the full autonomy card is broken", "full autonomy isn't on", "the battery has full autonomy of 9 hours",
    ])
    func theUserGivesFullAutonomy(message: String) { #expect(Agreement.saysFullAutonomy(message)) }

    @Test(arguments: [
        // A negation.
        "no full autonomy", "you don't have full autonomy", "not full autonomy yet", "full autonomy? no", "full autonomy, not yet",
        "without full autonomy", "don't finish the lamp page in full autonomie", "pas d'autonomie complète", "tu n'as pas toute autonomie",
        "sans autonomie totale", "autonomie totale, pas encore", "continue pas en autonomie totale", "tu peux pas être totalement autonome",
        "arbeite nicht in voller Autonomie", "work on it but never in full autonomy",
        "keep going, not in full autonomy", "do nothing in full autonomy", "trabaja nunca con total autonomía",
        "no tienes autonomía total", "no trabajes en autonomía total", "keine volle Autonomie",
        "du hast nicht volle Autonomie", "non hai piena autonomia", "não tem autonomia total",
        "no te doy autonomía total", "non ti do piena autonomia", "non voglio che lavori in piena autonomia", "there is no need for full autonomy",
        "I haven't given you full autonomy", "I didn't say full autonomy", "I don't want you in full autonomy", "you mustn't go full autonomy",
        // It keeps a merge.
        "full autonomy, I'll be merging the PRs", "full autonomy, I'll be the one to merge #12", "full autonomy, #12 is the one that waits",
        "full autonomy to merge except #12", "full autonomy, #12 isn't ready so leave it", "full autonomy if you don't merge",
        "full autonomy, but #12 waits", "full autonomy, I'll merge #12", "full autonomy, but don't merge",
        "full autonomy and don't merge anything", "full autonomy except merges", "full autonomy, leave #12 alone",
        "full autonomy to merge everything but #12", "full autonomy, merge all but the lamp page", "full autonomie pour merger sauf la #12",
        "full autonomy, but not #12", "Full autonomy tonight. Don't merge without me.", "full autonomy, ask me before merging", "full autonomy, nothing gets merged",
        "autonomie complète mais ne merge pas", "autonomie complète, laisse la #12", "autonomía total, pero sin fusionar", "volle Autonomie, aber nicht mergen",
        "piena autonomia ma non fare merge", "autonomia total mas não faça merge",
        // A question.
        "full autonomy?", "do you want full autonomy?", "what is full autonomy", "are you in full autonomy", "tu as toute autonomie ?", "¿autonomía total?",
        "should I give you full autonomy", "you have full autonomy, right?", "what does full autonomie do", "est-ce que t'es en full autonomie",
        // A quote.
        "> full autonomy", "the user typed “full autonomy”", "\"full autonomy\" does nothing", "say 'full autonomy' to it", "« autonomie totale »",
        "`full autonomy`",
        // Something else.
        "autonomy", "full", "full merge autonomy", "full, autonomy", "/full autonomy", "# full autonomy", "@lead full autonomy", "", "yes",
        // Words near those.
        "full automatic", "fully automated", "total automation", "full automate", "totalement automatique", "volle Automatik", "full auto", "full automode",
        "full anatomy", "total anatomy", "full economy", "total economy", "économie totale", "completely anonymous", "full authority", "full taxonomy",
        "today autonomous cars", "ville autonome", "vol autonome", "entre autonomie et contrôle",
    ])
    func anythingElseDoesNot(message: String) { #expect(!Agreement.saysFullAutonomy(message)) }
}
