import AppKit
import NiruxCore
import XCTest
@testable import Nirux

/// Sessions a paired iPhone starts on this Mac: what the Mac offers, what it
/// takes, and that a lost answer or a crash never starts one twice.
@MainActor
final class CloudStartsFlowTests: XCTestCase {
    private let server = URL(string: "https://nirux.example.com")!

    func testLiveScreenConsentFollowsOnlyThisMacAndServer() throws {
        try withShell { harness, _ in
            let shell = harness.shell
            let app = NiruxApp()
            app.shell = shell
            app.claudeStatusLineStateReader = { .none }
            app.claudeStatusLineInstaller = { _ in }
            defer {
                app.settingsPanel?.close()
                app.shell = nil
            }
            app.showSettings(nil)
            app.settingsController?.select(.app("cloud"))
            let pane = try XCTUnwrap(app.settingsCloudPane)
            XCTAssertTrue(pane.liveBox.isHidden)
            shell.liveScreens.sessionAvailable = { true }
            let installation = UUID()
            shell.setLiveScreenInstallation(installation, for: server)
            XCTAssertFalse(pane.liveBox.isHidden)
            XCTAssertFalse(shell.liveScreenEnabled)
            XCTAssertEqual(pane.liveBox.state, .off)
            let center = NotificationCenter.default
            var enabled: [Bool] = []
            let note: @MainActor @Sendable () -> Void = { enabled.append(shell.liveScreenEnabled) }
            let observer = center.addObserver(forName: .liveScreenAvailabilityDidChange, object: shell, queue: .main) { _ in
                MainActor.assumeIsolated { note() }
            }
            defer { center.removeObserver(observer) }
            pane.liveBox.performClick(nil)
            XCTAssertTrue(shell.liveScreenEnabled)
            XCTAssertNil(Persistence.load()?.settings?.phonesStartOn)
            shell.noteAway(missing: [.screenUnlocked])
            XCTAssertEqual(enabled, [true, false])
            shell.noteAway(missing: [.appActive])
            XCTAssertEqual(enabled.last, true)
            pane.liveBox.performClick(nil)
            XCTAssertEqual(enabled.last, false)
            XCTAssertNil(Persistence.load()?.settings?.liveScreenConsent)
            pane.liveBox.performClick(nil)
            shell.setLiveScreenInstallation(UUID(), for: server)
            XCTAssertEqual(enabled.last, false)
            XCTAssertEqual(pane.liveBox.state, .off)
            pane.liveBox.performClick(nil)
            XCTAssertTrue(app.writeCloudServer(URL(string: "https://other.example.com")))
            XCTAssertEqual(enabled.last, false)
            XCTAssertTrue(pane.liveBox.isHidden)
            XCTAssertNil(Persistence.load()?.settings?.liveScreenConsent)
        }
    }

    func testTheSwitchForCopiesShowsWhereTheServerKeepsThem() throws {
        try withShell { harness, _ in
            let app = NiruxApp()
            app.shell = harness.shell
            app.claudeStatusLineStateReader = { .none }
            app.claudeStatusLineInstaller = { _ in }
            defer {
                app.settingsPanel?.close()
                app.shell = nil
            }
            app.showSettings(nil)
            app.settingsController?.select(.app("cloud"))
            let box = try XCTUnwrap(app.settingsCloudPane).copiesBox
            let copies = harness.shell.cloudJournalCenter.copies
            XCTAssertTrue(box.isHidden)
            copies.note(server, keepsCopiesOf: [.claude])
            XCTAssertFalse(box.isHidden)
            XCTAssertEqual(box.state, .off)
            box.performClick(nil)
            XCTAssertEqual(copies.server, server)
            XCTAssertEqual(Persistence.load()?.settings?.copiesLeftOn, server.absoluteString)

            let pane = try XCTUnwrap(app.settingsCloudPane)
            @MainActor func covers(_ agents: String) -> Bool { pane.copiesLabel.stringValue.hasPrefix("At each turn’s end, for the \(agents) sessions shared here:") }
            XCTAssertTrue(pane.copiesQuestion.isHiddenOrHasHiddenAncestor)
            copies.note(server, keepsCopiesOf: [.claude, .codex, .agy])
            XCTAssertTrue(covers("Claude"), "that yes named no others")
            XCTAssertFalse(pane.copiesQuestion.isHiddenOrHasHiddenAncestor)
            XCTAssertTrue(pane.copiesQuestion.stringValue.contains("Codex and Antigravity sessions stay on this Mac"))
            let other = try XCTUnwrap(URL(string: "https://other.example.com"))
            for used in [other, server] {
                XCTAssertTrue(app.writeCloudServer(server))
                harness.shell.offerCopies(on: server)
                XCTAssertNotNil(harness.shell.copiesOffer)
                XCTAssertTrue(app.writeCloudServer(used))
                harness.shell.withdrawStaleCopiesOffer()
                XCTAssertEqual(harness.shell.copiesOffer == nil, used == other, "about the server in use only")
            }
            pane.notNowButton.performClick(nil)
            XCTAssertTrue(pane.copiesQuestion.isHiddenOrHasHiddenAncestor)
            XCTAssertTrue(covers("Claude"))
            XCTAssertTrue(pane.copiesLabel.stringValue.hasSuffix("Codex and Antigravity sessions stay on this Mac: to include them, turn this off, then on."))
            harness.shell.withdrawStaleCopiesOffer()
            XCTAssertNil(harness.shell.copiesOffer, "answered in Settings")
            box.performClick(nil)
            XCTAssertNil(copies.server)
            XCTAssertTrue(covers("Claude, Codex and Antigravity"), "what the next yes names")
            box.performClick(nil)
            XCTAssertTrue(covers("Claude, Codex and Antigravity"))
            XCTAssertEqual(Persistence.load()?.settings?.copiesAnswers, ["codex": true, "agy": true])

            XCTAssertTrue(app.writeCloudServer(other))
            copies.note(other, keepsCopiesOf: [.claude])
            XCTAssertEqual(copies.setting(for: other)?.isOn, false, "another server asks again")
            copies.note(server, keepsCopiesOf: [])
            XCTAssertEqual(copies.setting(for: server)?.isOn, true, "to turn off while the server can’t be reached")
        }
    }

    func testTheSwitchOffSaysSoAndStartsNothing() throws {
        try withShell { harness, cloud in
            let space = try NewTaskFlowTests.anchoredSpace(harness)
            let before = harness.shell.workspaces.count
            harness.shell.cloudJournalCenter.showsAllSpaces = true
            cloud.queue(request(in: space.id))
            sync(harness, until: "the offer") { !cloud.offers.isEmpty }
            XCTAssertEqual(cloud.offers.last, ["on": false, "name": "Studio Mac"])
            XCTAssertEqual(cloud.takes, [])
            XCTAssertEqual(harness.shell.workspaces.count, before)
        }
    }

    func testTheSwitchOffersTheSharedSpacesOnly() throws {
        try withShell { harness, cloud in
            let folder = SpaceAnchor(kind: .folder(path: harness.home), name: "Notes", isDefault: false)
            let space = try NewTaskFlowTests.anchoredSpace(harness, also: [folder])
            _ = harness.shell.workspaceStore.createProfile(named: "Private", anchors: [], select: false)
            try share(space.id)
            let app = NiruxApp()
            app.shell = harness.shell
            app.claudeStatusLineStateReader = { .none }
            app.claudeStatusLineInstaller = { _ in }
            defer {
                app.settingsPanel?.close()
                app.shell = nil
            }
            app.showSettings(nil)
            app.settingsController?.select(.app("cloud"))
            let box = try XCTUnwrap(app.settingsCloudPane).startsBox
            XCTAssertEqual(box.state, .off)
            box.performClick(nil)
            sync(harness, until: "the offer") { cloud.offers.last?["on"] as? Bool == true }
            let spaces = try XCTUnwrap(cloud.offers.last?["spaces"] as? [NSDictionary])
            XCTAssertEqual(spaces.map { $0["name"] as? String }, ["Repo"])
            XCTAssertEqual((spaces[0]["places"] as? [NSDictionary])?.map { $0["name"] as? String }, [space.anchors[0].name, "Notes"])
            XCTAssertEqual(spaces[0]["agents"] as? [String], ["claude", "codex"])
            XCTAssertFalse(String(describing: spaces).contains(harness.repo), "a path left the Mac")
            XCTAssertEqual(Persistence.load()?.settings?.phonesStartOn, server.absoluteString)

            try share(space.id, false)
            box.performClick(nil)
            sync(harness, until: "the withdrawal, with no task shown") { cloud.offers.last?["on"] as? Bool == false }
            sync(harness, until: "nothing left to say there") { harness.shell.cloudJournalCenter.starts[self.server]?.pending == false }
            XCTAssertFalse(harness.shell.needsCloudStarts)

            box.performClick(nil)
            XCTAssertTrue(app.writeCloudServer(URL(string: "https://other.example.com")))
            XCTAssertEqual(harness.shell.cloudStartOffer(on: URL(string: "https://other.example.com")!).on, false, "another server asks again")
        }
    }

    func testOnlyAServerWithMachinesLearnsWhereToCloneTheRepositories() throws {
        try withShell { harness, cloud in
            try UIFlowHarness.git(["remote", "add", "origin", "https://me:secret@git.example.com/acme/web.git"], at: harness.repo)
            for branch in ["main", "next"] { try UIFlowHarness.git(["update-ref", "refs/remotes/origin/\(branch)", "HEAD"], at: harness.repo) }
            let folder = SpaceAnchor(kind: .folder(path: harness.home), name: "Notes", isDefault: false)
            let space = try NewTaskFlowTests.anchoredSpace(harness, also: [folder])
            let config = BoardConfig(repository: "acme/web", baseBranch: "next", requiredChecks: ["test"], postMergeWorkflow: .noWorkflow)
            XCTAssertNoThrow(try XCTUnwrap(BoardConfigStore(spaceID: space.id)).save(config).get())
            func repositories(_ offer: NSDictionary) -> [NSDictionary?]? {
                ((offer["spaces"] as? [NSDictionary])?.first?["places"] as? [NSDictionary])?.map { $0["repository"] as? NSDictionary }
            }
            try allow(harness.shell, space.id)
            sync(harness, until: "an older server's offer") { cloud.offers.last.flatMap(repositories) == [nil, nil] }

            let center = harness.shell.cloudJournalCenter
            @MainActor func offers(_ expected: [NSDictionary?], _ what: String) {
                center.starts[server]?.syncSoon()
                sync(harness, until: what) { cloud.offers.last.flatMap(repositories) == expected }
            }
            let known: [NSDictionary?] = [["url": "https://git.example.com/acme/web.git", "branch": "next"], nil]
            cloud.hasMachines = true
            center.recheck(server)
            offers(known, "the board's branch")

            center.startRepositories = StartRepositories()
            let relaunched = harness.shell.cloudStartOffer(on: server).spaces?.first?.places.map { $0.repository?.branch }
            XCTAssertEqual(relaunched, ["next", nil], "what the server knows, before git answers")

            cloud.hasMachines = false
            offers([nil, nil], "an offer the server rolled back takes")
        }
    }

    func testAMachineClonesWholeRepositoriesWithAnOrigin() throws {
        let root = try XCTUnwrap(FileManager.default.temporaryDirectory.path.realPath) + "/start-repositories-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try FileManager.default.createDirectory(atPath: repo + "/apps", withIntermediateDirectories: true)
        func read(_ folder: String) -> StartRepositories.Repository?? {
            StartRepositories.repository(at: .init(space: "space", folder: folder), anchors: [], stateDirectory: URL(fileURLWithPath: root))
        }
        XCTAssertEqual(read(repo), .none, "git has no answer")
        try UIFlowHarness.git(["init", "-q", "-b", "main"], at: repo)
        XCTAssertEqual(read(repo), .some(nil), "no origin")
        try UIFlowHarness.git(["-c", "user.name=T", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "First"], at: repo)
        try UIFlowHarness.git(["remote", "add", "origin", "git@github.com:acme/web.git"], at: repo)
        XCTAssertEqual(read(repo), .none, "never fetched: what the server knew stays")
        try UIFlowHarness.git(["update-ref", "refs/remotes/origin/main", "HEAD"], at: repo)
        XCTAssertEqual(read(repo), .init(url: "https://github.com/acme/web.git", branch: "main"))
        XCTAssertEqual(read(repo + "/apps"), .some(nil), "a folder of it")
        try UIFlowHarness.git(["remote", "set-url", "origin", root + "/elsewhere.git"], at: repo)
        XCTAssertEqual(read(repo), .some(nil), "an origin only this Mac reaches")
    }

    func testARequestStartsOneSessionBehindTheUsersAndItsTaskTakesItsID() throws {
        try withShell { harness, cloud in
            let shell = harness.shell
            let space = try NewTaskFlowTests.anchoredSpace(harness)
            try allow(shell, space.id)
            let other = shell.workspaceStore.createProfile(named: "Elsewhere", anchors: [], select: true)
            shell.addWorkspace(title: "Mine", profileID: other.id)
            let front = try XCTUnwrap(shell.activeWorkspace)
            let asked = request(in: space.id, place: try XCTUnwrap(shell.cloudStartOffer(on: server).spaces?.first?.places.first?.id))
            cloud.queue(asked)

            sync(harness, until: "the receipt") { cloud.ends[asked.id] == "started" }
            XCTAssertEqual(cloud.takes, [asked.id])
            let started = try XCTUnwrap(shell.workspaces.first { $0.id == asked.id.uuidString })
            XCTAssertEqual(started.profileID, space.id)
            XCTAssertEqual(started.title, "Renew the invoices")
            XCTAssertNotEqual(started.cwd.realPath, harness.repo.realPath, "a worktree of its own")
            XCTAssertTrue(shell.activeWorkspace === front, "it took the front")
            XCTAssertEqual(cloud.tasks, [], "shown before its agent is up")

            let worker = AgentStandIn()
            defer { worker.remove() }
            let column = try XCTUnwrap(started.columns.first)
            column.launch("exec /bin/zsh -fic " + worker.command().shellQuoted, agent: .claude)
            sync(harness, until: "its task") { cloud.tasks == [asked.id.uuidString.lowercased()] }

            shell.startStuckWatch()
            defer { shell.stopStuckWatch() }
            let due = try XCTUnwrap(shell.cloudStartsDue(now: Date()), "the background asks too")
            XCTAssertLessThanOrEqual(due.timeIntervalSinceNow, CloudStarts.pollInterval)

            cloud.queue(asked)
            shell.cloudJournalCenter.starts[server]?.syncSoon()
            let polls = cloud.offers.count
            sync(harness, until: "another poll") { cloud.offers.count > polls }
            XCTAssertEqual(shell.workspaces.filter { $0.title == started.title }.count, 1)
        }
    }

    func testASpaceWithoutRepositoryStartsInAFolderAndAGoneRepositoryIsRefused() throws {
        try withShell { harness, cloud in
            let shell = harness.shell
            let plain = shell.workspaceStore.createProfile(named: "Ideas", anchors: [], select: false)
            let gone = SpaceAnchor(kind: .gitRepository(commonDir: harness.home + "/gone/.git"), name: "gone", isDefault: true)
            let broken = shell.workspaceStore.createProfile(named: "Broken", anchors: [gone], select: false)
            try allow(shell, plain.id)
            try share(broken.id)
            let asked = request(in: plain.id)
            cloud.queue(asked)
            sync(harness, until: "the session") { cloud.ends[asked.id] == "started" }
            let started = try XCTUnwrap(shell.workspaces.first { $0.id == asked.id.uuidString })
            XCTAssertTrue(started.isFolderTask)

            shell.cloudJournalCenter.starts[server]?.syncSoon()
            let place = shell.cloudStartOffer(on: server).spaces?.first { $0.id == broken.id }?.places.first?.id
            let refused = request(in: broken.id, place: try XCTUnwrap(place))
            cloud.queue(refused)
            sync(harness, until: "the refusal") { cloud.ends[refused.id] == "refused" }
            XCTAssertTrue(cloud.details[refused.id]?.contains("gone") == true)
            XCTAssertFalse(shell.workspaces.contains { $0.id == refused.id.uuidString })
        }
    }

    func testASessionOpensInTheSpacePickedEvenWhenAnotherHasItsRepository() throws {
        try withShell { harness, cloud in
            _ = try NewTaskFlowTests.anchoredSpace(harness)
            let docs = SpaceAnchor(kind: .folder(path: harness.repo + "/docs"), name: "docs", isDefault: true)
            let writing = harness.shell.workspaceStore.createProfile(named: "Writing", anchors: [docs], select: false)
            let asked = try self.start(in: writing.id, harness, cloud)
            sync(harness, until: "the session") { cloud.ends[asked.id] == "started" }
            XCTAssertEqual(harness.shell.workspaces.first { $0.id == asked.id.uuidString }?.profileID, writing.id)
        }
    }

    func testARefusalKeepsTheMacsPathsToItself() throws {
        try withShell { harness, cloud in
            let file = harness.home + "/taken"
            try Data().write(to: URL(fileURLWithPath: file))
            XCTAssertTrue(Persistence.updateSettings(liveLayout: harness.shell.persistedState()) { $0.tasksFolder = file })
            let plain = harness.shell.workspaceStore.createProfile(named: "Ideas", anchors: [], select: false)
            let asked = try self.start(in: plain.id, harness, cloud)
            sync(harness, until: "the refusal") { cloud.ends[asked.id] == "refused" }
            XCTAssertEqual(cloud.details[asked.id], "Nirux couldn’t start the session on the Mac.")
            XCTAssertTrue(harness.phoneStartNotices.last?.contains("taken") == true, "the Mac says why")
        }
    }

    func testASessionOpenedWithoutItsRequestIsNoSuccess() throws {
        try withShell { harness, cloud in
            let folder = harness.repo + "/.claude-handover.md"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try Data().write(to: URL(fileURLWithPath: folder + "/kept"))
            try UIFlowHarness.git(["add", "-f", ".claude-handover.md"], at: harness.repo)
            try UIFlowHarness.git(["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "-m", "in the way"], at: harness.repo)
            let asked = try self.start(in: try NewTaskFlowTests.anchoredSpace(harness).id, harness, cloud)
            sync(harness, until: "the refusal") { cloud.ends[asked.id] == "refused" }
            XCTAssertTrue(cloud.details[asked.id]?.contains("without your request") == true)
            XCTAssertNil(harness.shell.window?.attachedSheet, "a sheet over the user's work")
        }
    }

    func testTurningTheSwitchOffStopsAStartStillBeingNamed() throws {
        try withShell { harness, cloud in
            let shell = harness.shell
            let center = shell.cloudJournalCenter
            shell.sideEffects.generateTaskNames = { _, _ in
                await MainActor.run { center.startsServer = nil }
                return nil
            }
            let asked = try self.start(in: try NewTaskFlowTests.anchoredSpace(harness).id, harness, cloud)
            sync(harness, until: "the refusal") { cloud.ends[asked.id] == "refused" }
            XCTAssertFalse(shell.workspaces.contains { $0.id == asked.id.uuidString })
        }
    }

    func testASessionWhoseAgentNeverComesUpShowsAsStopped() throws {
        try withShell { harness, cloud in
            let asked = try self.start(in: try NewTaskFlowTests.anchoredSpace(harness).id, harness, cloud)
            sync(harness, until: "the session") { cloud.ends[asked.id] == "started" }
            sync(harness, until: "its launch followed") { harness.shell.cloudJournalCenter.launching[asked.id] != nil }
            XCTAssertEqual(cloud.tasks, [])
            harness.shell.cloudJournalCenter.launchDelay = 0
            sync(harness, until: "its task, stopped") { cloud.statuses.last == "stopped" }
            XCTAssertEqual(cloud.tasks, [asked.id.uuidString.lowercased()])
        }
    }

    func testASetupScriptStillRunningIsALaunchUntilItsLimit() throws {
        try withShell { harness, _ in
            let shell = harness.shell
            shell.addWorkspace(title: "Invoices", cwd: harness.repo)
            let session = try XCTUnwrap(shell.workspaces.last)
            session.cloudJournal = CloudJournal(server: server, title: "Invoices", agent: .claude, line: .init(key: UUID()), cwd: harness.repo)
            let pty = try XCTUnwrap(session.columns.first?.pty)
            harness.waitUntil("the shell prompt") { pty.foregroundProcessName(snapshot: harness.shownReading()).map(Shell.isShell) == true }
            pty.sendRaw("sleep 600\r")
            harness.waitUntil("the script") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == "sleep" }
            shell.cloudJournalCenter.launchDelay = 1
            let later = Date().addingTimeInterval(600)
            XCTAssertTrue(shell.awaitsLaunch(session, snapshot: harness.shownReading(), now: later))
            XCTAssertFalse(shell.awaitsLaunch(session, snapshot: harness.shownReading(), now: later.addingTimeInterval(900)))
        }
    }

    func testAServerThatTurnsTheTokenDownOnceStillHearsTheWithdrawal() throws {
        try withShell { harness, cloud in
            let center = harness.shell.cloudJournalCenter
            try allow(harness.shell, try NewTaskFlowTests.anchoredSpace(harness).id)
            sync(harness, until: "the offer") { cloud.offers.last?["on"] as? Bool == true }
            let app = NiruxApp()
            app.shell = harness.shell
            defer { app.shell = nil }
            cloud.refusesAccess = true
            XCTAssertTrue(app.writeCloudServer(nil))
            sync(harness, until: "the refusal") { center.turnedDown[self.server] != nil }
            cloud.refusesAccess = false
            center.turnedDown[server]?.until = .distantPast
            center.starts[server]?.syncSoon()
            sync(harness, until: "the withdrawal") { cloud.offers.last?["on"] as? Bool == false }
        }
    }

    func testAServerLeftBeforeItsFirstExchangeHearsTheWithdrawal() throws {
        try withShell { harness, cloud in
            let center = harness.shell.cloudJournalCenter
            try allow(harness.shell, try NewTaskFlowTests.anchoredSpace(harness).id)
            sync(harness, until: "the offer") { cloud.offers.last?["on"] as? Bool == true && center.starts[self.server]?.pending == true }
            center.starts[server] = try CloudStarts(server: server)
            let app = NiruxApp()
            app.shell = harness.shell
            defer { app.shell = nil }
            XCTAssertTrue(app.writeCloudServer(nil))
            sync(harness, until: "the withdrawal") { cloud.offers.last?["on"] as? Bool == false }
        }
    }

    func testOnlyTheAgentsOnThisMacAreOffered() throws {
        try withShell { harness, _ in
            let shell = harness.shell
            let space = try NewTaskFlowTests.anchoredSpace(harness)
            try allow(shell, space.id)
            shell.changeSpaceDefaults(spaceID: space.id) { $0.environment = [.init(name: "PATH", value: "/only/here")] }
            shell.sideEffects.taskExecutable = { agent, environment in agent == .codex && environment["PATH"] == "/only/here" ? "/only/here/codex" : nil }
            XCTAssertEqual(shell.cloudStartOffer(on: server).spaces?.map(\.agents), [[.codex]])
            shell.sideEffects.taskExecutable = { _, _ in nil }
            XCTAssertEqual(shell.cloudStartOffer(on: server).spaces, [])
        }
    }

    func testAnotherServerWithdrawsTheOfferFromTheFirst() throws {
        try withShell { harness, cloud in
            try allow(harness.shell, try NewTaskFlowTests.anchoredSpace(harness).id)
            sync(harness, until: "the offer") { cloud.offers.last?["on"] as? Bool == true }
            let app = NiruxApp()
            app.shell = harness.shell
            defer { app.shell = nil }
            app.noteCloudCheck(CloudCheck(server: server, outcome: "Connected"))
            XCTAssertTrue(app.writeCloudServer(nil))
            sync(harness, until: "the withdrawal, its token forgotten") { cloud.offers.last?["on"] as? Bool == false }
            sync(harness, until: "nothing left to say there") { harness.shell.cloudJournalCenter.starts[self.server]?.pending == false }
            XCTAssertFalse(harness.shell.needsCloudStarts)
        }
    }

    func testAServerLeftDuringAStartHearsHowItEnded() throws {
        try withShell { harness, cloud in
            let shell = harness.shell
            let app = NiruxApp()
            app.shell = shell
            defer { app.shell = nil }
            let leave = { @MainActor [weak app] in _ = app?.writeCloudServer(nil) }
            shell.sideEffects.generateTaskNames = { _, _ in
                await leave()
                return nil
            }
            let asked = try self.start(in: try NewTaskFlowTests.anchoredSpace(harness).id, harness, cloud)
            sync(harness, until: "the refusal") { cloud.ends[asked.id] == "refused" }
            sync(harness, until: "the withdrawal") { cloud.offers.last?["on"] as? Bool == false }
            XCTAssertFalse(shell.workspaces.contains { $0.id == asked.id.uuidString })
        }
    }

    func testTurningTheSwitchOffDuringTheFetchMakesNoWorktree() throws {
        try withShell { harness, cloud in
            let shell = harness.shell
            let gate = harness.root + "/fetching"
            let helper = harness.root + "/wait.sh"
            try "#!/bin/sh\ntouch \(gate)\nwhile [ -e \(gate) ]; do sleep 0.05; done\nexit 1\n".write(toFile: helper, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper)
            try UIFlowHarness.git(["remote", "add", "origin", harness.repo + "/.git"], at: harness.repo)
            try UIFlowHarness.git(["config", "remote.origin.uploadpack", helper], at: harness.repo)
            try UIFlowHarness.git(["update-ref", "refs/remotes/origin/main", "HEAD"], at: harness.repo)
            let asked = try self.start(in: try NewTaskFlowTests.anchoredSpace(harness).id, harness, cloud)
            sync(harness, until: "the fetch") { FileManager.default.fileExists(atPath: gate) }
            shell.cloudJournalCenter.startsServer = nil
            try FileManager.default.removeItem(atPath: gate)
            sync(harness, until: "the refusal") { cloud.ends[asked.id] == "refused" }
            XCTAssertEqual(cloud.details[asked.id], "This Mac no longer starts sessions there.")
            XCTAssertEqual(harness.phoneStartNotices, [])
            XCTAssertFalse(try UIFlowHarness.git(["worktree", "list"], at: harness.repo).contains("invoices"))
        }
    }

    func testAFailedFetchStartsFromTheLastOneAndTheMacSaysSo() throws {
        try withShell { harness, cloud in
            try UIFlowHarness.git(["remote", "add", "origin", harness.root + "/missing.git"], at: harness.repo)
            try UIFlowHarness.git(["update-ref", "refs/remotes/origin/main", "HEAD"], at: harness.repo)
            let asked = try self.start(in: try NewTaskFlowTests.anchoredSpace(harness).id, harness, cloud)
            sync(harness, until: "the session") { cloud.ends[asked.id] == "started" }
            XCTAssertEqual(harness.phoneStartNotices.count, 1)
            XCTAssertTrue(harness.phoneStartNotices.last?.contains("origin/main") == true)
        }
    }

    func testAServerFromBeforeStartsGetsNone() throws {
        try withShell { harness, cloud in
            cloud.supports = false
            let space = try NewTaskFlowTests.anchoredSpace(harness)
            try allow(harness.shell, space.id)
            sync(harness, until: "the protocol") { harness.shell.cloudJournalCenter.protocols[self.server] != nil }
            sync(harness, until: "a heartbeat after") { true }
            XCTAssertFalse(cloud.requests.contains { $0.hasSuffix("/starts/mac") })
        }
    }

    // MARK: - Lost answers and crashes

    func testALostGrantStartsNothing() async throws {
        let (cloud, starts, asked) = try granting()
        cloud.losesGrants = true
        var begun = 0
        let shell = shell { _ in begun += 1; return .started }
        try await exchange(starts, cloud, shell) { cloud.takes == [asked.id] }
        cloud.losesGrants = false
        try await exchange(starts, cloud, shell) { cloud.ends[asked.id] == "refused" }
        XCTAssertEqual(begun, 0)
    }

    func testACrashOnceBegunNeverBeginsAgain() async throws {
        for opened in [true, false] {
            let (cloud, starts, asked) = try granting()
            var begun = 0
            let crashing = shell { _ in
                begun += 1
                return await withCheckedContinuation { self.crashed.append($0) }
            }
            try await exchange(starts, cloud, crashing) { begun == 1 }
            let relaunched = try CloudStarts(server: server)
            relaunched.supported = true
            XCTAssertTrue(relaunched.pending)
            let after = shell(opened: opened) { _ in begun += 1; return .started }
            try await exchange(relaunched, cloud, after) { cloud.ends[asked.id] != nil }
            XCTAssertEqual(cloud.ends[asked.id], opened ? "started" : "uncertain")
            XCTAssertEqual(begun, 1)
        }
    }

    func testAReceiptTheServerMissedGoesAgainAfterARelaunch() async throws {
        let (cloud, starts, asked) = try granting()
        cloud.losesEnds = true
        var begun = 0
        let shell = shell { _ in begun += 1; return .refused("No disk\u{7}") }
        try await exchange(starts, cloud, shell) { cloud.lostEnds > 0 }
        cloud.losesEnds = false
        let relaunched = try CloudStarts(server: server)
        relaunched.supported = true
        try await exchange(relaunched, cloud, shell) { cloud.ends[asked.id] == "refused" }
        XCTAssertEqual(cloud.details[asked.id], "No disk")
        XCTAssertEqual(begun, 1)
    }

    func testEachOfferGoesUnderAHigherRevisionEvenWithoutTheLedger() async throws {
        let (cloud, starts, _) = try granting()
        cloud.dropQueue()
        let on = shell { _ in .started }
        try await exchange(starts, cloud, on) { cloud.revisions.count > 1 }
        XCTAssertEqual(Set(cloud.revisions).count, 1, "the same offer")
        let last = try XCTUnwrap(cloud.revisions.last)
        try FileManager.default.removeItem(at: Persistence.stateDirectory.appendingPathComponent("CloudStarts"))
        let fresh = try CloudStarts(server: server)
        fresh.supported = true
        try await exchange(fresh, cloud, on) { cloud.revisions.contains { $0 > last } }
    }

    func testAStartEndingWhileAnotherIsReportedKeepsItsOwnEnd() async throws {
        let (cloud, starts, first) = try granting()
        let second = request(in: "space")
        var released: Set<UUID> = []
        let shell = shell { asked in
            while !released.contains(asked.id) { await Task.yield() }
            return .started
        }
        try await exchange(starts, cloud, shell) { cloud.takes == [first.id] }
        cloud.queue(second)
        let file = Persistence.stateDirectory.appendingPathComponent("CloudStarts/" + CloudTask.digest(server.absoluteString))
        func ended(_ count: Int) async {
            while ((try? String(contentsOf: file, encoding: .utf8)) ?? "").components(separatedBy: "ended").count - 1 < count { await Task.yield() }
        }
        cloud.hold = { type in
            if type == "poll", released.isEmpty {
                released = [first.id]
                await ended(1)
            } else if type == "finish", released.count == 1 {
                while cloud.takes.count < 2 { await Task.yield() }
                released.insert(second.id)
                await ended(2)
            }
        }
        try await exchange(starts, cloud, shell) { cloud.ends.count == 2 }
        XCTAssertEqual(cloud.ends, [first.id: "started", second.id: "started"])
    }

    func testADamagedLedgerStartsOver() async throws {
        let (cloud, _, asked) = try granting()
        let folder = Persistence.stateDirectory.appendingPathComponent("CloudStarts")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: folder.appendingPathComponent(CloudTask.digest(server.absoluteString)))
        let starts = try CloudStarts(server: server)
        starts.supported = true
        try await exchange(starts, cloud, shell { _ in .started }) { cloud.ends[asked.id] == "started" }
    }

    func testALedgerFromABackupOffersAgain() async throws {
        let (cloud, starts, _) = try granting()
        cloud.dropQueue()
        let on = shell { _ in .started }
        try await exchange(starts, cloud, on) { !cloud.revisions.isEmpty }
        let folder = Persistence.stateDirectory.appendingPathComponent("CloudStarts")
        let backup = try temporaryFolder().appendingPathComponent("CloudStarts")
        try FileManager.default.copyItem(at: folder, to: backup)
        let off = CloudStarts.Shell(offer: { .init(name: "Mac", spaces: nil) }, opened: { _ in false }, start: { _ in .started }, synced: { _ in })
        try await exchange(starts, cloud, off) { cloud.offers.last?["on"] as? Bool == false }
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.copyItem(at: backup, to: folder)
        let restored = try CloudStarts(server: server)
        restored.supported = true
        let held = try XCTUnwrap(cloud.revisions.last)
        try await exchange(restored, cloud, on) { cloud.offers.last?["on"] as? Bool == true }
        XCTAssertGreaterThan(try XCTUnwrap(cloud.revisions.last), held)
        XCTAssertGreaterThan(cloud.turnedDown, 0)
    }

    func testASwitchTurnedOnDuringAPollIsToldNext() async throws {
        let (cloud, starts, _) = try granting()
        cloud.dropQueue()
        var isOn = false
        cloud.onPoll = { isOn = true }
        let client = client(cloud)
        let shell = CloudStarts.Shell(
            offer: { .init(name: "Mac", spaces: isOn ? [] : nil) }, opened: { _ in false }, start: { _ in .started }, synced: { _ in }
        )
        try await waitUntil("the switch on") {
            starts.sync(client, secret: "secret", now: Date(), retry: 0, shell: shell)
            return cloud.offers.last?["on"] as? Bool == true
        }
    }

    private var crashed: [CheckedContinuation<NiruxCloud.StartEnd, Never>] = []

    override func tearDown() async throws {
        crashed.forEach { $0.resume(returning: .uncertain) }
        crashed = []
    }

    private func granting() throws -> (StartCloud, CloudStarts, NiruxCloud.StartRequest) {
        useStateFolder(try temporaryFolder().path)
        let cloud = StartCloud()
        let asked = request(in: "space")
        cloud.queue(asked)
        let starts = try CloudStarts(server: server)
        starts.supported = true
        return (cloud, starts, asked)
    }

    private func shell(
        opened: Bool = false, start: @escaping @MainActor (NiruxCloud.StartRequest) async -> NiruxCloud.StartEnd
    ) -> CloudStarts.Shell {
        let space = NiruxCloud.StartOffer.Space(.init(id: "space", name: "Space", order: 0), places: [], agents: [.claude])
        return .init(offer: { .init(name: "Mac", spaces: [space]) }, opened: { _ in opened }, start: start, synced: { _ in })
    }

    private func exchange(_ starts: CloudStarts, _ cloud: StartCloud, _ shell: CloudStarts.Shell, until done: @escaping @MainActor () -> Bool) async throws {
        let client = client(cloud)
        try await waitUntil("the exchange") {
            starts.syncSoon()
            starts.sync(client, secret: "secret", now: Date(), retry: 0, shell: shell)
            return done()
        }
    }

    // MARK: - Fixtures

    private func request(in space: String, place: String? = nil) -> NiruxCloud.StartRequest {
        .init(id: UUID(), source: "source", space: space, place: place, agent: .claude, text: "Renew the invoices")
    }

    private func client(_ cloud: StartCloud) -> NiruxCloudClient {
        NiruxCloudClient(server: server, token: .init(clientID: "id", clientSecret: "secret"), transport: { request in
            let type = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["type"] as? String
            await cloud.hold(type ?? "")
            return try await MainActor.run { try cloud.answer(request) }
        })
    }

    private func share(_ space: String, _ on: Bool = true) throws {
        let store = try XCTUnwrap(SpaceDefaultsStore(spaceID: space))
        var defaults = store.load().defaults
        defaults.cloudJournal = on ? true : nil
        _ = try store.save(defaults).get()
    }

    /// A request for `space`, whose sharing lets iPhones start there.
    private func start(in space: String, _ harness: UIFlowHarness, _ cloud: StartCloud) throws -> NiruxCloud.StartRequest {
        try allow(harness.shell, space)
        let asked = request(in: space, place: harness.shell.cloudStartOffer(on: server).spaces?.first?.places.first?.id)
        cloud.queue(asked)
        return asked
    }

    private func allow(_ shell: NiruxShellView, _ space: String) throws {
        try share(space)
        shell.cloudJournalCenter.startsServer = server
        shell.cloudJournalCenter.server = (server, Date())
    }

    private func withShell(_ body: (UIFlowHarness, StartCloud) throws -> Void) throws {
        try UIFlowHarness.run { harness in
            addTeardownBlock { @MainActor in AgentHookCenter.shared.journalsFinalMessages = false }
            let cloud = StartCloud()
            XCTAssertTrue(Persistence.updateSettings(liveLayout: harness.shell.persistedState()) { $0.cloudServer = self.server.absoluteString })
            harness.shell.sideEffects.cloudToken = { _ in NiruxCloud.ServiceToken(clientID: "id", clientSecret: "secret") }
            harness.shell.sideEffects.cloudTransport = { request in try await MainActor.run { try cloud.answer(request) } }
            try body(harness, cloud)
        }
    }

    private func sync(_ harness: UIFlowHarness, until what: String, _ done: @escaping @MainActor () -> Bool) {
        harness.waitUntil(what, timeout: .gitWork) {
            harness.shell.updateSidebar()
            harness.shell.syncCloudJournals(snapshot: harness.shownReading())
            return done()
        }
    }
}

/// nirux-cloud's POST /starts/mac, in memory: it gives a request once.
@MainActor
private final class StartCloud {
    var supports = true
    var hasMachines = false
    var refusesAccess = false
    var losesGrants = false
    var losesEnds = false
    private(set) var lostEnds = 0
    private(set) var turnedDown = 0
    private(set) var statuses: [String] = []
    var onPoll: () -> Void = {}
    /// Before each answer, with what was asked.
    var hold: @MainActor (_ type: String) async -> Void = { _ in }
    private(set) var offers: [NSDictionary] = []
    private(set) var revisions: [Int] = []
    private(set) var takes: [UUID] = []
    private(set) var ends: [UUID: String] = [:]
    private(set) var details: [UUID: String] = [:]
    private(set) var tasks: [String] = []
    private(set) var requests: [String] = []
    private var waiting: [NiruxCloud.StartRequest] = []

    func queue(_ request: NiruxCloud.StartRequest) { waiting.append(request) }
    func dropQueue() { waiting = [] }

    func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        requests.append("\(request.httpMethod ?? "GET") \(url.path)")
        let body = try request.httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        func reply(_ object: Any, _ status: Int = 200) throws -> (Data, URLResponse) {
            (try JSONSerialization.data(withJSONObject: object), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        if refusesAccess {
            return (Data("Forbidden".utf8), HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)!)
        }
        switch url.path {
        case "/protocol":
            return try reply(["version": 7, "macStartsV1": supports, "machinesV1": hasMachines] as [String: Any])
        case "/starts/mac":
            XCTAssertNotNil(request.value(forHTTPHeaderField: "X-Nirux-Source"))
            return try answerMac(body, reply)
        case "/tasks" where request.httpMethod == "POST":
            tasks.append(try XCTUnwrap(body["key"] as? String))
            return try reply(["task": ["id": "task_1"]], 201)
        case "/tasks/task_1/journal" where request.httpMethod == "POST":
            if let entry = body["data"] as? [String: Any], let status = (entry["data"] as? [String: Any])?["status"] as? String { statuses.append(status) }
            return try reply(["seq": 1, "type": "task.status", "data": ["status": "idle"]])
        default:
            return try reply([])
        }
    }

    private func answerMac(_ body: [String: Any], _ reply: (Any, Int) throws -> (Data, URLResponse)) throws -> (Data, URLResponse) {
        switch body["type"] as? String {
        case "poll":
            let offer = try XCTUnwrap(body["offer"] as? NSDictionary)
            let revision = try XCTUnwrap(body["revision"] as? Int)
            guard revision >= revisions.last ?? 0 else {
                turnedDown += 1
                return try reply(["error": "this start is not available"], 409)
            }
            if !hasMachines, String(describing: offer).contains("repository") { return try reply(["error": "invalid answer"], 400) }
            offers.append(offer)
            revisions.append(revision)
            onPoll()
            guard let head = waiting.first else { return try reply([:] as [String: Any], 200) }
            return try reply(["head": JSONSerialization.jsonObject(with: JSONEncoder().encode(head))], 200)
        case "take":
            let id = try id(body)
            guard waiting.contains(where: { $0.id == id }), !takes.contains(id) else { return try reply(["error": "gone"], 409) }
            waiting.removeAll { $0.id == id }
            takes.append(id)
            if losesGrants { throw URLError(.networkConnectionLost) }
            return try reply(["granted": true], 200)
        case "finish":
            if losesEnds {
                lostEnds += 1
                throw URLError(.networkConnectionLost)
            }
            let id = try id(body)
            ends[id] = body["state"] as? String
            details[id] = body["detail"] as? String
            return try reply([:] as [String: Any], 200)
        default:
            throw URLError(.badURL)
        }
    }

    private func id(_ body: [String: Any]) throws -> UUID { try XCTUnwrap((body["id"] as? String).flatMap(UUID.init)) }
}
