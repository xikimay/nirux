import AppKit

// MARK: - Claude usage limits

extension NiruxApp {
    static func currentShowClaudeUsageLimits() -> Bool {
        Persistence.load()?.settings?.showClaudeUsageLimits == true
    }

    /// What the launch install applies: the saved option, or nil (leave the
    /// status line as it is) when there is no saved state to read, say a
    /// state file that can't be decoded.
    static func savedClaudeStatusLineOption() -> Bool? {
        Persistence.load()?.settings?.showClaudeUsageLimits
    }

    /// First of the trailing accessories, before the keep-awake cup: they
    /// line up from the window's edge in the order they're added, so the cup
    /// comes and goes on the limits' left.
    func setUpUsageLimits(window: NSWindow) {
        let indicator = ClaudeUsageIndicator()
        indicator.onShowUsage = { [weak self] in self?.shell?.showUsageWindow() }
        indicator.burnRows = { [weak self] readings in self?.shell?.quotaBurnRows(readings: readings) ?? [] }
        indicator.onBurnAction = { [weak self] workspaceID, action in self?.shell?.takeBurnAction(action, workspaceID: workspaceID) }
        let alerter = QuotaAlerter(
            isEnabled: { PersistedSettings.effective(Persistence.load()?.settings).warnQuotaForecast },
            burner: { [weak self] in
                self?.shell?.quotaBurnRows(readings: self?.usageLimitsMonitor?.readings["five_hour"] ?? []).first
            },
            post: { NiruxNotifier.shared.postQuotaAlert($0) }
        )
        indicator.onLimits = { limits, now in alerter.check(limits, now: now) }
        window.addTitlebarAccessoryViewController(indicator)
        let monitor = ClaudeUsageLimitsMonitor()
        let agy = AgyQuotaMonitor()
        agy.onUpdate = { [weak indicator] reading in indicator?.update(agy: reading, now: Date().timeIntervalSince1970) }
        monitor.onUpdate = { [weak self, weak indicator, weak monitor] limits, now in
            let enabled = monitor?.isEnabled == true
            agy.refresh(enabled: enabled, now: now)
            indicator?.update(limits: limits, enabled: enabled, readings: monitor?.readings ?? [:], now: now)
            self?.shell?.updateUsageWindowLimits()
        }
        usageLimitsIndicator = indicator
        usageLimitsMonitor = monitor
        shell?.usageWindowQuota = { [weak indicator, weak monitor] in
            guard monitor?.isEnabled == true else { return nil }
            return (indicator?.limits ?? [], ClaudeUsageLimitsFile.readingsFolder())
        }
        monitor.setEnabled(Self.currentShowClaudeUsageLimits())
    }

    /// Settings turned the option on or off: install or take back the
    /// status line, then show or hide the indicator. Off, what was reported
    /// is forgotten: turned on again days later, the indicator waits for a
    /// new report rather than show an old one.
    func applyUsageLimits(enabled: Bool) {
        claudeStatusLineInstaller(enabled)
        if !enabled { ClaudeUsageLimitsFile.remove() }
        usageLimitsMonitor?.setEnabled(enabled)
        showCodexLimits()
        shell?.updateUsageWindow()
    }

    /// Codex's limits and readings as the latest usage read found them,
    /// while the option is on.
    func showCodexLimits() {
        let report = usageLimitsMonitor?.isEnabled == true ? shell?.usageMonitor?.report : nil
        usageLimitsIndicator?.update(codex: report?.codexLimits, readings: report?.codexReadings ?? [:], now: Date().timeIntervalSince1970)
        shell?.updateUsageWindowLimits()
    }
}
