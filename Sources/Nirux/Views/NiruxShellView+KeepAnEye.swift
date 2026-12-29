import AppKit
import NiruxCore

/// Keep an Eye On…: a look a kept agent takes at the rhythm its user
/// chose (`WorkspaceState.watch`), woken as its own wakes are
/// (NiruxShellView+Wakes).
extension NiruxShellView {
    static let keepAnEyeTitle = "Keep an Eye On…"
    static let stopKeepingAnEyeTitle = "Stop Keeping an Eye"

    /// Keep an Eye On…'s sheet, for an agent with one terminal to take its looks.
    func requestWatch(for task: WorkspaceState) {
        guard residentOffer(task) == .demote, let window else { return }
        guard window.attachedSheet == nil, keepAnEyeSheet?.isOpen != true else {
            return showToast("Close the open sheet first.", tone: .error)
        }
        let snapshot = ProcessSnapshot()
        guard lookColumn(of: task, snapshot: snapshot) != nil else { return showToast(noLookColumn(task, snapshot: snapshot), tone: .error) }
        let sheet = KeepAnEyeSheet(name: Self.bannerName(of: task))
        sheet.onKeep = { [weak self, weak task] what, every in
            guard let self, let task else { return "It was closed meanwhile." }
            return self.keepAnEye(task, on: what, every: every, now: Date().timeIntervalSince1970)
        }
        keepAnEyeSheet = sheet
        sheet.begin(on: window)
    }

    /// Notes its look: nil once noted, else why not.
    func keepAnEye(_ task: WorkspaceState, on what: String, every: AgentWake.Rhythm, now: TimeInterval) -> String? {
        let name = Self.bannerName(of: task)
        guard residentOffer(task) == .demote, workspaces.contains(where: { $0 === task }) else { return "“\(name)” isn't kept anymore." }
        guard task.watch == nil else { return "“\(name)” keeps an eye on something already." }
        let snapshot = ProcessSnapshot()
        guard let column = lookColumn(of: task, snapshot: snapshot), let cli = column.runningOrDeferredAgent(snapshot: snapshot)?.wakeCLI
        else { return noLookColumn(task, snapshot: snapshot) }
        guard let look = AgentWake.look(on: what, every: every, now: now, timeZone: .current, agentUUID: column.agentUUID, cli: cli),
              let rhythm = look.rhythm(timeZone: .current, locale: .current)
        else { return "Say what it keeps an eye on in \(AgentWake.maxReasonLength) characters at most." }
        task.watch = look
        saveState()
        updateSidebar()
        showToast("“\(name)” keeps an eye on “\(look.reason)”, \(rhythm).")
        return nil
    }

    /// A look belongs to one terminal, live or waiting to resume.
    func lookColumn(of task: WorkspaceState, snapshot: ProcessSnapshot) -> ColumnState? {
        let terminals = wakeTerminals(of: task, snapshot: snapshot)
        return terminals.count == 1 ? terminals.first : nil
    }

    /// Why the task cannot take a look.
    func noLookColumn(_ task: WorkspaceState, snapshot: ProcessSnapshot) -> String {
        let name = Self.bannerName(of: task)
        if snapshot.isEmpty { return "Nirux couldn't read the terminals of “\(name)”: try again." }
        if wakeTerminals(of: task, snapshot: snapshot).count > 1 {
            return "“\(name)” has several terminals that can take a look: close all but one, so its looks go to one."
        }
        let other = task.columns.lazy.filter { $0.pty != nil && !$0.isClosing }.compactMap { $0.runningOrDeferredAgent(snapshot: snapshot) }.first
        return other.map { "Nirux cannot wake \($0.productName) in “\(name)”." }
            ?? "Open Claude Code, Codex or Antigravity in “\(name)” first: its looks go to it."
    }

    /// Antigravity's only where no Claude Code or Codex runs: beside one, it takes nothing meant for it.
    func wakeTerminals(of task: WorkspaceState, snapshot: ProcessSnapshot) -> [ColumnState] {
        let terminals = task.columns.filter { $0.pty != nil && !$0.isClosing && $0.runningOrDeferredAgent(snapshot: snapshot)?.wakeCLI != nil }
        let others = terminals.filter { $0.runningOrDeferredAgent(snapshot: snapshot) != .agy }
        return others.isEmpty ? terminals : others
    }

    func stopKeepingAnEye(_ task: WorkspaceState) {
        guard let watch = task.watch else { return }
        task.watch = nil
        saveState()
        updateSidebar()
        let name = Self.bannerName(of: task)
        presentUndo("“\(name)” stops keeping an eye") { [weak self, weak task] in
            guard let self else { return }
            // Still open and kept, and no look noted since.
            guard let task, self.residentOffer(task) == .demote, !task.isClosing, task.watch == nil, self.workspaces.contains(where: { $0 === task }) else {
                return self.showToast(Self.nothingUndone(name))
            }
            task.watch = watch
            self.saveState()
            self.updateSidebar()
        }
    }

    /// ⌘P's, for the kept agent in front: Keep an Eye On…, or Stop Keeping an Eye once it does.
    func watchPaletteAction(_ task: WorkspaceState) -> PaletteAction {
        guard let watch = task.watch else {
            return Self.agentPaletteAction(
                icon: .symbol("eye"), title: Self.keepAnEyeTitle, subtitle: "Have “\(task.title)” look at something every morning, Monday or hour"
            ) { [weak self, weak task] in
                guard let self, let task else { return }
                self.requestWatch(for: task)
            }
        }
        return Self.agentPaletteAction(
            icon: .symbol("eye.slash"), title: Self.stopKeepingAnEyeTitle, subtitle: "“\(task.title)” stops looking at: \(watch.reason)"
        ) { [weak self, weak task] in
            guard let self, let task else { return }
            self.stopKeepingAnEye(task)
        }
    }
}
