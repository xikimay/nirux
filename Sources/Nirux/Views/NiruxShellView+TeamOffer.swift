import AppKit

// MARK: - The team offered at the right time

extension NiruxShellView {
    static let teamOfferOpenTasks = 7
    static let teamOfferGreenPullRequests = 3
    static let teamOfferLater: TimeInterval = 7 * 86_400

    /// Why the space calls for its team: 7 open tasks, or 3 pull requests
    /// open with their checks passed. Nil: not yet.
    static func teamOfferReason(openTasks: Int, greenPullRequests: Int) -> String? {
        if openTasks >= teamOfferOpenTasks { return "\(openTasks) open tasks" }
        if greenPullRequests >= teamOfferGreenPullRequests { return "\(greenPullRequests) pull requests with checks passed" }
        return nil
    }

    static func isGreen(_ pullRequest: PRInfo) -> Bool {
        pullRequest.state == .open && !pullRequest.isDraft && pullRequest.ciStatus == "SUCCESS"
    }

    /// "Try the team in this space?", once, for the space on screen while
    /// its team is off and it calls for one (`teamOfferReason`). Later asks
    /// again a week on; Don't Ask Again and Try the Team never.
    func offerTeamIfDue(now: Date = Date()) {
        let spaceID = activeProfileID
        withdrawStaleTeamOffer(activeSpaceID: spaceID)
        guard teamOffer == nil, spaceID != WorkspaceProfile.defaultID,
              let space = profiles.first(where: { $0.id == spaceID })
        else { return }
        let tasks = workspaces.filter { $0.profileID == spaceID && !$0.isLead && !$0.isClosing && !$0.isInactive }
        guard let reason = Self.teamOfferReason(
                  openTasks: tasks.count, greenPullRequests: tasks.filter { $0.prInfo.map(Self.isGreen) == true }.count
              ),
              !hasTeam(inSpace: spaceID),
              (PersistedSettings.effective(Persistence.load()?.settings).teamOfferAfter[spaceID] ?? 0) <= now.timeIntervalSince1970
        else { return }
        let card = WhatsNewCardView(
            shipped: [], title: "Try the team in this space?",
            subtitle: "“\(space.name)” has \(reason). A Lead can start and follow its tasks, with the Board and the "
                + "merge queue. Space Settings › Lead turns the team off again.",
            linesPerKind: 0, actions: ("Later", "Try the Team"), refusal: "Don’t Ask Again", floats: true
        )
        // A week from the answer, never before the card's own time.
        card.onSecondary = { [weak self] in self?.answerTeamOffer(askAfter: max(now, Date()).addingTimeInterval(Self.teamOfferLater)) }
        card.onRefusal = { [weak self] in self?.answerTeamOffer(askAfter: .distantFuture) }
        card.onPrimary = { [weak self] in self?.tryTheTeam() }
        teamOffer = (card, spaceID)
        addSubview(card, positioned: .above, relativeTo: nil)
        layOutFloatingCards()
        animateFloatingCard(card, appearing: true)
    }

    /// The card goes, unanswered, once its space is off screen, deleted or
    /// has its team.
    func withdrawStaleTeamOffer(activeSpaceID: String) {
        guard let offer = teamOffer,
              offer.spaceID != activeSpaceID || !profiles.contains(where: { $0.id == offer.spaceID })
                || hasTeam(inSpace: offer.spaceID)
        else { return }
        teamOffer = nil
        removeFloatingCard(offer.card)
    }

    /// Through the switch's own path; a team that couldn't be saved (the
    /// switch says why) leaves the card up.
    private func tryTheTeam() {
        withdrawStaleTeamOffer(activeSpaceID: activeProfileID)
        guard let spaceID = teamOffer?.spaceID else { return }
        setTeam(true, spaceID: spaceID)
        guard hasTeam(inSpace: spaceID) else { return }
        answerTeamOffer(askAfter: .distantFuture)
        showSpaceSettings(profileID: spaceID, tab: .lead)
    }

    /// Saved, the card goes; a save that fails leaves it up, except once the
    /// space has its team: it is never asked then.
    private func answerTeamOffer(askAfter: Date) {
        guard let offer = teamOffer else { return }
        let saved = Persistence.updateSettings(liveLayout: persistedState()) {
            $0.teamOfferAfter[offer.spaceID] = askAfter.timeIntervalSince1970
        }
        guard saved || hasTeam(inSpace: offer.spaceID) else {
            return showToast("Could not write the settings file. Check the disk and try again.")
        }
        teamOffer = nil
        removeFloatingCard(offer.card)
    }
}
