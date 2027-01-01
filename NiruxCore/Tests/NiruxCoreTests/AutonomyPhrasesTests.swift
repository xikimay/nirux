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
    ])
    func theUserGivesFullAutonomy(message: String) { #expect(Agreement.saysFullAutonomy(message)) }

    @Test(arguments: [
        // A negation.
        "no full autonomy", "you don't have full autonomy", "not full autonomy yet", "full autonomy? no", "full autonomy, not yet", "full autonomy isn't on",
        "without full autonomy", "pas d'autonomie complète", "tu n'as pas toute autonomie", "sans autonomie totale", "autonomie totale, pas encore",
        "continue pas en autonomie totale", "tu peux pas être totalement autonome", "arbeite nicht in voller Autonomie", "work on it but never in full autonomy",
        "keep going, not in full autonomy", "do nothing in full autonomy", "trabaja nunca con total autonomía",
        "no tienes autonomía total", "keine volle Autonomie", "du hast nicht volle Autonomie", "non hai piena autonomia", "não tem autonomia total",
        // It keeps a merge.
        "full autonomy, but don't merge", "full autonomy and don't merge anything", "full autonomy except merges", "full autonomy, leave #12 alone",
        "full autonomy, but not #12", "Full autonomy tonight. Don't merge without me.", "full autonomy, ask me before merging", "full autonomy, nothing gets merged",
        "autonomie complète mais ne merge pas", "autonomie complète, laisse la #12", "autonomía total, pero sin fusionar", "volle Autonomie, aber nicht mergen",
        "piena autonomia ma non fare merge", "autonomia total mas não faça merge",
        // A question.
        "full autonomy?", "do you want full autonomy?", "what is full autonomy", "are you in full autonomy", "tu as toute autonomie ?", "¿autonomía total?",
        "should I give you full autonomy", "you have full autonomy, right?",
        // A quote.
        "> full autonomy", "the user typed “full autonomy”", "\"full autonomy\" does nothing", "say 'full autonomy' to it", "« autonomie totale »",
        "`full autonomy`",
        // Something else.
        "add a full autonomy card", "the full autonomy card is broken", "full autonomy is a bad name", "autonomy", "the battery has full autonomy of 9 hours",
        "l'autonomie complète du vélo est de 80 km", "/full autonomy", "# full autonomy", "@lead full autonomy", "", "yes",
    ])
    func anythingElseDoesNot(message: String) { #expect(!Agreement.saysFullAutonomy(message)) }
}
