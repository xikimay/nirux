import AppKit
import GhosttyTerminal

extension ProductRegisterView {
    func terminalColumn(_ target: Terminal) -> ColumnState? {
        guard let shell, shell.activeProfileID == space.id,
              let workspace = shell.workspaces.first(where: { $0.id == target.workspace && $0.profileID == space.id && !$0.isClosing })
        else { return nil }
        return workspace.columns.first {
            $0.id == target.column && !$0.isClosing && $0.cloudOverlay == nil && $0.pty?.hasExited == false
        }
    }

    func rememberDraft() {
        guard let preview else { return }
        selection.drafts[preview] = prompt.stringValue.isEmpty ? nil : prompt.stringValue
    }

    func setPreview(_ target: Terminal?) {
        guard preview != target else { return }
        if prompt.currentEditor() != nil { window?.makeFirstResponder(self) }
        rememberDraft()
        preview = target
        terminalText.stringValue = ""
        prompt.stringValue = target.flatMap { selection.drafts[$0] } ?? ""
    }

    @objc func sendPrompt() {
        guard !prompt.isHidden, let target = preview, let shell, shell.productRegister === self,
              let column = terminalColumn(target), let agent = column.agentUUID,
              shell.liveColumn(where: { $0.agentUUID == agent })?.column === column else { return }
        guard prompt.stringValue.unicodeScalars.count <= TypedPromptSanitizer.maxCharacters else {
            return shell.showToast("Shorten the message before sending.", tone: .error)
        }
        switch shell.sendTypedPrompt(agentUUID: agent, prompt: prompt.stringValue) {
        case .sent:
            prompt.stringValue = ""
            rememberDraft()
        case .emptyPrompt: return
        case .blockedByDialog: shell.showToast("Answer the dialog in this terminal first.")
        case .sessionUnavailable: shell.showToast("Open the terminal to check the agent.")
        }
    }

    func drawTerminal(width: CGFloat, top: CGFloat, short: Bool) -> CGFloat {
        if let pinned = selection.pinned, terminalColumn(pinned) == nil { selection.pinned = nil }
        let target = selection.pinned ?? selected?.sessions.reversed().compactMap { sessions[$0.id]?.terminal }.first
        setPreview(target)
        guard let target, let session = sessions[target.workspace] else {
            prompt.isHidden = true
            return top
        }
        let collapsed = selection.collapsed || short
        let canMessage = session.agentColumns.contains(target.column)
        prompt.isHidden = collapsed || !canMessage
        let height: CGFloat = collapsed ? 34 : (canMessage ? 144 : 110)
        content.fill(NSRect(x: 12, y: top, width: width - 24, height: height), Theme.Color.surface).layer?.cornerRadius = Theme.Radius.card
        if !short {
            content.button(collapsed ? "›" : "⌄", NSRect(x: 15, y: top + 5, width: 26, height: 24)) { [weak self] in
                self?.selection.collapsed.toggle()
                self?.render()
            }.setAccessibilityLabel(collapsed ? "Show terminal preview" : "Collapse terminal preview")
        }
        let left: CGFloat = short ? 22 : 46
        let owner = selected?.sessions.contains(where: { $0.id == target.workspace }) == true ? selected :
            register.items.first { $0.sessions.contains { $0.id == target.workspace } }
        let showOrigin = owner?.id != selection.id && width > 350
        let reserved: CGFloat = showOrigin ? 206 : 148
        content.label(session.title, NSRect(x: left, y: top + 9, width: max(20, width - left - reserved), height: 18), font: Theme.Font.bodyEmphasized)
        if let owner, showOrigin {
            content.button(owner.reference, NSRect(x: width - 198, y: top + 7, width: 57, height: 20), small: true) { [weak self] in
                guard let self else { return }
                show(register, selecting: owner.id)
            }.toolTip = owner.brief.title
        }
        let pinned = selection.pinned != nil
        content.button(pinned ? "Unpin" : "Pin", NSRect(x: width - 141, y: top + 7, width: 53, height: 20),
                       kind: pinned ? .secondary : .quiet, small: true) { [weak self] in
            self?.selection.pinned = pinned ? nil : target
            self?.render()
        }
        content.button("Terminal", NSRect(x: width - 87, y: top + 7, width: 69, height: 20), small: true) { [weak self] in
            self?.openTerminal(target)
        }.toolTip = "Open this terminal · T"
        if !collapsed {
            content.fill(NSRect(x: 13, y: top + 34, width: width - 26, height: 75), Theme.Color.base).layer?.cornerRadius = Theme.Radius.control
            terminalText.frame = NSRect(x: 23, y: top + 41, width: width - 46, height: 63)
            terminalText.isHidden = false
            if canMessage {
                prompt.frame = NSRect(x: 22, y: top + 113, width: width - 112, height: 23)
                content.button("Send", NSRect(x: width - 83, y: top + 113, width: 61, height: 23), kind: .secondary, small: true) {
                    [weak self] in self?.sendPrompt()
                }
            }
            readPreview()
        }
        return top + height + 8
    }

    func readPreview() {
        guard let target = preview, !terminalText.isHidden, reading == nil,
              let session = terminalColumn(target)?.pty?.terminalSession else { return }
        reading = target
        NiruxShellView.offMain({
            (session.readViewportText() ?? "").split(separator: "\n").suffix(4).joined(separator: "\n")
        }) { [weak self] text in
            guard let self else { return }
            reading = nil
            guard preview == target, terminalColumn(target)?.pty?.terminalSession === session else { return }
            let value = text.isEmpty ? "Waiting for terminal output…" : text
            if value != terminalText.stringValue { terminalText.stringValue = value }
        }
    }

    func openTerminal(_ target: Terminal) {
        guard let shell, let column = terminalColumn(target),
              let workspace = shell.workspaces.first(where: { $0.id == target.workspace }),
              let index = workspace.columns.firstIndex(where: { $0 === column }) else { return }
        shell.focusWorkspace(id: target.workspace, column: index)
    }
}
