import AppKit
import NiruxCore

extension NiruxCloud.Device {
    var leadLabel: String {
        let title = name?.components(separatedBy: .newlines).joined(separator: " ") ?? "iPhone"
        return "\(title.prefix(36)) · \(id)"
    }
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

    func leadDestination(_ lead: WorkspaceState, snapshot: ProcessSnapshot) -> LeadDestination? {
        guard let settings = SpaceDefaultsStore(spaceID: lead.profileID)?.load(), settings.isRead, settings.isWritable, settings.defaults.hasTeam,
              lead.isLead, !lead.isClosing, !lead.isInactive, lead.missionID == nil, lead.cloudTask == nil,
              Self.spaceCanHaveLead(lead.profileID), leadWorkspace(inSpace: lead.profileID) === lead,
              workspaces.count(where: { $0.isLead && !$0.isClosing && $0.profileID == lead.profileID }) == 1,
              let space = cloudSpace(of: lead), let column = lead.leadTerminal, let worker = column.agentUUID,
              lead.columns.count(where: { !$0.isClosing && $0.agentUUID == worker }) == 1,
              !column.isRestartingShell, column.deferredAgent == nil, column.relaunchingLeadSessionID == nil,
              let pty = column.pty, !pty.hasExited, let front = pty.foregroundProcess(snapshot: snapshot),
              let cli = front.interactiveAgent, cli == .claude || cli == .codex, let agent = NiruxCloud.Agent(rawValue: cli.rawValue),
              front.instance.startedAt > 0, snapshot.contains(front.instance), snapshot.hasExecuted(front.instance.pid),
              let session = conversation(of: column, foreground: front), UUID(uuidString: session) != nil,
              !agentSessionHolders(snapshot: snapshot).contains(where: {
                  $0.columnID != column.id && AgentSessionHolder.mentions(session, in: $0.liveText)
              }) else { return nil }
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
        picker.addItem(withTitle: "Choose an approved iPhone…")
        picker.addItems(withTitles: phones.map(\.leadLabel))
        picker.setAccessibilityLabel("iPhone allowed to talk to the Lead")
        picker.sizeToFit()
        let alert = NSAlert()
        alert.messageText = "Share the Lead conversation in “\(space)”?"
        alert.informativeText = """
            \(CloudSettingsPane.name(server)) will store the space, Lead status, new final replies and questions, and messages and photos sent from the selected iPhone. Only that pairing can open this thread. The Lead can direct other tasks with its existing permissions.

            Mac prompts, terminal history, tool activity and earlier messages stay on this Mac. Replies can contain sensitive details. Turning off sharing blocks new delivery on this Mac immediately. Server access ends once the server receives the change. Messages already handed over cannot be recalled.
            """
        alert.accessoryView = picker
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Share Conversation")
        guard runModal(alert) == .alertSecondButtonReturn, picker.indexOfSelectedItem > 0 else { return nil }
        return phones[safe: picker.indexOfSelectedItem - 1]
    }
}
