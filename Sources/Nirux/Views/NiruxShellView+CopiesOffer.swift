import AppKit
import NiruxCore

// MARK: - Whether Codex and Antigravity sessions leave copies too

extension NiruxShellView {
    static func copiesOfferText(_ agents: [NiruxCloud.Agent], server: URL) -> String {
        "At each turn’s end, \(agents.names) sessions shared on \(CloudSettingsPane.name(server)) would leave a copy there, as Claude’s do: "
            + "the conversation, secrets the agent read included, and the code origin lacks. Settings › Nirux Cloud turns all copies off."
    }

    /// Asks at the first turn's end whose copy waits for the answer: the yes in use named Claude only.
    func offerCopies(on server: URL) {
        guard copiesOffer == nil, let agents = cloudJournalCenter.copies.setting(for: server)?.unasked, !agents.isEmpty else { return }
        let card = WhatsNewCardView(
            shipped: [], title: "Copies for \(agents.names) too?", subtitle: Self.copiesOfferText(agents, server: server),
            linesPerKind: 0, actions: ("Not Now", "Include Them"), floats: true
        )
        card.onSecondary = { [weak self] in self?.answerCopiesOffer(false) }
        card.onPrimary = { [weak self] in self?.answerCopiesOffer(true) }
        copiesOffer = (card, server, agents)
        addSubview(card, positioned: .above, relativeTo: nil)
        layOutFloatingCards()
        animateFloatingCard(card, appearing: true)
    }

    private func answerCopiesOffer(_ include: Bool) {
        withdrawStaleCopiesOffer()
        guard let offer = copiesOffer else { return }
        guard includeInCopies(offer.agents, include) else { return showToast("Could not write the settings file. Check the disk and try again.") }
        withdrawStaleCopiesOffer()
    }

    /// Answered in Settings, no longer asked, or about a server no longer in use: the card goes.
    func withdrawStaleCopiesOffer() {
        guard let offer = copiesOffer, cloudJournalCenter.server?.url != offer.server
            || cloudJournalCenter.copies.setting(for: offer.server)?.unasked != offer.agents else { return }
        copiesOffer = nil
        removeFloatingCard(offer.card)
    }

    /// The user's answer for `agents`, as they were named in the question; false when it couldn't be saved.
    func includeInCopies(_ agents: [NiruxCloud.Agent], _ include: Bool) -> Bool {
        let copies = cloudJournalCenter.copies
        let answers = copies.answers.merging(agents.map { ($0.rawValue, include) }) { $1 }
        guard Persistence.updateSettings(liveLayout: persistedState(), { $0.copiesAnswers = answers }) else { return false }
        copies.answers = answers
        NotificationCenter.default.post(name: .cloudCopiesAvailabilityDidChange, object: copies)
        followCloudJournalsAway(soon: true)
        return true
    }
}

extension [NiruxCloud.Agent] {
    /// "Claude, Codex and Antigravity".
    var names: String { map(\.name).formatted(.list(type: .and).locale(Locale(identifier: "en_GB"))) }
}
