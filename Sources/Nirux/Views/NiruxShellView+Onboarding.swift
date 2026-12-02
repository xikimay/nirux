import AppKit
import NiruxCore

// MARK: - Getting Started checklist

extension NiruxShellView {
    /// Decides whether the checklist shows this launch, from the state on
    /// disk before anything saved. A fresh install also gets the sidebar
    /// open, where the checklist lives, and the first-run screen.
    func decideOnboardingChecklist(persisted: PersistedState?, hasUnreadableState: Bool) {
        firstRunHelloDue = persisted == nil && !hasUnreadableState
        onboardingState = OnboardingChecklist.launchState(
            persisted: persisted, hasUnreadableState: hasUnreadableState
        )
        guard OnboardingChecklist.shouldExpandSidebarAtLaunch(
            persisted: persisted, hasUnreadableState: hasUnreadableState
        ) else { return }
        // The checklist lives in the sidebar: shown, even in a narrow
        // window, until the window gets wide and narrow again.
        sidebarFold.choose(true)
        sidebar.isExpanded = true
        relayout(animated: false)
    }

    // MARK: - The first-run screen

    /// On a fresh install, once the window is up: the first-run screen over
    /// it, scanning what this Mac already has. Continue leaves the app as a
    /// first launch had it, Getting Started open.
    func showFirstRunHelloIfDue() {
        guard firstRunHelloDue else { return }
        firstRunHelloDue = false
        let hello = FirstRunHelloView(moves: { [weak self] in self?.interfaceMoves ?? false }, afterCommit: sideEffects.afterCommit)
        hello.frame = bounds
        hello.autoresizingMask = [.width, .height]
        hello.onContinue = { [weak self] in self?.dismissFirstRunHello() }
        addSubview(hello, positioned: .above, relativeTo: nil)
        firstRunHello = hello
        hello.arrive()
        sideEffects.firstRunScan(sideEffects.homeDirectory()) { [weak hello] in hello?.show($0) }
    }

    func dismissFirstRunHello() {
        guard let hello = firstRunHello else { return }
        firstRunHello = nil
        guard interfaceMoves, let layer = hello.layer else { return hello.removeFromSuperview() }
        hello.alphaValue = 0
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = FirstRunHelloView.fadeOut
        fade.timingFunction = CAMediaTimingFunction(name: .easeIn)
        layer.add(fade, forKey: "leave")
        sideEffects.afterCommit(FirstRunHelloView.fadeOut) { [weak hello] in hello?.removeFromSuperview() }
    }

    private var interfaceMoves: Bool { animatesInterface && !sideEffects.reducesMotion() }

    /// Every step as it is on disk now.
    func currentOnboardingChecklist() -> OnboardingChecklist {
        let home = sideEffects.homeDirectory()
        var hooks = AgentHookInstaller.status(home: URL(fileURLWithPath: home))
        hooks.waitsForFirstAgent = permissionsOnDemand?.hooksWait == true
        return OnboardingChecklist(
            agents: AgentCLILocator.locate(home: home),
            skills: AgentSkillsInstaller.status(of: Self.agentSkills, home: home),
            hooks: hooks
        )
    }

    /// Re-reads every step and shows the card while the checklist is
    /// pending, or hides it.
    func refreshOnboardingChecklist() {
        sidebar.onboardingChecklist = onboardingState == .pending ? currentOnboardingChecklist() : nil
    }

    func handleOnboardingAction(_ action: OnboardingChecklistAction) {
        switch action {
        case .installSkills:
            installAgentSkills(confirmsSuccess: false)
        case .checkAgain:
            refreshOnboardingChecklist()
        case .close:
            guard onboardingState == .pending else { return }
            onboardingState = currentOnboardingChecklist().closedState
            refreshOnboardingChecklist()
            saveState()
        }
    }

    /// Palette action: brings a closed checklist back, and shows it to users
    /// who were set up before it existed.
    func showOnboardingChecklist() {
        onboardingState = .pending
        saveState()
        refreshOnboardingChecklist()
        if !isSidebarExpanded { toggleSidebar() }
        sidebar.revealOnboardingCard()
    }
}

extension FirstRunScan {
    /// This Mac's scan: the agent CLIs where a Nirux terminal finds them,
    /// the agent processes running anywhere.
    nonisolated static func onThisMac(home: String) -> FirstRunScan {
        let found = AgentCLILocator.locate(home: home)
        let paths: [(Agent, String?)] = [(.claude, found.claudePath), (.codex, found.codexPath), (.agy, found.agyPath), (.grok, found.grokPath)]
        return reading(
            home: home, now: Date(), files: .default, installedAgents: paths.compactMap { $0.1 == nil ? nil : $0.0 },
            runningAgents: ProcessSnapshot().count(named: Set(Agent.allCases.map(\.rawValue)))
        )
    }
}
