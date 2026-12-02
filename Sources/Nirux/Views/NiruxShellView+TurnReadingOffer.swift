import AppKit

// MARK: - The offer of Sonnet reading turn ends

extension NiruxShellView {
    static let turnReadingOfferText = "Sonnet can read the last message of each Claude Code turn, on your Claude "
        + "subscription: Nirux then alerts only when an agent needs you, and each task's row says where it stands."

    /// A new install's one offer, a day after its first save, while both
    /// options are still off (`PersistedSettings.offersTurnReading`). Once
    /// saved settings have no offer due, it never reads them again.
    func showTurnReadingOfferIfDue(now: Date = Date()) {
        guard turnReadingOfferCard == nil, !turnReadingOfferIsOver, turnOnTurnReading != nil,
              let settings = Persistence.load()?.settings
        else { return }
        guard settings.turnReadingOfferDue != nil else {
            turnReadingOfferIsOver = true
            return
        }
        guard settings.offersTurnReading(now: now) else { return }
        let card = WhatsNewCardView(
            shipped: [], title: "Smarter alerts", subtitle: Self.turnReadingOfferText,
            linesPerKind: 0, actions: ("No Thanks", "Turn On"), floats: true
        )
        card.onSecondary = { [weak self] in self?.answerTurnReadingOffer(turnOn: false) }
        card.onPrimary = { [weak self] in self?.answerTurnReadingOffer(turnOn: true) }
        turnReadingOfferCard = card
        addSubview(card, positioned: .above, relativeTo: nil)
        layOutFloatingCards()
        animateFloatingCard(card, appearing: true)
    }

    /// Either answer is the last: the offer never shows again. A save that
    /// fails leaves the card up.
    func answerTurnReadingOffer(turnOn: Bool) {
        guard turnReadingOfferCard != nil else { return }
        let saved = turnOn
            ? turnOnTurnReading?() == true
            : Persistence.updateSettings(liveLayout: persistedState()) { $0.turnReadingOfferDue = nil }
        guard saved else { return showToast("Could not write the settings file. Check the disk and try again.") }
        withdrawTurnReadingOffer()
    }

    /// Answered, here or in Settings: the card goes.
    func withdrawTurnReadingOffer() {
        guard let card = turnReadingOfferCard else { return }
        turnReadingOfferCard = nil
        removeFloatingCard(card)
    }
}
