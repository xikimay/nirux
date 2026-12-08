import XCTest
@testable import Nirux

/// Smoke tests for the Codable types backing Persistence. The actual
/// file I/O is tied to ~/Library/Application Support/nirux so we exercise
/// the encode/decode round-trip directly instead of routing through the
/// on-disk store.
final class PersistedStateCodingTests: XCTestCase {

    func testBrowserIsolationRoundTripsOnlyWhenEnabled() throws {
        let legacy = Data(#"{"widthPreset":0.5,"cwd":"/tmp","columnType":"webView","webViewURL":"http://localhost"}"#.utf8)
        var column = try JSONDecoder().decode(PersistedColumn.self, from: legacy)
        XCTAssertNil(column.isIsolatedBrowser)
        for flag in [nil, false, true] as [Bool?] {
            column.isIsolatedBrowser = flag
            let data = try JSONEncoder().encode(column)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(json["columnType"] as? String, "webView")
            if flag == true {
                XCTAssertEqual(json["isIsolatedBrowser"] as? Bool, true)
            } else {
                XCTAssertNil(json["isIsolatedBrowser"])
            }
            let restored = try JSONDecoder().decode(PersistedColumn.self, from: data)
            XCTAssertEqual(restored.isIsolatedBrowser, flag == true ? true : nil)
        }
    }

    func testPersistenceSaveReportsWriteFailure() throws {
        let invalidDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("nirux-persistence-\(UUID().uuidString)")
        try Data("not a directory".utf8).write(to: invalidDirectory)
        let previousDirectory = ProcessInfo.processInfo.environment["NIRUX_STATE_DIR"]
        setenv("NIRUX_STATE_DIR", invalidDirectory.path, 1)
        defer {
            if let previousDirectory {
                setenv("NIRUX_STATE_DIR", previousDirectory, 1)
            } else {
                unsetenv("NIRUX_STATE_DIR")
            }
            try? FileManager.default.removeItem(at: invalidDirectory)
        }

        let state = PersistedState(workspaces: [], activeWorkspaceIndex: 0)

        XCTAssertFalse(Persistence.save(state))
    }

    func testStoredStateDetectionIgnoresNonStateFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("nirux-stored-state-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previousDirectory = ProcessInfo.processInfo.environment["NIRUX_STATE_DIR"]
        setenv("NIRUX_STATE_DIR", directory.path, 1)
        defer {
            if let previousDirectory {
                setenv("NIRUX_STATE_DIR", previousDirectory, 1)
            } else {
                unsetenv("NIRUX_STATE_DIR")
            }
            try? FileManager.default.removeItem(at: directory)
        }

        XCTAssertFalse(Persistence.hasStoredState, "empty directory: fresh install")
        for name in ["hook-events.jsonl", "state.tmp-1234.json", "activity.json"] {
            try Data("{}".utf8).write(to: directory.appendingPathComponent(name))
        }
        XCTAssertFalse(Persistence.hasStoredState)

        try Data("not json".utf8).write(to: directory.appendingPathComponent("state.backup.3.json"))
        XCTAssertTrue(Persistence.hasStoredState, "a recovery copy counts, readable or not")
        XCTAssertNil(Persistence.load(), "nothing loads, so the checklist must not treat this as fresh")
    }

    func testPersistedStateRoundTripsThroughJSON() throws {
        let original = PersistedState(
            workspaces: [
                PersistedWorkspace(
                    id: "workspace-main",
                    title: "main",
                    cwd: "/tmp/project",
                    columns: [
                        PersistedColumn(
                            widthPreset: 0.5, cwd: "/tmp/project",
                            columnType: .terminal, webViewURL: nil,
                            claudeLaunchMode: nil, codexLaunchMode: nil
                        ),
                        PersistedColumn(
                            widthPreset: 0.5, cwd: "/tmp/project",
                            columnType: .claudeCode, webViewURL: nil,
                            claudeLaunchMode: .skipPermissions, codexLaunchMode: nil
                        ),
                        PersistedColumn(
                            widthPreset: 0.5, cwd: "/tmp/project",
                            columnType: .codex, webViewURL: nil,
                            claudeLaunchMode: nil, codexLaunchMode: .fullAuto,
                            codexSessionID: "01999999-1111-7222-8333-444444444444"
                        )
                    ],
                    focusedColumnIndex: 1
                )
            ],
            activeWorkspaceIndex: 0,
            settings: PersistedSettings(
                claudeLaunchMode: .acceptEdits,
                claudeNoFlicker: false,
                codexLaunchMode: .readOnly, agyLaunchMode: .acceptEdits
            ),
            activeWorkspaceID: "workspace-main"
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(PersistedState.self, from: data)

        XCTAssertEqual(decoded.workspaces.count, 1)
        XCTAssertEqual(decoded.workspaces[0].id, "workspace-main")
        XCTAssertEqual(decoded.workspaces[0].title, "main")
        XCTAssertEqual(decoded.workspaces[0].focusedColumnIndex, 1)
        XCTAssertEqual(decoded.workspaces[0].columns.count, 3)
        XCTAssertEqual(decoded.workspaces[0].columns[1].columnType, .claudeCode)
        XCTAssertEqual(decoded.workspaces[0].columns[1].claudeLaunchMode, .skipPermissions)
        XCTAssertEqual(decoded.workspaces[0].columns[2].codexLaunchMode, .fullAuto)
        XCTAssertEqual(
            decoded.workspaces[0].columns[2].codexSessionID,
            "01999999-1111-7222-8333-444444444444"
        )
        XCTAssertEqual(decoded.settings?.claudeLaunchMode, .acceptEdits)
        XCTAssertEqual(decoded.settings?.codexLaunchMode, .readOnly)
        XCTAssertEqual(decoded.settings?.agyLaunchMode, .acceptEdits)
        XCTAssertEqual(decoded.settings?.claudeNoFlicker, false)
        XCTAssertEqual(decoded.settings?.missionHandoffsEnabled, true)
        XCTAssertEqual(decoded.activeWorkspaceID, "workspace-main")
    }

    func testWorkspaceProfileStateRoundTripsThroughJSON() throws {
        let profile = WorkspaceProfile(id: "repo-a", name: "repo-a", colorHex: "#9ECE6A")
        let original = PersistedState(
            workspaces: [
                PersistedWorkspace(
                    id: "workspace-feature",
                    title: "feature",
                    cwd: "/tmp/repo-a",
                    columns: [
                        PersistedColumn(
                            widthPreset: 0.5, cwd: "/tmp/repo-a",
                            columnType: .terminal, webViewURL: nil,
                            claudeLaunchMode: nil, codexLaunchMode: nil
                        )
                    ],
                    focusedColumnIndex: 0,
                    profileID: profile.id,
                    isInactive: true
                )
            ],
            activeWorkspaceIndex: 0,
            settings: nil,
            workspaceProfiles: [WorkspaceProfile.defaultProfile, profile],
            activeProfileID: profile.id,
            activeWorkspaceID: "workspace-feature"
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(PersistedState.self, from: data)

        XCTAssertEqual(decoded.workspaceProfiles, [WorkspaceProfile.defaultProfile, profile])
        XCTAssertEqual(decoded.activeProfileID, profile.id)
        XCTAssertEqual(decoded.activeWorkspaceID, "workspace-feature")
        XCTAssertEqual(decoded.workspaces[0].id, "workspace-feature")
        XCTAssertEqual(decoded.workspaces[0].profileID, profile.id)
        XCTAssertEqual(decoded.workspaces[0].isInactive, true)
    }

    func testLegacyWorkspaceWithoutProfileFieldsDecodesAsActiveDefaultProfile() throws {
        let json = Data("""
        {
          "title": "main",
          "cwd": "/tmp/project",
          "columns": [
            {
              "widthPreset": 0.5,
              "cwd": "/tmp/project",
              "columnType": "terminal",
              "webViewURL": null
            }
          ],
          "focusedColumnIndex": 0
        }
        """.utf8)

        let decoded = try JSONDecoder().decode(PersistedWorkspace.self, from: json)

        XCTAssertNil(decoded.id)
        XCTAssertNil(decoded.profileID)
        XCTAssertEqual(decoded.isInactive, false)
        XCTAssertNil(decoded.purpose)
        XCTAssertNil(decoded.phase)
        XCTAssertNil(decoded.lastSummary)
        XCTAssertFalse(decoded.lastSummaryIsManual)
        XCTAssertNil(decoded.lastActivityAt)
        XCTAssertNil(decoded.nextStep)
        XCTAssertNil(decoded.blocker)
        XCTAssertFalse(decoded.nextStepIsFromLead, "written before the Lead: the user's")
    }

    func testWorkspaceContextRoundTripsThroughJSON() throws {
        let original = PersistedWorkspace(
            id: "workspace-context",
            title: "workspace context",
            cwd: "/tmp/project",
            columns: [
                PersistedColumn(
                    widthPreset: 0.5, cwd: "/tmp/project",
                    columnType: .terminal, webViewURL: nil,
                    claudeLaunchMode: nil, codexLaunchMode: nil
                )
            ],
            focusedColumnIndex: 0,
            purpose: "Make workspaces self-explanatory",
            phase: .review,
            lastSummary: "Context panel is ready for review.",
            lastSummaryIsManual: true,
            lastActivityAt: 1_725_000_000,
            nextStep: "Run the test suite",
            blocker: "Waiting on design feedback",
            nextStepIsFromLead: true
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(PersistedWorkspace.self, from: data)

        XCTAssertEqual(decoded.purpose, original.purpose)
        XCTAssertEqual(decoded.phase, .review)
        XCTAssertEqual(decoded.lastSummary, original.lastSummary)
        XCTAssertTrue(decoded.lastSummaryIsManual)
        XCTAssertEqual(decoded.lastActivityAt, original.lastActivityAt)
        XCTAssertEqual(decoded.nextStep, original.nextStep)
        XCTAssertEqual(decoded.blocker, original.blocker)
        XCTAssertTrue(decoded.nextStepIsFromLead)
        XCTAssertFalse(decoded.blockerIsFromLead)
    }

    /// Use Chrome and read-only are written only for a task that has them; a
    /// file without them reads off.
    func testUseChromeIsSavedOnlyWhenOn() throws {
        let chrome = PersistedWorkspace(title: "Upload the next video", cwd: "/tmp", columns: [], focusedColumnIndex: 0, usesChrome: true, readOnly: true)
        let decoded = try JSONDecoder().decode(PersistedWorkspace.self, from: JSONEncoder().encode(chrome))
        XCTAssertTrue(decoded.usesChrome && decoded.readOnly)
        let plain = try JSONEncoder().encode(PersistedWorkspace(title: "plain", cwd: "/tmp", columns: [], focusedColumnIndex: 0))
        XCTAssertFalse(try XCTUnwrap(String(data: plain, encoding: .utf8)).contains("usesChrome"))
        XCTAssertFalse(try XCTUnwrap(String(data: plain, encoding: .utf8)).contains("readOnly"))
        XCTAssertFalse(try JSONDecoder().decode(PersistedWorkspace.self, from: plain).usesChrome)
    }

    /// A task's effort is written only when it has one; a level this build
    /// doesn't know reads as none, and the workspace stays.
    func testEffortIsSavedOnlyWhenSet() throws {
        let quick = PersistedWorkspace(title: "Rename a flag", cwd: "/tmp", columns: [], focusedColumnIndex: 0, effort: .low)
        let saved = try XCTUnwrap(String(data: JSONEncoder().encode(quick), encoding: .utf8))
        XCTAssertEqual(try JSONDecoder().decode(PersistedWorkspace.self, from: Data(saved.utf8)).effort, .low)
        let plain = try JSONEncoder().encode(PersistedWorkspace(title: "plain", cwd: "/tmp", columns: [], focusedColumnIndex: 0))
        XCTAssertFalse(try XCTUnwrap(String(data: plain, encoding: .utf8)).contains("effort"))
        let later = saved.replacingOccurrences(of: "\"low\"", with: "\"extreme\"")
        XCTAssertNotEqual(later, saved)
        let read = try JSONDecoder().decode(PersistedWorkspace.self, from: Data(later.utf8))
        XCTAssertNil(read.effort)
        XCTAssertEqual(read.title, "Rename a flag")
    }

    /// A task kept as an agent stays one across launches, with its
    /// character; both are written only for one, so a build before them
    /// lists the others as ever.
    func testAKeptTaskIsSavedOnlyWhileKept() throws {
        let character = AgentCharacter(shape: .drop, light: .mint)
        let kept = PersistedWorkspace(title: "Notes", cwd: "/tmp", columns: [], focusedColumnIndex: 0, isResident: true, character: character)
        let read = try JSONDecoder().decode(PersistedWorkspace.self, from: JSONEncoder().encode(kept))
        XCTAssertTrue(read.isResident)
        XCTAssertEqual(read.character, character)
        // A shape only a later build draws: the task is read all the same, its character drawn again at launch.
        var later = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(kept)) as? [String: Any])
        later["character"] = ["shape": "comet", "light": "mint"]
        let unknown = try JSONDecoder().decode(PersistedWorkspace.self, from: JSONSerialization.data(withJSONObject: later))
        XCTAssertTrue(unknown.isResident)
        XCTAssertNil(unknown.character)
        let plain = try JSONEncoder().encode(PersistedWorkspace(title: "plain", cwd: "/tmp", columns: [], focusedColumnIndex: 0))
        XCTAssertFalse(try XCTUnwrap(String(data: plain, encoding: .utf8)).contains("isResident"))
        XCTAssertFalse(try XCTUnwrap(String(data: plain, encoding: .utf8)).contains("character"))
        XCTAssertFalse(try JSONDecoder().decode(PersistedWorkspace.self, from: plain).isResident)
    }

    /// A task without a repository stays one across launches; an older
    /// file has no flag, and the folder setting takes only an absolute path.
    func testAFolderTaskAndTheTasksFolderRoundTrip() throws {
        // Its folder, not where its terminal was when Nirux quit.
        let original = PersistedWorkspace(
            id: "folder-task", title: "Compare two libraries", cwd: "/Users/me/Downloads",
            columns: [], focusedColumnIndex: 0, taskFolder: "/tmp/Nirux Tasks/Compare two libraries"
        )
        let data = try JSONEncoder().encode(original)
        XCTAssertEqual(try JSONDecoder().decode(PersistedWorkspace.self, from: data).taskFolder, "/tmp/Nirux Tasks/Compare two libraries")
        let plain = try JSONEncoder().encode(PersistedWorkspace(title: "plain", cwd: "/tmp", columns: [], focusedColumnIndex: 0))
        XCTAssertFalse(try XCTUnwrap(String(data: plain, encoding: .utf8)).contains("taskFolder"), "written only for one")
        XCTAssertNil(try JSONDecoder().decode(PersistedWorkspace.self, from: plain).taskFolder)
        let relativeFolder = Data(#"{ "title": "t", "cwd": "/tmp", "columns": [], "focusedColumnIndex": 0, "taskFolder": "Tasks/x" }"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(PersistedWorkspace.self, from: relativeFolder).taskFolder)

        var settings = PersistedSettings()
        settings.tasksFolder = "/Users/me/Work/Tasks"
        settings.startedFolderTask = true
        settings.startedTask = true
        let decoded = try JSONDecoder().decode(PersistedSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded.tasksFolder, "/Users/me/Work/Tasks")
        XCTAssertTrue(decoded.startedFolderTask)
        XCTAssertTrue(decoded.startedTask)
        let relative = try JSONDecoder().decode(PersistedSettings.self, from: Data(#"{ "tasksFolder": "Tasks" }"#.utf8))
        XCTAssertNil(relative.tasksFolder, "a relative path would land in the app's working directory")
        XCTAssertFalse(relative.startedFolderTask)
        XCTAssertFalse(relative.startedTask)
    }

    /// The Board's order is saved only once it isn't the sidebar's; one
    /// this build doesn't know reads as the sidebar's.
    func testTheBoardOrderIsSavedAndReadTolerantly() throws {
        let encoded = { (settings: PersistedSettings) in try XCTUnwrap(String(data: JSONEncoder().encode(settings), encoding: .utf8)) }
        XCTAssertFalse(try encoded(PersistedSettings()).contains("boardOrder"))
        var settings = PersistedSettings()
        settings.boardOrder = .progress
        XCTAssertTrue(try encoded(settings).contains(#""boardOrder":"progress""#))
        XCTAssertEqual(try JSONDecoder().decode(PersistedSettings.self, from: JSONEncoder().encode(settings)).boardOrder, .progress)
        for json in [#"{}"#, #"{ "boardOrder": "byAge" }"#, #"{ "boardOrder": 3 }"#] {
            XCTAssertEqual(try JSONDecoder().decode(PersistedSettings.self, from: Data(json.utf8)).boardOrder, .sidebar, json)
        }
    }

    func testUnknownWorkspacePhaseSurvivesReencoding() throws {
        let json = Data("""
        {
          "title": "future",
          "cwd": "/tmp/project",
          "columns": [],
          "focusedColumnIndex": 0,
          "phase": "shipping"
        }
        """.utf8)

        let decoded = try JSONDecoder().decode(PersistedWorkspace.self, from: json)
        XCTAssertNil(decoded.phase)
        XCTAssertEqual(decoded.unknownPhaseRawValue, "shipping")

        let reencoded = try JSONEncoder().encode(decoded)
        let roundTripped = try JSONDecoder().decode(PersistedWorkspace.self, from: reencoded)
        XCTAssertNil(roundTripped.phase)
        XCTAssertEqual(roundTripped.unknownPhaseRawValue, "shipping")
    }

    @MainActor
    func testWorkspaceStoreKeepsActiveWorkspaceByIDWhenReordered() {
        let store = WorkspaceStore()
        let first = WorkspaceState(id: "first", title: "first", cwd: "/tmp/first")
        let second = WorkspaceState(id: "second", title: "second", cwd: "/tmp/second")

        store.appendWorkspace(first)
        store.appendWorkspace(second)
        XCTAssertEqual(store.activeWorkspace?.id, "second")

        XCTAssertTrue(store.moveWorkspace(at: 1, delta: -1))

        XCTAssertEqual(store.activeWorkspace?.id, "second")
        XCTAssertEqual(store.activeWorkspaceIndex, 0)
    }

    @MainActor
    func testWorkspaceStoreGroupsActiveBeforeInactiveWithinProfile() {
        let store = WorkspaceStore()
        let profile = WorkspaceProfile(id: "repo", name: "repo", colorHex: "#9ECE6A")
        store.replaceProfiles([WorkspaceProfile.defaultProfile, profile], activeProfileID: profile.id)

        let active = WorkspaceState(id: "active", title: "active", cwd: "/tmp/active")
        active.profileID = profile.id
        let inactive = WorkspaceState(id: "inactive", title: "inactive", cwd: "/tmp/inactive")
        inactive.profileID = profile.id
        inactive.isInactive = true

        store.appendWorkspace(inactive, activate: false)
        store.appendWorkspace(active, activate: false)
        store.selectProfile(profile.id)

        XCTAssertEqual(store.visibleWorkspaceIndices.map { store.workspaces[$0].id }, ["active", "inactive"])
    }

    /// Spaces persist: an empty one stays in the switcher and can be
    /// selected, with no workspace active (it shows EmptySpaceView), until
    /// one opens or moves in.
    @MainActor
    func testWorkspaceStoreKeepsAnEmptySpaceSelectedUntilAWorkspaceComesIn() {
        let store = WorkspaceStore()
        let empty = WorkspaceProfile(id: "empty", name: "empty", colorHex: "#E0AF68")
        let work = WorkspaceProfile(id: "work", name: "work", colorHex: "#9ECE6A")
        store.replaceProfiles([WorkspaceProfile.defaultProfile, empty, work], activeProfileID: empty.id)
        for id in ["a", "b"] {
            store.appendWorkspace(WorkspaceState(id: id, title: id, cwd: "/tmp/\(id)"))
        }
        store.appendWorkspace(WorkspaceState(id: "w", title: "w", cwd: "/tmp/w", profileID: work.id))

        XCTAssertEqual(store.navigableProfiles.map(\.id), [WorkspaceProfile.defaultID, empty.id, work.id])
        XCTAssertTrue(store.selectProfile(empty.id))
        XCTAssertEqual(store.activeProfileID, empty.id)
        XCTAssertTrue(store.visibleWorkspaceIndices.isEmpty)
        // Not the first workspace of another space: keys and ⌘W would reach it.
        XCTAssertNil(store.activeWorkspace)
        XCTAssertEqual(store.activeWorkspaceIndex, -1)

        // Workspaces elsewhere closing, moving or losing their space leave
        // it on screen.
        XCTAssertNotNil(store.removeWorkspace(store.workspaces[0]))
        XCTAssertTrue(store.moveWorkspace(at: store.workspaces.firstIndex { $0.id == "b" }!, toProfile: work.id))
        XCTAssertTrue(store.deleteProfile(id: work.id))
        XCTAssertEqual(store.activeProfileID, empty.id)
        XCTAssertNil(store.activeWorkspace)

        // One moving in takes its place.
        XCTAssertTrue(store.moveWorkspace(at: store.workspaces.firstIndex { $0.id == "w" }!, toProfile: empty.id))
        XCTAssertEqual(store.activeWorkspace?.id, "w")
        XCTAssertEqual(store.activeProfileID, empty.id)

        // A space whose last workspace is closing is empty already.
        store.workspaces.first { $0.id == "w" }?.isClosing = true
        XCTAssertTrue(store.selectProfile(WorkspaceProfile.defaultID))
        XCTAssertTrue(store.selectProfile(empty.id))
        XCTAssertNil(store.activeWorkspace)
        store.workspaces.first { $0.id == "w" }?.isClosing = false
        XCTAssertTrue(store.selectProfile(empty.id))
        XCTAssertEqual(store.activeWorkspace?.id, "w")

        // Deleting the empty space on screen goes where the work is, even
        // with General empty too.
        XCTAssertTrue(store.moveWorkspace(at: store.workspaces.firstIndex { $0.id == "b" }!, toProfile: empty.id))
        let deleted = store.createProfile(named: "deleted")
        XCTAssertNil(store.activeWorkspace)
        XCTAssertTrue(store.deleteProfile(id: deleted.id))
        XCTAssertEqual(store.activeProfileID, empty.id)
        XCTAssertEqual(store.activeWorkspace?.id, "w")
    }

    @MainActor
    func testWorkspaceStoreResolvesExplicitTargetProfile() {
        let store = WorkspaceStore()
        let first = WorkspaceProfile(id: "first", name: "first", colorHex: "#9ECE6A")
        let second = WorkspaceProfile(id: "second", name: "second", colorHex: "#E0AF68")
        store.replaceProfiles([WorkspaceProfile.defaultProfile, first, second], activeProfileID: first.id)

        let workspace = WorkspaceState(id: "main", title: "main", cwd: "/tmp/main", profileID: first.id)
        store.appendWorkspace(workspace)

        XCTAssertEqual(store.activeProfileID, first.id)
        XCTAssertEqual(store.targetProfileID(for: second.id), second.id)
        XCTAssertEqual(store.targetProfileID(for: "missing"), first.id)
        XCTAssertEqual(store.targetProfileID(for: "   "), first.id)
        XCTAssertEqual(store.targetProfileID(for: nil), first.id)
    }

    @MainActor
    func testWorkspaceStoreRenamesProfilesUniquely() {
        let store = WorkspaceStore()
        let profile = WorkspaceProfile(id: "repo", name: "repo", colorHex: "#9ECE6A")
        store.replaceProfiles([WorkspaceProfile.defaultProfile, profile], activeProfileID: profile.id)

        XCTAssertTrue(store.renameProfile(id: profile.id, to: " General "))
        XCTAssertEqual(store.profiles.first { $0.id == profile.id }?.name, "General 2")

        XCTAssertTrue(store.renameProfile(id: profile.id, to: "General 2"))
        XCTAssertEqual(store.profiles.first { $0.id == profile.id }?.name, "General 2")
    }

    @MainActor
    func testWorkspaceStoreRejectsBlankProfileRename() {
        let store = WorkspaceStore()
        let profile = WorkspaceProfile(id: "repo", name: "repo", colorHex: "#9ECE6A")
        store.replaceProfiles([WorkspaceProfile.defaultProfile, profile], activeProfileID: profile.id)

        XCTAssertFalse(store.renameProfile(id: profile.id, to: "   "))
        XCTAssertEqual(store.profiles.first { $0.id == profile.id }?.name, "repo")
    }

    func testResolvedTypeFallsBackToTerminalWhenNil() {
        let missing = PersistedColumn(
            widthPreset: 0.5, cwd: "/tmp",
            columnType: nil, webViewURL: nil,
            claudeLaunchMode: nil, codexLaunchMode: nil
        )
        XCTAssertEqual(missing.resolvedType, .terminal)
    }

    func testColumnKindRawValuesMatchOnDiskFormat() {
        XCTAssertEqual(ColumnKind.terminal.rawValue, "terminal")
        XCTAssertEqual(ColumnKind.webView.rawValue, "webView")
        XCTAssertEqual(ColumnKind.claudeCode.rawValue, "claudeCode")
        XCTAssertEqual(ColumnKind.codex.rawValue, "codex")
        XCTAssertEqual(ColumnKind.projectBoard.rawValue, "projectBoard")
    }

    /// A Project Board column keeps its project; a build from before the
    /// board decodes it as it decoded any kind it didn't know: a terminal in
    /// the workspace's folder. (Updating again doesn't bring the board back.)
    func testAProjectBoardColumnRoundTripsAndAnOlderBuildOpensATerminal() throws {
        /// `PersistedColumn`'s decoding before the board existed.
        struct OlderColumn: Decodable {
            enum Kind: String, Decodable { case terminal, webView, claudeCode, codex, editor }
            enum CodingKeys: String, CodingKey { case cwd, columnType }
            let cwd: String
            let columnType: Kind?

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                cwd = try container.decode(String.self, forKey: .cwd)
                columnType = try? container.decodeIfPresent(Kind.self, forKey: .columnType)
            }
        }
        let column = PersistedColumn(
            widthPreset: 0.5, cwd: "/p/widgets", columnType: .projectBoard, webViewURL: nil,
            claudeLaunchMode: nil, codexLaunchMode: nil, boardProjectID: "space-1"
        )
        let data = try JSONEncoder().encode(column)

        let decoded = try JSONDecoder().decode(PersistedColumn.self, from: data)
        XCTAssertEqual(decoded.resolvedType, .projectBoard)
        XCTAssertEqual(decoded.boardProjectID, "space-1")
        XCTAssertEqual(decoded.cwd, "/p/widgets")

        let older = try JSONDecoder().decode(OlderColumn.self, from: data)
        XCTAssertNil(older.columnType, "a terminal, in an older build")
        XCTAssertEqual(older.cwd, "/p/widgets")
    }

    /// State files written by older builds (or hand-edited) might contain
    /// a `columnType` string this build doesn't recognize. Decode must
    /// succeed and fall back to `.terminal` rather than throwing.
    func testPersistedColumnDecodesUnknownColumnTypeAsTerminal() throws {
        let json = Data("""
        {
          "widthPreset": 0.5,
          "cwd": "/tmp",
          "columnType": "somethingNew",
          "webViewURL": null
        }
        """.utf8)

        let decoded = try JSONDecoder().decode(PersistedColumn.self, from: json)
        XCTAssertNil(decoded.columnType)
        XCTAssertEqual(decoded.resolvedType, .terminal)
    }

    // MARK: - Legacy migration

    /// Old state.json format: `claudeBypassPermissions: true` was emitted as
    /// `--dangerously-skip-permissions`, so it must decode to `.skipPermissions`,
    /// which keeps that flag.
    func testLegacyClaudeBypassPermissionsTrueMigratesToSkipPermissions() throws {
        let settingsJSON = Data("""
        { "claudeBypassPermissions": true, "claudeNoFlicker": true }
        """.utf8)
        let settings = try JSONDecoder().decode(PersistedSettings.self, from: settingsJSON)
        XCTAssertEqual(settings.claudeLaunchMode, .skipPermissions)

        let columnJSON = Data("""
        {
          "widthPreset": 0.5,
          "cwd": "/tmp",
          "columnType": "claudeCode",
          "claudeBypassPermissions": true
        }
        """.utf8)
        let column = try JSONDecoder().decode(PersistedColumn.self, from: columnJSON)
        XCTAssertEqual(column.claudeLaunchMode, .skipPermissions)
    }

    func testLegacyClaudeBypassPermissionsFalseMigratesToDefault() throws {
        let json = Data("""
        { "claudeBypassPermissions": false }
        """.utf8)
        let settings = try JSONDecoder().decode(PersistedSettings.self, from: json)
        XCTAssertEqual(settings.claudeLaunchMode, .default)
    }

    // MARK: - Sidebar state

    func testSidebarExpandedRoundTripsThroughSettings() throws {
        let original = PersistedSettings(sidebarExpanded: true)
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(PersistedSettings.self, from: data)
        XCTAssertEqual(decoded.sidebarExpanded, true)
        // Other fields keep their defaults.
        XCTAssertEqual(decoded.claudeNoFlicker, true)
        XCTAssertNil(decoded.claudeLaunchMode)
    }

    /// The INACTIVE section folds at every launch, so its state isn't saved:
    /// an unfolded session must not come back unfolded.
    func testInactiveSectionStateIsNotSaved() throws {
        let json = Data("""
        { "sidebarExpanded": true, "inactiveWorkspacesCollapsed": false }
        """.utf8)
        let settings = try JSONDecoder().decode(PersistedSettings.self, from: json)
        let encoded = try XCTUnwrap(String(data: JSONEncoder().encode(settings), encoding: .utf8))
        XCTAssertTrue(encoded.contains("sidebarExpanded"))
        XCTAssertFalse(encoded.contains("inactiveWorkspacesCollapsed"))
    }

    func testSettingsWithoutSidebarFieldDecodeToNil() throws {
        // States written before sidebar persistence existed have no key.
        let json = Data("""
        { "claudeLaunchMode": "plan", "claudeNoFlicker": false }
        """.utf8)
        let settings = try JSONDecoder().decode(PersistedSettings.self, from: json)
        XCTAssertNil(settings.sidebarExpanded)
        XCTAssertEqual(settings.claudeLaunchMode, .plan)
        XCTAssertEqual(settings.claudeNoFlicker, false)
        XCTAssertTrue(settings.missionHandoffsEnabled)
    }

    /// On for a new install (no key), while a state file keeps the `false`
    /// it holds: those were opt-in Experimental settings before the Lead.
    func testMissionsAndSidebarApprovalsKeepWhatTheFileHolds() throws {
        let kept = try JSONDecoder().decode(
            PersistedSettings.self, from: Data(#"{"missionHandoffsEnabled": false, "sidebarApprovalsEnabled": false}"#.utf8)
        )
        XCTAssertFalse(kept.missionHandoffsEnabled)
        XCTAssertFalse(kept.sidebarApprovalsEnabled)
        let fresh = try JSONDecoder().decode(PersistedSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(fresh.missionHandoffsEnabled)
        XCTAssertTrue(fresh.sidebarApprovalsEnabled)
    }

    func testMissionHandoffSettingAndWorkspaceLinkRoundTrip() throws {
        // Turned off: the choice survives a save, whatever the default.
        let settings = PersistedSettings(missionHandoffsEnabled: false)
        let decodedSettings = try JSONDecoder().decode(
            PersistedSettings.self,
            from: JSONEncoder().encode(settings)
        )
        XCTAssertFalse(decodedSettings.missionHandoffsEnabled)

        let missionID = "11111111-1111-4111-8111-111111111111"
        let workspace = PersistedWorkspace(
            title: "child",
            cwd: "/tmp/child",
            columns: [],
            focusedColumnIndex: 0,
            missionID: missionID
        )
        let decodedWorkspace = try JSONDecoder().decode(
            PersistedWorkspace.self,
            from: JSONEncoder().encode(workspace)
        )
        XCTAssertEqual(decodedWorkspace.missionID, missionID)
    }
}

extension PersistedStateCodingTests {
    /// Sonnet reading turn ends: on in an install from before, which saved
    /// without it; off for a new one, offered a day after its first save
    /// while both options stay off. Each choice survives.
    func testTurnReadingIsOnForInstallsFromBeforeAndOfferedToNewOnes() throws {
        let legacy = try JSONDecoder().decode(PersistedSettings.self, from: Data(#"{"claudeNoFlicker":true}"#.utf8))
        XCTAssertTrue(legacy.alertOnlyWhenClaudeAsks)
        XCTAssertTrue(legacy.showTurnStatus)
        XCTAssertNil(legacy.turnReadingOfferDue)

        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let dayLater = start.addingTimeInterval(PersistedSettings.turnReadingOfferDelay)
        let fresh = try JSONDecoder().decode(
            PersistedSettings.self, from: JSONEncoder().encode(PersistedSettings.newInstall(now: start))
        )
        XCTAssertFalse(fresh.alertOnlyWhenClaudeAsks)
        XCTAssertFalse(fresh.showTurnStatus)
        XCTAssertEqual(fresh.turnReadingOfferDue, dayLater.timeIntervalSince1970)
        XCTAssertFalse(fresh.offersTurnReading(now: dayLater.addingTimeInterval(-1)))
        XCTAssertTrue(fresh.offersTurnReading(now: dayLater))
        var chosen = fresh
        chosen.showTurnStatus = true
        XCTAssertFalse(chosen.offersTurnReading(now: dayLater), "one option on")
        XCTAssertFalse(legacy.offersTurnReading(now: dayLater))

        var settings = PersistedSettings()
        settings.alertOnlyWhenClaudeAsks = true
        let decoded = try JSONDecoder().decode(PersistedSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertTrue(decoded.alertOnlyWhenClaudeAsks)
        XCTAssertFalse(decoded.showTurnStatus)
    }

    /// The CI failure triage: on for every install, off survives.
    func testCIFailureTriageIsOnUnlessTurnedOff() throws {
        let legacy = try JSONDecoder().decode(PersistedSettings.self, from: Data(#"{"claudeNoFlicker":true}"#.utf8))
        XCTAssertTrue(legacy.triageCIFailures)
        XCTAssertTrue(PersistedSettings().triageCIFailures)

        var settings = PersistedSettings()
        settings.triageCIFailures = false
        settings.alertOnlyWhenClaudeAsks = true
        let decoded = try JSONDecoder().decode(PersistedSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertFalse(decoded.triageCIFailures)
        XCTAssertTrue(decoded.alertOnlyWhenClaudeAsks, "its own key")
    }

    /// The Claude Mission hook: on for every install, the ones that predate
    /// it too; off survives.
    func testClaudeMissionHookIsOnUnlessTurnedOff() throws {
        let legacy = try JSONDecoder().decode(PersistedSettings.self, from: Data(#"{"missionHandoffsEnabled":true}"#.utf8))
        XCTAssertTrue(legacy.claudeMissionHook)

        let decoded = try JSONDecoder().decode(
            PersistedSettings.self, from: JSONEncoder().encode(PersistedSettings(claudeMissionHook: false))
        )
        XCTAssertFalse(decoded.claudeMissionHook)
        XCTAssertTrue(decoded.missionHandoffsEnabled, "its own key")
    }

    /// The hint that an agent may be going in circles is on for a state
    /// file that predates it (SettingsWindowTests saves and reads it back).
    func testCirclingHintIsOnForAStateFileThatPredatesIt() throws {
        let legacy = try JSONDecoder().decode(PersistedSettings.self, from: Data(#"{"claudeNoFlicker":true}"#.utf8))
        XCTAssertTrue(legacy.agentCirclingHint)
    }

    /// Builds before Manual can't decode it under `claudeLaunchMode`, and
    /// would lose the whole state file.
    func testManualLaunchModeIsSavedUnderAKeyOlderBuildsIgnore() throws {
        let data = try JSONEncoder().encode(PersistedSettings(claudeLaunchMode: .manual))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(json["claudeLaunchMode"])
        XCTAssertEqual(try JSONDecoder().decode(PersistedSettings.self, from: data).claudeLaunchMode, .manual)
    }

    /// A mode a newer build saved costs that setting only, not the file;
    /// an explicit mode beats the Manual key.
    func testLaunchModesThisBuildCantReadCostOnlyThemselves() throws {
        let newer = try JSONDecoder().decode(
            PersistedSettings.self, from: Data(#"{"claudeLaunchMode":"turbo","codexLaunchMode":"warp","agyLaunchMode":"future","claudeNoFlicker":false}"#.utf8)
        )
        XCTAssertNil(newer.claudeLaunchMode)
        XCTAssertNil(newer.codexLaunchMode)
        XCTAssertNil(newer.agyLaunchMode)
        XCTAssertEqual(newer.claudeNoFlicker, false, "the rest of the settings stays")
        let both = try JSONDecoder().decode(PersistedSettings.self, from: Data(#"{"claudeLaunchMode":"plan","claudeManualMode":true}"#.utf8))
        XCTAssertEqual(both.claudeLaunchMode, .plan)
    }

    // MARK: - cliArgs wire format

    /// Lock down the CLI flag mapping so a future rename in the enum doesn't
    /// silently change what we send to the `claude` subprocess.
    func testClaudeLaunchModeCLIArgs() {
        XCTAssertEqual(ClaudeLaunchMode.default.cliArgs, [])
        XCTAssertEqual(ClaudeLaunchMode.manual.cliArgs, ["--permission-mode", "default"])
        XCTAssertEqual(ClaudeLaunchMode.acceptEdits.cliArgs, ["--permission-mode", "acceptEdits"])
        XCTAssertEqual(ClaudeLaunchMode.auto.cliArgs, ["--permission-mode", "auto"])
        XCTAssertEqual(ClaudeLaunchMode.plan.cliArgs, ["--permission-mode", "plan"])
        XCTAssertEqual(ClaudeLaunchMode.dontAsk.cliArgs, ["--permission-mode", "dontAsk"])
        XCTAssertEqual(ClaudeLaunchMode.bypassPermissions.cliArgs, ["--permission-mode", "bypassPermissions"])
        XCTAssertEqual(ClaudeLaunchMode.skipPermissions.cliArgs, ["--dangerously-skip-permissions"])
    }

    func testCodexLaunchModeCLIArgs() {
        XCTAssertEqual(CodexLaunchMode.default.cliArgs, [])
        XCTAssertEqual(CodexLaunchMode.fullAccess.cliArgs, ["--sandbox", "danger-full-access"])
        XCTAssertEqual(CodexLaunchMode.workspaceWrite.cliArgs, ["--sandbox", "workspace-write", "--ask-for-approval", "on-request"])
        XCTAssertEqual(CodexLaunchMode.readOnly.cliArgs, ["--sandbox", "read-only"])
        XCTAssertEqual(CodexLaunchMode.fullAuto.cliArgs, ["--sandbox", "danger-full-access", "--ask-for-approval", "never", "--search"])
        XCTAssertEqual(CodexLaunchMode.bypass.cliArgs, ["--dangerously-bypass-approvals-and-sandbox"])
    }

    func testCodexLaunchModesRoundTripThroughArguments() {
        for mode in CodexLaunchMode.allCases where mode != .default {
            XCTAssertEqual(
                CodexLaunchMode.detect(arguments: ["codex"] + mode.cliArgs),
                mode
            )
        }
        XCTAssertNil(CodexLaunchMode.detect(arguments: ["codex"]))
        XCTAssertEqual(
            CodexLaunchMode.detect(arguments: [
                "codex", "--sandbox", "danger-full-access",
                "--ask-for-approval", "never"
            ]),
            .fullAccess
        )
    }
}

extension PersistedStateCodingTests {
    @MainActor
    func testCodexRestoreCommandsNeverGuessTheLastSession() {
        let first = NiruxShellView.codexCommand(
            resume: .session("01999999-1111-7222-8333-444444444444"),
            mode: .default
        )
        let second = NiruxShellView.codexCommand(
            resume: .session("01999999-5555-7666-8777-888888888888"),
            mode: .readOnly
        )
        let legacy = NiruxShellView.codexCommand(resume: .picker, mode: .default)

        XCTAssertEqual(first, "command codex resume '01999999-1111-7222-8333-444444444444'")
        XCTAssertEqual(
            second,
            "command codex resume '01999999-5555-7666-8777-888888888888' --sandbox read-only"
        )
        XCTAssertEqual(legacy, "command codex resume")
        XCTAssertFalse(first.contains("--last"))
        XCTAssertFalse(second.contains("--last"))
        XCTAssertFalse(legacy.contains("--last"))
    }

    @MainActor
    func testCodexRestoreClaimsEachExactSessionOnlyOnce() {
        var claimed = Set<String>()
        let threadA = "01999999-1111-7222-8333-444444444444"
        let threadB = "01999999-5555-7666-8777-888888888888"

        XCTAssertEqual(
            NiruxShellView.agentRestoreTarget(sessionID: threadA, claimedSessionIDs: &claimed),
            .session(threadA)
        )
        XCTAssertEqual(
            NiruxShellView.agentRestoreTarget(sessionID: threadB, claimedSessionIDs: &claimed),
            .session(threadB)
        )
        XCTAssertEqual(
            NiruxShellView.agentRestoreTarget(sessionID: threadA, claimedSessionIDs: &claimed),
            .picker
        )
        XCTAssertEqual(
            NiruxShellView.agentRestoreTarget(sessionID: nil, claimedSessionIDs: &claimed),
            .picker
        )
        XCTAssertEqual(
            NiruxShellView.agentRestoreTarget(sessionID: "", claimedSessionIDs: &claimed),
            .picker
        )
    }

    @MainActor
    func testAgyModesOnFreshAndResumedLaunches() {
        let cases: [(AgyLaunchMode, [String])] = [
            (.auto, ["--mode", "auto"]), (.default, []), (.acceptEdits, ["--mode", "accept-edits"]),
            (.plan, ["--mode", "plan"]), (.bypassPermissions, ["--dangerously-skip-permissions"])
        ]
        for (mode, flags) in cases {
            XCTAssertEqual(mode.cliArgs, flags)
            XCTAssertEqual(AgyLaunchMode.detect(arguments: ["agy"] + flags), mode == .default ? nil : mode)
            XCTAssertEqual(NiruxShellView.agyCommand(mode: mode), (["command agy"] + flags).joined(separator: " "))
            XCTAssertEqual(NiruxShellView.agyCommand(resume: .session("c1"), mode: mode),
                           (["command agy --conversation 'c1'"] + flags).joined(separator: " "))
        }
        XCTAssertEqual(NiruxShellView.agyCommand(), "command agy --mode auto")
        XCTAssertEqual(AgyLaunchMode.detect(arguments: ["agy", "--mode=accept-edits"]), .acceptEdits)
        XCTAssertEqual(AgyLaunchMode.detect(arguments: ["agy", "--mode", "plan", "-i", "--dangerously-skip-permissions"]), .plan)
        XCTAssertNil(AgyLaunchMode.detect(arguments: ["agy", "--", "--dangerously-skip-permissions"]))
        XCTAssertNil(AgyLaunchMode.detect(arguments: ["agy", "--mode", "future"]))
        XCTAssertNil(AgyLaunchMode.detect(arguments: ["agy", "--mode"]))
    }

    /// An agy column comes back on its conversation: proved by its launch
    /// until its hooks say so, and kept through the state file.
    @MainActor
    func testAgyColumnResumesItsConversation() throws {
        XCTAssertEqual(NiruxShellView.agyCommand(resume: .session("c'1")), #"command agy --conversation 'c'\''1' --mode auto"#)
        XCTAssertEqual(NiruxShellView.agyCommand(resume: .picker), "command agy --continue --mode auto")
        var tracker = ForegroundSessionTracker.agy
        tracker.prepareResume(sessionID: "c1")
        let agy = ForegroundProcess(
            instance: ProcessInstance(pid: 7, startedAt: 1), name: "agy", arguments: ["agy", "--conversation", "c1"]
        )
        XCTAssertEqual(tracker.sessionID(for: agy), "c1")
        // A one-shot run or a subcommand holds nothing to resume.
        func process(_ arguments: [String], pid: pid_t = 8) -> ForegroundProcess {
            ForegroundProcess(instance: ProcessInstance(pid: pid, startedAt: 1), name: "agy", arguments: arguments)
        }
        XCTAssertEqual(process(["agy", "-p", "summarize"]).headlessAgent, .agy)
        XCTAssertEqual(process(["agy", "plugin", "list"]).headlessAgent, .agy)
        XCTAssertEqual(process(["agy", "-i", "Read .agy-handover.md"]).interactiveAgent, .agy)
        XCTAssertEqual(agy.interactiveAgent, .agy)
        XCTAssertEqual(process(["agy", "fix the login form"]).interactiveAgent, .agy, "a prompt, not a subcommand")
        // Its process's first conversation: its subagents' come from the same
        // process; a shell in front (Ctrl-Z) leaves it; another agy drops it.
        var live = ForegroundSessionTracker.agy
        let running = process(["agy"])
        XCTAssertTrue(live.capture(sessionID: "main", emitterBelongsToForegroundJob: true, foregroundProcess: running))
        XCTAssertFalse(live.capture(sessionID: "subagent", emitterBelongsToForegroundJob: true, foregroundProcess: running))
        let suspended = ForegroundProcess(instance: ProcessInstance(pid: 9, startedAt: 1), name: "zsh", arguments: ["-zsh"])
        XCTAssertFalse(live.invalidateBinding(ifProcessChangedTo: suspended))
        XCTAssertNil(live.sessionID(for: suspended))
        XCTAssertEqual(live.sessionID(for: running), "main")
        XCTAssertTrue(live.invalidateBinding(ifProcessChangedTo: process(["agy"], pid: 10)))
        // A resumed one is its launch's, whatever a subagent reports first.
        let resumed = process(["agy", "--conversation", "c2"], pid: 11)
        XCTAssertTrue(live.capture(sessionID: "subagent", emitterBelongsToForegroundJob: true, foregroundProcess: resumed))
        XCTAssertEqual(live.boundSessionID(for: resumed.instance), "c2")
        let column = PersistedColumn(
            widthPreset: 1, cwd: "/w", columnType: .agy, webViewURL: nil,
            claudeLaunchMode: nil, codexLaunchMode: nil, agyLaunchMode: .plan, agySessionID: "c1"
        )
        let decoded = try JSONDecoder().decode(PersistedColumn.self, from: JSONEncoder().encode(column))
        XCTAssertEqual(decoded.resolvedType, .agy)
        XCTAssertEqual(decoded.agySessionID, "c1")
        XCTAssertEqual(decoded.agyLaunchMode, .plan)
    }

    func testCodexSessionTrackerInvalidatesReplacementBeforeQuit() {
        let first = ForegroundProcess(
            instance: ProcessInstance(pid: 101, startedAt: 100),
            name: "codex",
            arguments: ["codex"]
        )
        let second = ForegroundProcess(
            instance: ProcessInstance(pid: 101, startedAt: 120),
            name: "codex",
            arguments: ["codex"]
        )
        var tracker = ForegroundSessionTracker.codex

        XCTAssertTrue(tracker.capture(
            sessionID: "thread-a",
            emitterBelongsToForegroundJob: true,
            foregroundProcess: first
        ))
        XCTAssertEqual(tracker.sessionID(for: first), "thread-a")
        XCTAssertTrue(tracker.invalidateBinding(ifProcessChangedTo: second))
        XCTAssertNil(tracker.sessionID(for: second))
    }

    func testCodexSessionTrackerRejectsBackgroundEmitter() {
        let foreground = ForegroundProcess(
            instance: ProcessInstance(pid: 102, startedAt: 120),
            name: "codex",
            arguments: ["codex"]
        )
        var tracker = ForegroundSessionTracker.codex

        XCTAssertFalse(tracker.capture(
            sessionID: "stale-thread",
            emitterBelongsToForegroundJob: false,
            foregroundProcess: foreground
        ))
        XCTAssertNil(tracker.sessionID(for: foreground))
    }

    func testCodexSessionTrackerBindsARestoredThreadOnce() {
        let restored = ForegroundProcess(
            instance: ProcessInstance(pid: 201, startedAt: 200),
            name: "codex",
            arguments: ["codex", "resume", "restored-thread"]
        )
        let fresh = ForegroundProcess(
            instance: ProcessInstance(pid: 202, startedAt: 220),
            name: "codex",
            arguments: ["codex"]
        )
        var tracker = ForegroundSessionTracker.codex
        tracker.prepareResume(sessionID: "restored-thread")

        XCTAssertEqual(tracker.sessionID(for: restored), "restored-thread")
        XCTAssertNil(tracker.sessionID(for: fresh))
    }

    func testCodexSessionTrackerDoesNotBindAFailedRestoreToAFreshProcess() {
        let fresh = ForegroundProcess(
            instance: ProcessInstance(pid: 202, startedAt: 220),
            name: "codex",
            arguments: ["codex"]
        )
        var tracker = ForegroundSessionTracker.codex
        tracker.prepareResume(sessionID: "failed-restore")

        XCTAssertNil(tracker.sessionID(for: fresh))
    }

    func testCodexSessionTrackerIgnoresReplayWithoutARunningProcess() {
        var tracker = ForegroundSessionTracker.codex

        XCTAssertFalse(tracker.capture(
            sessionID: "queued-thread",
            emitterBelongsToForegroundJob: false,
            foregroundProcess: nil
        ))
        XCTAssertNil(tracker.sessionID(for: nil))
    }

    func testCodexSessionTrackerRejectsLegacyEventForRunningProcess() {
        let foreground = ForegroundProcess(
            instance: ProcessInstance(pid: 301, startedAt: 90),
            name: "codex",
            arguments: ["codex"]
        )
        var tracker = ForegroundSessionTracker.codex

        XCTAssertFalse(tracker.capture(
            sessionID: "legacy-thread",
            emitterBelongsToForegroundJob: false,
            foregroundProcess: foreground
        ))
        XCTAssertNil(tracker.sessionID(for: foreground))
    }
}
