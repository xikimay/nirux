import Foundation
import NiruxCore

// MARK: - Sessions started from a paired iPhone (docs/nirux-cloud.md)

extension NiruxShellView {
    var needsCloudStarts: Bool {
        cloudJournalCenter.startsServer != nil || cloudJournalCenter.starts.values.contains(where: \.pending)
    }

    func syncCloudStarts(server: URL, client: NiruxCloudClient, now: Date) {
        let center = cloudJournalCenter
        guard let starts = center.starts[server], starts.supported, let secret = try? center.presence[server]?.leadSecret() else { return }
        starts.sync(client, secret: secret, now: now, retry: center.retryDelay, shell: CloudStarts.Shell(
            offer: { [weak self] in self?.cloudStartOffer(on: server) ?? .init(name: "Mac", spaces: nil) },
            opened: { [weak self] id in self?.workspaces.contains { $0.id == id.uuidString } == true },
            start: { [weak self] in await self?.startFromPhone($0, on: server) ?? .uncertain },
            synced: { [weak self] error in
                if let error {
                    _ = self?.noteTurnedDown(error, sentWith: client.token, to: server)
                    Self.cloudJournalLogger.error("iPhone starts failed: \(error.localizedDescription, privacy: .private)")
                }
                self?.followCloudJournalsAway()
            }
        ))
    }

    /// The next exchange while Nirux is in the background.
    func cloudStartsDue(now: Date) -> Date? {
        let center = cloudJournalCenter
        guard needsCloudStarts, let server = center.server?.url, let starts = center.starts[server], starts.supported,
              (try? center.tokens[server]?.answer.get()) != nil else { return nil }
        return [now.addingTimeInterval(Self.heartbeatInterval), starts.next, center.turnedDown[server]?.until].compactMap { $0 }.max()
    }

    func cloudStartOffer(on server: URL) -> NiruxCloud.StartOffer {
        let center = cloudJournalCenter
        let mac = NiruxCloud.plain(sideEffects.computerName(), to: 100)
        let spaces = profiles.filter { center.showsAllSpaces || cloudSharing(inSpace: $0.id).tasks == true }.prefix(200)
        return .init(name: mac.isEmpty ? "Mac" : mac, spaces: center.startsServer == server && center.server?.url == server ? spaces.map(startSpace) : nil)
    }

    private func startSpace(_ space: WorkspaceProfile) -> NiruxCloud.StartOffer.Space {
        let name = NiruxCloud.plain(space.name)
        let preferred = space.anchors.defaultAnchor.map(space.anchors.canonical)?.key
        let repositories = newTaskRepositories(of: space)
        let places = (repositories.filter { $0.key == preferred } + repositories.filter { $0.key != preferred }).prefix(100)
        let usual = defaultTaskAgent(forSpace: space.id)
        let agents = [CodingAgent.claude, .codex].filter { $0 == usual || sideEffects.taskExecutable($0, [:]) != nil }
        return .init(
            .init(id: space.id, name: name.isEmpty ? "Space" : name, order: profiles.firstIndex { $0.id == space.id } ?? 0),
            places: places.map {
                let name = NiruxCloud.plain($0.name)
                return .init(id: Self.startPlace($0), name: name.isEmpty ? "Repository" : name)
            },
            agents: (agents.isEmpty ? [.claude] : agents.filter { $0 == usual } + agents.filter { $0 != usual })
                .compactMap { NiruxCloud.Agent(rawValue: $0.rawValue) }
        )
    }

    /// A repository's path stays on the Mac.
    private static func startPlace(_ repository: NewTaskPanel.Repository) -> String { CloudTask.digest(repository.key) }

    /// As ⌘N's Start, behind what the user is doing: the same names, permissions and Lead.
    private func startFromPhone(_ asked: NiruxCloud.StartRequest, on server: URL) async -> NiruxCloud.StartEnd {
        guard cloudStartOffer(on: server).takes(asked), let space = profiles.first(where: { $0.id == asked.space }),
              let agent = CodingAgent(rawValue: asked.agent.rawValue) else {
            return .refused("This Mac no longer starts sessions there.")
        }
        let repository = newTaskRepositories(of: space).first { Self.startPlace($0) == asked.place }
        let generate = PersistedSettings.effective(Persistence.load()?.settings).generateTaskNames ? sideEffects.generateTaskNames : nil
        let names = await generate?(asked.text, LeadTools.maxTaskTitleLength)
        let info = await withCheckedContinuation { read in
            Self.readNewTaskInfo(
                spaceID: space.id, folder: repository?.folder, anchors: space.anchors, stateDirectory: Persistence.stateDirectory
            ) { read.resume(returning: $0) }
        }
        let hasName = !NewTask.suggestedBranch(description: asked.text, title: names?.title, templateName: nil).isEmpty
        return await withCheckedContinuation { start in
            startAgentTask(
                asked.text, options: .init(title: names?.title, branch: hasName ? nil : "feat/session", goal: names?.goal), templateName: nil,
                info: info, selection: .init(agent: agent), spaceID: space.id, parent: leadMissionParent(inSpace: space.id),
                folder: newTaskFolder(named: names?.title ?? asked.text, in: repository, info: info), repository: repository,
                configure: { $0.phoneStart = (asked.id, server) }
            ) { message, failed in start.resume(returning: failed ? .refused(message) : .started) }
        }
    }
}
