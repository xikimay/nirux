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

    /// The title bar's readout and what feeds its rings; its cup comes from
    /// `setUpKeepAwake`.
    func setUpUsageLimits(window: NSWindow) {
        let readout = TitleBarReadout(level: shell?.interfaceTransparency ?? .defaultValue)
        shell?.adopt(readout)
        readout.onShowUsage = { [weak self] in self?.shell?.showUsageWindow() }
        readout.onShowHandoffSettings = { [weak self] in
            guard let shell = self?.shell else { return }
            shell.showSpaceSettings(profileID: shell.activeProfileID, tab: .defaults)
        }
        readout.handoffSummary = { [weak self] in self?.shell?.quotaPopoverSummary() }
        readout.burnRows = { [weak self] readings in self?.shell?.quotaBurnRows(readings: readings) ?? [] }
        readout.onBurnAction = { [weak self] workspaceID, action in self?.shell?.takeBurnAction(action, workspaceID: workspaceID) }
        let alerter = QuotaAlerter(
            isEnabled: { PersistedSettings.effective(Persistence.load()?.settings).warnQuotaForecast },
            burner: { [weak self] in
                self?.shell?.quotaBurnRows(readings: self?.usageLimitsMonitor?.readings["five_hour"] ?? []).first
            },
            post: { NiruxNotifier.shared.postQuotaAlert($0) }
        )
        readout.onLimits = { limits, now in alerter.check(limits, now: now) }
        window.addTitlebarAccessoryViewController(readout)
        let monitor = ClaudeUsageLimitsMonitor()
        let agy = AgyQuotaMonitor()
        readout.onRecheck = { [weak self, weak agy] in
            agy?.forceRefresh(now: Date().timeIntervalSince1970)
            self?.shell?.recheckWaitingQuotaHandoffs()
        }
        shell?.triggerQuotaRecheck = { [weak agy] in
            agy?.forceRefresh(now: Date().timeIntervalSince1970)
        }
        agy.onUpdate = { [weak self, weak readout] reading in
            readout?.update(agy: reading, now: Date().timeIntervalSince1970)
            self?.shell?.updateUsageWindowLimits()
        }
        monitor.onUpdate = { [weak self, weak readout, weak monitor] limits, now in
            let enabled = monitor?.isEnabled == true
            agy.refresh(enabled: enabled, now: now)
            readout?.update(
                limits: limits, enabled: enabled, isReporting: monitor?.isReporting() ?? true, readings: monitor?.readings ?? [:], now: now
            )
            self?.shell?.updateUsageWindowLimits()
        }
        titleBarReadout = readout
        usageLimitsMonitor = monitor
        shell?.usageWindowQuota = { [weak readout, weak monitor] in
            guard monitor?.isEnabled == true else { return nil }
            return (readout?.usageStandings ?? [], ClaudeUsageLimitsFile.readingsFolder())
        }
        monitor.setEnabled(Self.currentShowClaudeUsageLimits())
    }

    /// Settings turned the option on or off: install or take back the
    /// status line, then show or hide the rings. Off, what was reported is
    /// forgotten: turned on again days later, a ring waits for a new report
    /// rather than show an old one.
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
        titleBarReadout?.update(codex: report?.codexLimits, readings: report?.codexReadings ?? [:], now: Date().timeIntervalSince1970)
        shell?.updateUsageWindowLimits()
    }
}
