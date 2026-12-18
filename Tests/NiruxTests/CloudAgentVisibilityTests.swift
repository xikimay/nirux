import CryptoKit
import NiruxCore
import XCTest
@testable import Nirux
@testable import NiruxPhoneModel

@MainActor
final class CloudAgentVisibilityTests: XCTestCase {
    func testNewProfileConsentChecksAnAlreadyKnownServerOnce() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let task = try XCTUnwrap(shell.workspaces.first)
            task.isResident = true
            let cloud = VisibilityCloud()
            cloud.connect(shell)
            try share(task.profileID, profiles: false)
            defer { AgentHookCenter.shared.journalsFinalMessages = false }
            shell.readsProcesses = { ProcessSnapshot(entries: []) }
            @MainActor func heartbeat() {
                shell.syncCloudJournals(snapshot: shell.readsProcesses())
                harness.waitUntil("capabilities settled") { shell.cloudJournalCenter.protocolRequests.isEmpty }
            }
            heartbeat()
            XCTAssertEqual(cloud.checks, 1)
            try share(task.profileID, profiles: true)
            for _ in 0..<5 { heartbeat() }
            XCTAssertEqual(cloud.checks, 2)
            XCTAssertTrue(cloud.profiles.isEmpty)
            try share(task.profileID, profiles: false)
            heartbeat()
            cloud.presence = true
            try share(task.profileID, profiles: true)
            heartbeat()
            XCTAssertEqual(cloud.checks, 3)
            let presence = try XCTUnwrap(shell.cloudJournalCenter.presence[cloud.url])
            XCTAssertTrue(presence.supported)
            guard presence.supported else { return }
            sync(harness, until: "one profile") { cloud.profiles.count == 1 }
            try share(task.profileID, profiles: false)
            sync(harness, until: "withdrawal acknowledged") { !presence.pending }
            XCTAssertTrue(cloud.profiles.isEmpty)
            for _ in 0..<5 { heartbeat() }
            XCTAssertEqual(cloud.checks, 3)
            XCTAssertEqual(cloud.publications, 2)
        }
    }

    func testVersionSevenGainsAndLosesFeaturesWithoutRestartingOrPollingEveryHeartbeat() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let cloud = VisibilityCloud()
            cloud.connect(shell)
            let task = try XCTUnwrap(shell.workspaces.first)
            task.isResident = true
            try share(shell.activeProfileID, profiles: true)
            let center = shell.cloudJournalCenter
            let journal = cloud.journal("idle", title: task.title, entries: [])
            task.cloudJournal = journal
            center.mail[journal.line.key] = DirectMailbox()
            @MainActor func schedulesPoll() -> Bool {
                shell.startStuckWatch()
                defer {
                    shell.stopCloudJournalsAway()
                    shell.stopStuckWatch()
                }
                shell.followCloudJournalsAway()
                return center.awayTick != nil
            }
            let start = Date()
            let client = cloud.client
            @MainActor func check(_ seconds: TimeInterval) {
                for _ in 0..<5 {
                    let known = center.protocols[cloud.url] != nil
                    XCTAssertEqual(shell.speaksMacTasks(cloud.url, client: client, now: start.addingTimeInterval(seconds)), known)
                }
                harness.waitUntil("one protocol request at a time") { center.protocolRequests.isEmpty }
            }
            check(0)
            let presence = try XCTUnwrap(center.presence[cloud.url])
            XCTAssertFalse(presence.supported)
            cloud.presence = true
            cloud.direct = true
            check(599)
            XCTAssertEqual(cloud.checks, 1)
            check(600)
            XCTAssertEqual(cloud.checks, 2)
            XCTAssertTrue(presence.supported)
            XCTAssertTrue(center.directServers.contains(cloud.url))
            XCTAssertTrue(schedulesPoll())
            cloud.offline = true
            check(1200)
            check(1259)
            XCTAssertEqual(cloud.checks, 3)
            XCTAssertTrue(presence.supported)
            XCTAssertTrue(center.directServers.contains(cloud.url))
            cloud.offline = false
            cloud.presence = false
            cloud.direct = false
            check(1260)
            check(1261)
            XCTAssertEqual(cloud.checks, 4)
            XCTAssertFalse(presence.supported)
            XCTAssertFalse(center.directServers.contains(cloud.url))
            XCTAssertEqual(center.protocols[cloud.url], 7)
            XCTAssertFalse(schedulesPoll())
        }
    }

    func testMigrationLinksFourOriginalJournalsAndOneReadOnlyProfile() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let cloud = VisibilityCloud()
            cloud.connect(shell)
            defer { AgentHookCenter.shared.journalsFinalMessages = false }
            for index in 1...4 { shell.addWorkspace(title: "Agent \(index)", cwd: harness.repo, activate: false) }
            let tasks = shell.workspaces
            guard tasks.count == 5 else { return XCTFail("Expected five workspaces") }
            let workers = tasks.map { _ in AgentStandIn() }
            defer { workers.forEach { $0.remove() } }
            try startWorkers(workers, in: harness)
            let space = try XCTUnwrap(shell.cloudSpace(of: tasks[0]))
            try share(space.id, profiles: false)
            let role = NiruxCloud.Role(.agent, character: .init(shape: .shield, light: .coral))
            let saved = try restoreAgents(in: shell, cloud: cloud, role: role, space: space)
            let phone = try cloud.phone()
            @MainActor func load() -> TaskList.Home {
                var done = false
                Task { await phone.load(); done = true }
                harness.waitUntil("phone loaded the listing and journals") { done }
                XCTAssertNil(phone.failure)
                return phone.home(.all, matching: "")
            }
            let before = load()
            XCTAssertEqual(before.agents.count, 2)
            let original = phone.digests
            for row in before.ordered {
                phone.notes.value.edit("draft \(row.id)", in: row.id)
                phone.toggleFollow(row)
            }
            phone.notes.value.edit("reply", in: "task_0", wait: "turn-10000")
            sync(harness, until: "both missing roles and both foreground announcements") { cloud.writes.count == 4 }
            XCTAssertTrue(cloud.profiles.isEmpty)
            let journals = load()
            XCTAssertEqual(journals.agents.count, 4)
            XCTAssertTrue(journals.groups.isEmpty)
            cloud.presence = true
            try share(space.id, profiles: true)
            sync(harness, until: "five shared profiles") { cloud.profiles.count == 5 }
            let after = load()
            XCTAssertEqual(after.agents.count, 5)
            XCTAssertEqual(Set(after.agents.map(\.id)).count, 5)
            XCTAssertEqual(after.ordered.map(\.id).sorted(), before.ordered.map(\.id).sorted())
            XCTAssertEqual(phone.cards.map(\.cli), ["agy"])
            XCTAssertEqual(phone.digests, original)
            XCTAssertEqual(phone.notes.value.text("task_0", wait: "turn-10000"), "reply")
            for row in before.ordered {
                XCTAssertEqual(phone.notes.value.text(row.id), "draft \(row.id)")
                XCTAssertTrue(phone.notes.value.follows(row.id))
                XCTAssertEqual(phone.journal(of: row).filter { if case .message = $0.data { true } else { false } }.count, 1)
            }
            for task in tasks.prefix(4) {
                let journal = try XCTUnwrap(task.cloudJournal)
                let old = try XCTUnwrap(saved.workspaces.first { $0.id == task.id }?.cloudJournal)
                XCTAssertEqual(journal.line.key, old.line.key)
                XCTAssertEqual(journal.line.taskID, old.line.taskID)
                XCTAssertEqual(journal.questionOwner, old.questionOwner)
                XCTAssertTrue(journal.line.kept.isEmpty)
            }
            try share(space.id, profiles: false)
            sync(harness, until: "profiles withdrawn") { shell.cloudJournalCenter.presence[cloud.url]?.pending == false }
            XCTAssertEqual(Set(cloud.journalOnly), Set(tasks.compactMap { $0.cloudJournal?.line.key.uuidString.lowercased() }))
            let withdrawn = load()
            XCTAssertEqual(withdrawn.agents.count, 4)
            XCTAssertEqual(withdrawn.ordered.map(\.id).sorted(), before.ordered.map(\.id).sorted())
            XCTAssertEqual(phone.digests, original)
            XCTAssertEqual(phone.notes.value.text("task_0", wait: "turn-10000"), "reply")
            XCTAssertNil(tasks.last?.cloudJournal)
            XCTAssertTrue(workers.allSatisfy { $0.input.isEmpty })
            XCTAssertEqual(cloud.writes["task_0"], [.role(role), .space(space)])
            XCTAssertEqual(cloud.writes["task_1"], [.role(role)])
            for id in ["task_2", "task_3"] { XCTAssertEqual(cloud.writes[id], [.speaks(.mac, version: 7)]) }
        }
    }

    // A pending sidebar refresh can read the system process table during migration.
    // The suspended owners must survive that reading too.
    private func startWorkers(_ workers: [AgentStandIn], in harness: UIFlowHarness) throws {
        let columns = try harness.shell.workspaces.map { try XCTUnwrap($0.columns.first) }
        let agents: [CodingAgent] = [.claude, .claude, .claude, .claude, .agy]
        for (index, column) in columns.enumerated() {
            // Keep the same interactive shell and job table through Ctrl-Z.
            let script = "(\(workers[index].command(named: agents[index].rawValue))); source /dev/stdin"
            column.launch("exec /bin/zsh -fic " + NiruxShellView.shellQuotedArgument(script), agent: agents[index])
        }
        guard harness.waitUntil("all five workers in front", {
            let snapshot = harness.shownReading()
            let running = columns.compactMap { $0.pty?.foregroundProcess(snapshot: snapshot)?.interactiveAgent }
            guard running == agents else { return false }
            harness.shell.updateSidebar(snapshot: snapshot)
            return true
        }) else { return }
        for column in columns.prefix(2) { column.pty?.sendRaw(Data([26])) }
        harness.waitUntil("both shells in front with their original workers alive") {
            let snapshot = harness.shownReading()
            return columns.prefix(2).allSatisfy { column in
                guard let pty = column.pty, let pid = pty.shellPID else { return false }
                return pty.foregroundInstance(snapshot: snapshot)?.pid == pid
                    && column.survivingForegroundAgent(in: snapshot) == .claude
            }
        }
    }

    private func restoreAgents(
        in shell: NiruxShellView, cloud: VisibilityCloud, role: NiruxCloud.Role, space: NiruxCloud.Space
    ) throws -> PersistedState {
        let tasks = shell.workspaces
        for (index, task) in tasks.enumerated() {
            task.isResident = true
            task.character = role.character
            guard index < 4 else { continue }
            let id = "task_\(index)"
            var entries: [NiruxCloud.EntryData] = [.status("idle"), .message(from: .agent, text: id, answers: nil)]
            if index != 0 { entries.append(.space(space)) }
            if index < 2 {
                entries += [.waitOpened("turn-10000"), .permissionRequested(wait: "p", tool: "Read", summary: "file"),
                            .permissionAnswered(wait: "p", allow: false)]
            } else {
                entries += [.role(role), .speaks(.mac, version: 7)]
            }
            task.cloudJournal = cloud.journal(id, title: task.title, entries: entries)
            if index < 2 {
                let column = try XCTUnwrap(task.columns.first)
                let pid = try XCTUnwrap(column.pty?.shellPID)
                let worker = try XCTUnwrap(column.lastForegroundAgent)
                task.cloudJournal?.questionOwner = .init(shellPID: pid, process: worker.instance, turnEndedAt: 10)
            }
        }
        XCTAssertTrue(shell.saveState(snapshot: shell.readsProcesses()))
        let saved = try XCTUnwrap(Persistence.load())
        shell.restoreCloudJournals(from: saved)
        for task in tasks {
            let restored = try XCTUnwrap(saved.workspaces.first { $0.id == task.id })
            XCTAssertTrue(restored.isResident)
            XCTAssertEqual(restored.character, role.character)
            task.cloudJournal = restored.cloudJournal?.relaunched
        }
        return saved
    }

    func testLatePromotionReceiptCannotMoveAnOpenQuestionToAReplacementClaude() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let cloud = VisibilityCloud()
            cloud.direct = true
            cloud.connect(shell)
            defer { AgentHookCenter.shared.journalsFinalMessages = false }
            let task = try XCTUnwrap(shell.workspaces.first)
            let space = try XCTUnwrap(shell.cloudSpace(of: task))
            try share(space.id, profiles: false)
            harness.waitForShells(of: [task])
            let column = try XCTUnwrap(task.columns.first)
            let pid = try XCTUnwrap(column.pty?.shellPID)
            let owner = CloudJournal.QuestionOwner(shellPID: pid, process: .init(pid: 990_000, startedAt: 2), turnEndedAt: 10)
            let binding = CloudJournal.Conversation(
                worker: try XCTUnwrap(column.agentUUID), session: UUID().uuidString, target: UUID(), process: owner.process
            )
            var journal = cloud.journal("original", title: task.title, entries: [
                .space(space), .waitOpened("turn-10000"), .message(from: .user, text: "For the owner", answers: "turn-10000"),
                .permissionRequested(wait: "p", tool: "Read", summary: "file"), .permissionAnswered(wait: "p", allow: true)
            ])
            journal.questionOwner = owner
            journal.conversation = binding
            task.cloudJournal = try JSONDecoder().decode(CloudJournal.self, from: JSONEncoder().encode(journal)).relaunched
            let replacement: pid_t = 990_001
            @Sendable func processes(front: pid_t) -> ProcessSnapshot {
                ProcessSnapshot(entries: [
                    .init(pid: pid, parentPID: 1, processGroupID: pid, terminalForegroundProcessGroupID: front,
                          name: "zsh", startedAt: 1, arguments: ["zsh"]),
                    .init(pid: owner.process.pid, parentPID: pid, processGroupID: owner.process.pid, terminalForegroundProcessGroupID: front,
                          name: "claude", startedAt: 2, arguments: ["claude"]),
                    .init(pid: replacement, parentPID: pid, processGroupID: replacement, terminalForegroundProcessGroupID: front,
                          name: "claude", startedAt: 3, arguments: ["claude"])
                ])
            }
            shell.readsProcesses = { processes(front: pid) }
            cloud.beforeAcknowledging = {
                task.isResident = false
                shell.readsProcesses = { processes(front: replacement) }
                shell.syncCloudJournals(snapshot: shell.readsProcesses())
            }
            defer { cloud.beforeAcknowledging = nil }
            let promoted = NiruxCloud.Role(.agent, character: .init(shape: .shield, light: .coral))
            task.isResident = true
            task.character = promoted.character
            sync(harness, until: "the demotion overtook the acknowledgement") { cloud.writes["original"]?.count == 2 }
            task.isResident = true
            sync(harness, until: "the same agent was promoted again") { cloud.writes["original"]?.count == 3 }
            XCTAssertEqual(cloud.writes["original"], [.role(promoted), .role(nil), .role(promoted)])
            XCTAssertEqual(cloud.reads, [0, 5])
            XCTAssertEqual(task.cloudJournal?.line.key, journal.line.key)
            XCTAssertEqual(task.cloudJournal?.line.step, .resume)
            XCTAssertNil(task.cloudJournal?.line.runner)
            XCTAssertEqual(task.cloudJournal?.questionOwner, owner)
            XCTAssertEqual(task.cloudJournal?.conversation, binding)
            XCTAssertNil(task.cloudJournal?.pendingPaste)
            XCTAssertNil(shell.cloudAnswerWait(task, snapshot: shell.readsProcesses()))
        }
    }

    private func sync(_ harness: UIFlowHarness, until description: String, _ done: () -> Bool) {
        let shell = harness.shell
        harness.waitUntil(description) {
            if done() { return shell.cloudJournalCenter.performing.isEmpty }
            shell.syncCloudJournals(snapshot: shell.readsProcesses())
            return false
        }
    }

    private func share(_ space: String, profiles: Bool) throws {
        let store = try XCTUnwrap(SpaceDefaultsStore(spaceID: space))
        var defaults = store.load().defaults
        defaults.cloudJournal = true
        defaults.cloudAgentProfiles = profiles
        _ = try store.save(defaults).get()
    }
}

@MainActor
private final class VisibilityCloud {
    let url = URL(string: "https://visibility.invalid")!
    private let token = NiruxCloud.ServiceToken(clientID: "test", clientSecret: "test")
    var presence = false
    var direct = false
    var offline = false
    private(set) var checks = 0
    private(set) var publications = 0
    private(set) var profiles: [[String: Any]] = []
    private(set) var journalOnly: [String] = []

    var beforeAcknowledging: (() -> Void)?
    private(set) var reads: [Int] = []
    private var journals: [String: [NiruxCloud.EntryData]] = [:]
    private var tasksByKey: [String: String] = [:]
    private(set) var writes: [String: [NiruxCloud.EntryData]] = [:]

    func journal(_ id: String, title: String, entries: [NiruxCloud.EntryData]) -> CloudJournal {
        let line = NiruxCloud.Line(key: UUID()).after(.launched(keys: UUID())).after(.started(taskID: id))
        tasksByKey[line.key.uuidString.lowercased()] = id
        journals[id] = entries
        return CloudJournal(server: url, title: title, agent: .claude, line: line)
    }

    func phone() throws -> TaskList {
        let phone = NiruxCloud.PairedPhone(.init(server: url, device: "test", secret: "unused", token: token))
        let data = Data(#"{"token":"test","expiresAt":"2099-12-10T11:00:00.000Z"}"#.utf8)
        let bearer = try JSONDecoder().decode(NiruxCloud.DeviceToken.self, from: data)
        return TaskList(link: PhoneLink(phone, key: P256.Signing.PrivateKey(), token: bearer, transport: transport)) { _ in XCTFail("Unpaired") }
    }

    private func json(_ value: some Encodable) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }

    private func listing() throws -> [String: Any] {
        var tasks: [String: [String: Any]] = [:]
        for (id, entries) in journals {
            var row: [String: Any] = ["id": id, "title": id, "owner": "mac", "wanted": "mac", "agent": "claude"]
            for entry in entries {
                switch entry {
                case .role(let role): row["role"] = try role.map { try json($0) }
                case .space(let space): row["space"] = try json(space)
                case .status(let status): row["status"] = status
                default: break
                }
            }
            tasks[id] = row
        }
        let agents = profiles.map { profile in
            var row = profile
            row["source"] = "mac"
            let thread = row.removeValue(forKey: "thread") as? Bool
            guard let key = row.removeValue(forKey: "journal") as? String, let id = tasksByKey[key] else { return row }
            let space = (row["space"] as? [String: Any])?["id"] as? String
            if thread == true, row["cli"] as? String == "claude",
               let space, (tasks[id]?["space"] as? [String: Any])?["id"] as? String == space {
                row["taskId"] = id
            } else {
                tasks[id] = nil
            }
            return row
        }
        return ["tasks": Array(tasks.values), "agents": agents, "complete": tasks.count == journals.count]
    }

    var client: NiruxCloudClient { NiruxCloudClient(server: url, token: token, transport: transport) }
    var transport: NiruxCloudClient.Transport {
        { [self] request in try await answer(request) }
    }

    func connect(_ shell: NiruxShellView) {
        XCTAssertTrue(Persistence.updateSettings(liveLayout: shell.persistedState()) { $0.cloudServer = url.absoluteString })
        shell.sideEffects.cloudTransport = transport
        shell.sideEffects.cloudToken = { [token] _ in token }
        shell.cloudJournalCenter.server = (url, Date())
        shell.cloudJournalCenter.tokens[url] = (.success(token), Date())
        shell.sideEffects.pasteCloudAnswer = { _, _, _, _ in XCTFail("Unexpected answer") }
        shell.sideEffects.queueCodexMessage = { _, _ in XCTFail("Unexpected submission") }
    }

    private func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let body = try request.httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        func reply(_ value: Any) throws -> (Data, URLResponse) {
            (try JSONSerialization.data(withJSONObject: value), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        switch (request.httpMethod, url.path) {
        case ("GET", "/tasks"):
            XCTAssertEqual(url.query, "presence=1")
            return try reply(listing())
        case (_, _) where url.lastPathComponent == "journal":
            let id = url.deletingLastPathComponent().lastPathComponent
            var entries = try XCTUnwrap(journals[id])
            func entry(_ index: Int) throws -> [String: Any] {
                var fields = try XCTUnwrap(json(entries[index]) as? [String: Any])
                fields["seq"] = index + 1
                return fields
            }
            if request.httpMethod == "GET" {
                let after = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value.flatMap(Int.init))
                reads.append(after)
                return try reply(entries.indices.dropFirst(after).map(entry))
            }
            let data = try JSONSerialization.data(withJSONObject: XCTUnwrap(body?["data"]))
            let write = try JSONDecoder().decode(NiruxCloud.EntryData.self, from: data)
            writes[id, default: []].append(write)
            entries.append(write)
            journals[id] = entries
            let callback = beforeAcknowledging
            beforeAcknowledging = nil
            callback?()
            return try reply(entry(entries.count - 1))
        case ("GET", "/protocol"):
            checks += 1
            if offline { throw URLError(.notConnectedToInternet) }
            var features: [String: Any] = ["version": 7]
            if presence { features["agentPresence"] = 1 }
            if direct { features["directMessagesV1"] = true }
            return try reply(features)
        case ("PUT", _) where url.path.hasPrefix("/agents/"):
            XCTAssertTrue(presence)
            publications += 1
            profiles = try XCTUnwrap(body?["agents"] as? [[String: Any]])
            journalOnly = body?["journalOnly"] as? [String] ?? []
            return try reply(["revision": try XCTUnwrap(body?["revision"] as? Int)])
        default:
            XCTFail("Unexpected request to \(url.path)")
            throw URLError(.badURL)
        }
    }
}
