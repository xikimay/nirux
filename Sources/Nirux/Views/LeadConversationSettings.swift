import AppKit
import NiruxCore

extension NiruxCloud.Device {
    var pairingName: String {
        name?.components(separatedBy: .newlines).joined(separator: " ") ?? "iPhone"
    }

    var leadLabel: String { "\(pairingName.prefix(36)) · \(id)" }
}

extension NiruxShellView {
    struct LeadDestination: Equatable {
        let workspace: String
        let space: NiruxCloud.Space
        let worker: String
        let agent: NiruxCloud.Agent
        let session: String
        let process: ProcessInstance
    }

    struct LeadUnavailable: Error {
        let reason: String
    }

    func leadDestination(_ lead: WorkspaceState, snapshot: ProcessSnapshot) throws(LeadUnavailable) -> LeadDestination {
        guard let settings = SpaceDefaultsStore(spaceID: lead.profileID)?.load(), settings.isRead, settings.isWritable else {
            throw LeadUnavailable(reason: "Nirux needs readable, writable settings for this space.")
        }
        guard settings.defaults.hasTeam, lead.isLead, !lead.isClosing, !lead.isInactive, lead.missionID == nil, lead.cloudTask == nil,
              Self.spaceCanHaveLead(lead.profileID), leadWorkspace(inSpace: lead.profileID) === lead,
              workspaces.count(where: { $0.isLead && !$0.isClosing && $0.profileID == lead.profileID }) == 1,
              let space = cloudSpace(of: lead), let column = lead.leadTerminal, let worker = column.agentUUID,
              lead.columns.count(where: { !$0.isClosing && $0.agentUUID == worker }) == 1 else {
            throw LeadUnavailable(reason: "Nirux couldn’t identify a single active Lead in this space.")
        }
        guard !column.isRestartingShell, column.deferredAgent == nil, column.relaunchingLeadSessionID == nil,
              let pty = column.pty, !pty.hasExited, let front = pty.foregroundProcess(snapshot: snapshot),
              front.instance.startedAt > 0, snapshot.contains(front.instance), snapshot.hasExecuted(front.instance.pid) else {
            throw LeadUnavailable(reason: "The Lead isn’t running in the foreground yet. Open it on this Mac.")
        }
        guard let cli = front.interactiveAgent, let agent = NiruxCloud.Agent(rawValue: cli.rawValue) else {
            throw LeadUnavailable(reason: "Run Claude, Codex or Antigravity in the Lead terminal to share its thread.")
        }
        guard let session = conversation(of: column, foreground: front), UUID(uuidString: session) != nil else {
            throw LeadUnavailable(reason: "Nirux hasn’t identified this \(agent.name) conversation yet. Finish a turn on the Mac.")
        }
        if agent == .agy, pty.programStatus(of: front) == nil, pty.agyTurn?.process != front.instance {
            throw LeadUnavailable(reason: "Antigravity hasn’t reported its status yet. Finish a turn on the Mac.")
        }
        guard !agentSessionHolders(snapshot: snapshot).contains(where: {
            $0.columnID != column.id && AgentSessionHolder.mentions(session, in: $0.liveText)
        }) else {
            throw LeadUnavailable(reason: "This conversation is open in another terminal. Close the other session.")
        }
        return LeadDestination(workspace: lead.id, space: space, worker: worker, agent: agent, session: session, process: front.instance)
    }

    static func leadPhones(_ devices: [NiruxCloud.Device]) -> [NiruxCloud.Device] {
        let byID = Dictionary(grouping: devices, by: \.id)
        return devices.filter {
            $0.state == .approved && byID[$0.id]?.count == 1 && $0.id.wholeMatch(of: /dev_[0-9A-Za-z]{10,40}/) != nil
        }
    }

    func chooseLeadPhone(_ phones: [NiruxCloud.Device], space: String, server: URL) -> NiruxCloud.Device? {
        let picker = NSPopUpButton(frame: .zero, pullsDown: false)
        picker.addItem(withTitle: "Choose a paired iPhone…")
        picker.addItems(withTitles: phones.map(\.leadLabel))
        picker.setAccessibilityLabel("iPhone for this Lead thread")
        picker.sizeToFit()
        let alert = NSAlert()
        alert.messageText = "Share the Lead thread in “\(space)”?"
        alert.informativeText = """
            \(CloudSettingsPane.name(server)) stores the space, Lead agent and status, new final replies and questions, and this iPhone’s messages, answers and photos. Only this pairing can open the thread. The Lead keeps its permissions to direct tasks.

            Sharing stays on until you turn it off here, even after Nirux or the Lead restarts or the Lead changes conversation.

            Replies may contain sensitive details. Mac prompts, terminal history, tool activity and past messages stay here. Turning sharing off blocks new delivery here immediately. Server access ends when the change arrives. Sent messages can’t be recalled.
            """
        alert.accessoryView = picker
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Share Thread")
        guard runModal(alert) == .alertSecondButtonReturn, picker.indexOfSelectedItem > 0 else { return nil }
        return phones[safe: picker.indexOfSelectedItem - 1]
    }
}
