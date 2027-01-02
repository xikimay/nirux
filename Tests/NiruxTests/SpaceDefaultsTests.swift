import XCTest
@testable import Nirux

/// docs/design/projects.md, section 5: what a space's defaults apply, and how
/// defaults.json is read and written (SpaceDefaultsStore).
final class SpaceDefaultsTests: XCTestCase {
    private var stateDirectory: URL!

    override func setUpWithError() throws {
        stateDirectory = try temporaryFolder("nirux-defaults")
    }

    private func store(_ spaceID: String = "space-1") throws -> SpaceDefaultsStore {
        try XCTUnwrap(SpaceDefaultsStore(spaceID: spaceID, stateDirectory: stateDirectory))
    }

    private func variable(_ name: String, _ value: String) -> SpaceDefaults.EnvironmentVariable {
        SpaceDefaults.EnvironmentVariable(name: name, value: value)
    }

    // MARK: - Precedence and environment

    func testTheSpaceWinsOverSettingsAndClaudeCodeIsTheTaskAgentByDefault() {
        var defaults = SpaceDefaults()
        XCTAssertEqual(defaults.claudeMode(settings: .acceptEdits), .acceptEdits)
        XCTAssertEqual(defaults.codexMode(settings: .fullAuto), .fullAuto)
        XCTAssertEqual(defaults.agyMode(settings: .auto), .auto)
        XCTAssertEqual(defaults.taskAgent, .claude)
        defaults.claudeLaunchMode = .plan
        defaults.codexLaunchMode = .readOnly
        defaults.agyLaunchMode = .default
        defaults.agent = .codex
        XCTAssertEqual(defaults.claudeMode(settings: .acceptEdits), .plan)
        XCTAssertEqual(defaults.codexMode(settings: .fullAuto), .readOnly)
        XCTAssertEqual(defaults.agyMode(settings: .auto), .default)
        XCTAssertEqual(defaults.taskAgent, .codex)
    }

    /// Literal values, each valid name once (the first), never NIRUX_.
    func testShellsGetValidVariablesOnlyAsTyped() {
        let defaults = SpaceDefaults(environment: [
            variable("API_URL", "http://localhost:4000"),
            variable("PATH", "$PATH:/opt/bin"),
            variable("NIRUX_WORKSPACE_ID", "spoofed"),
            variable("nirux_cli_path", "/tmp/x"),
            variable("1BAD", "x"),
            variable("", "orphan"),
            variable("API_URL", "second"),
            variable("NUL", "a\0b")
        ])
        XCTAssertEqual(defaults.effectiveEnvironment, ["API_URL": "http://localhost:4000", "PATH": "$PATH:/opt/bin"])
        XCTAssertEqual(defaults.environmentProblems.count, 6, defaults.environmentProblems.joined(separator: "\n"))
        XCTAssertTrue(defaults.environmentProblems.contains("API_URL is set twice: the first one applies."))
        XCTAssertNotNil(SpaceDefaults.problem(name: "NIRUX_WORKSPACE_ID", value: "")?.range(of: "reserved"))
        XCTAssertNil(SpaceDefaults.problem(name: "_Private9", value: "any value = fine"))
    }

    /// Written all the same, but said: names that steer the shell or the
    /// agents, and values that look expanded.
    func testSurprisingVariablesAreWarnedAbout() {
        XCTAssertNotNil(SpaceDefaults.warning(name: "PATH", value: "/opt/bin")?.range(of: "shell"))
        XCTAssertNotNil(SpaceDefaults.warning(name: "TERM_PROGRAM", value: "x"))
        XCTAssertNotNil(SpaceDefaults.warning(name: "ANTHROPIC_API_KEY", value: "sk")?.range(of: "every agent"))
        XCTAssertNotNil(SpaceDefaults.warning(name: "API_URL", value: "$HOST:4000")?.range(of: "literal"))
        XCTAssertNil(SpaceDefaults.warning(name: "API_URL", value: "http://localhost:4000"))
        let defaults = SpaceDefaults(environment: [variable("PATH", "/x"), variable("PATH", "/y"), variable("NIRUX_A", "$B")])
        XCTAssertEqual(defaults.environmentWarnings.count, 1, "the variable that applies, once")
        XCTAssertEqual(defaults.effectiveEnvironment, ["PATH": "/x"])
    }

    // MARK: - The file

    func testOlderCloudChoicesNeverEnableTheLeadCard() throws {
        let store = try store()
        for contents in [
            #"{"schemaVersion":1,"cloudJournal":true}"#,
            #"{"schemaVersion":1,"cloudJournal":true,"cloudAgentProfiles":true}"#
        ] {
            try PrivateFileWrite.write(Data(contents.utf8), to: store.fileURL)
            let original = store.load()
            XCTAssertEqual(original.status, .loaded)
            XCTAssertNil(original.defaults.cloudLeadProfileID)
            let saved = try store.save(original.defaults, replacing: original).get()
            XCTAssertEqual(saved.defaults, original.defaults)
            XCTAssertFalse(try String(contentsOf: store.fileURL, encoding: .utf8).contains("cloudLeadProfileID"))
        }
        let malformed = SpaceDefaultsStore.decode(Data(#"{"cloudJournal":true,"cloudLeadProfileID":true}"#.utf8))
        XCTAssertNil(malformed.defaults.cloudLeadProfileID)
        XCTAssertFalse(malformed.isWritable)
    }

    func testAMissingFileGivesNoDefaults() throws {
        let loaded = try store().load()
        XCTAssertEqual(loaded.status, .missing)
        XCTAssertEqual(loaded.defaults, SpaceDefaults())
        XCTAssertTrue(loaded.isWritable)
        XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: "space-1", stateDirectory: stateDirectory), SpaceDefaults())
        XCTAssertNil(SpaceDefaultsStore(spaceID: "../escape", stateDirectory: stateDirectory))
    }

    /// Written 0600 from the start, only what is set, read back the same.
    func testSaveWritesAPrivateFileThatReadsBack() throws {
        let store = try store()
        let defaults = SpaceDefaults(
            agent: .codex, claudeLaunchMode: .plan, codexLaunchMode: nil, agyLaunchMode: .acceptEdits,
            environment: [variable("TOKEN", "s3cr3t"), variable("URL", "https://example.com/a")]
        )
        let saved = try store.save(defaults, replacing: store.load()).get()
        XCTAssertEqual(saved.defaults, defaults)
        let attributes = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        let text = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertFalse(text.contains("codexLaunchMode"), text)
        XCTAssertTrue(text.contains("\"schemaVersion\" : 1"), text)
        XCTAssertTrue(text.contains("https://example.com/a"), "slashes unescaped")
        let loaded = store.load()
        XCTAssertEqual(loaded.status, .loaded)
        XCTAssertEqual(loaded.defaults, defaults)
        XCTAssertEqual(loaded.contents, saved.contents)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: store.fileURL.deletingLastPathComponent().path)
        XCTAssertEqual(leftovers, [SpaceDefaultsStore.fileName], "no temporary file left")
    }

    func testLeadQueueStartRequiresAnExplicitReadableOptIn() throws {
        let store = try store()
        XCTAssertFalse(store.load().defaults.mergeRights.contains(.leadStartsQueue))
        _ = try store.save(SpaceDefaults(leadStartsMergeQueue: true)).get()
        XCTAssertTrue(store.load().defaults.mergeRights.contains(.leadStartsQueue))
        _ = try store.save(SpaceDefaults(leadStartsMergeQueue: false)).get()
        XCTAssertFalse(try String(contentsOf: store.fileURL, encoding: .utf8).contains("leadStartsMergeQueue"))
        for contents in ["{", #"{"leadStartsMergeQueue":"yes"}"#,
                         #"{"schemaVersion":2,"leadStartsMergeQueue":true}"#,
                         #"{"schemaVersion":"2","leadStartsMergeQueue":true}"#,
                         #"{"futureQueuePolicy":true,"leadStartsMergeQueue":true}"#] {
            try Data(contents.utf8).write(to: store.fileURL)
            XCTAssertFalse(store.load().defaults.mergeRights.contains(.leadStartsQueue), contents)
        }
    }

    func testLeadQueueWithoutLocalReviewRequiresAnExplicitReadableOptIn() throws {
        let store = try store()
        XCTAssertFalse(store.load().defaults.mergeRights.contains(.leadSkipsLocalReview))
        _ = try store.save(SpaceDefaults(leadStartsMergeQueue: true, leadStartsMergeQueueWithoutLocalReview: true)).get()
        XCTAssertTrue(store.load().defaults.mergeRights.contains(.leadSkipsLocalReview))
        _ = try store.save(SpaceDefaults(leadStartsMergeQueue: true, leadStartsMergeQueueWithoutLocalReview: false)).get()
        XCTAssertFalse(store.load().defaults.mergeRights.contains(.leadSkipsLocalReview))
        XCTAssertFalse(try String(contentsOf: store.fileURL, encoding: .utf8).contains("leadStartsMergeQueueWithoutLocalReview"))
        for contents in ["{", #"{"leadStartsMergeQueueWithoutLocalReview":"yes"}"#,
                         #"{"schemaVersion":2,"leadStartsMergeQueueWithoutLocalReview":true}"#,
                         #"{"schemaVersion":"2","leadStartsMergeQueueWithoutLocalReview":true}"#,
                         #"{"futureQueuePolicy":true,"leadStartsMergeQueueWithoutLocalReview":true}"#] {
            try Data(contents.utf8).write(to: store.fileURL)
            XCTAssertFalse(store.load().defaults.mergeRights.contains(.leadSkipsLocalReview), contents)
        }
    }

    func testTasksQueueingRequiresItsOwnReadableOptIn() throws {
        let store = try store()
        _ = try store.save(SpaceDefaults(leadStartsMergeQueue: true)).get()
        XCTAssertFalse(store.load().defaults.mergeRights.contains(.tasksQueue), "the Lead's switch isn't theirs")
        _ = try store.save(SpaceDefaults(tasksQueuePullRequests: true)).get()
        XCTAssertTrue(store.load().defaults.mergeRights.contains(.tasksQueue))
        for contents in [#"{"tasksQueuePullRequests":"yes"}"#, #"{"schemaVersion":2,"tasksQueuePullRequests":true}"#,
                         #"{"futureQueuePolicy":true,"tasksQueuePullRequests":true}"#] {
            try Data(contents.utf8).write(to: store.fileURL)
            XCTAssertFalse(store.load().defaults.mergeRights.contains(.tasksQueue), contents)
        }
    }

    /// docs/design/pr-follow-up.md: on unless turned off; a value this build
    /// can't read is off, and never rewritten.
    func testTheFollowUpIsOnUnlessTurnedOff() throws {
        let store = try store()
        XCTAssertTrue(store.load().defaults.followsUpPullRequests)
        XCTAssertTrue(SpaceDefaults(prFollowUp: nil).followsUpPullRequests)
        XCTAssertTrue(SpaceDefaults(prFollowUp: true).followsUpPullRequests)
        let saved = try store.save(SpaceDefaults(prFollowUp: false), replacing: store.load()).get()
        XCTAssertFalse(saved.defaults.followsUpPullRequests)
        XCTAssertFalse(store.load().defaults.followsUpPullRequests, "read back: only false turns it off")
        XCTAssertTrue(try String(contentsOf: store.fileURL, encoding: .utf8).contains("\"prFollowUp\" : false"))
        try Data(#"{"prFollowUp": "yes"}"#.utf8).write(to: store.fileURL)
        let unreadable = store.load()
        XCTAssertFalse(unreadable.defaults.followsUpPullRequests)
        XCTAssertEqual(unreadable.status, .readOnly(.unknownSettings(["prFollowUp"])))
    }

    /// "Tasks can manage spaces": on in General, off elsewhere, the default
    /// written as nothing; a value this build can't read is off.
    func testTasksManageSpacesInGeneralUnlessTurnedOff() throws {
        let general = WorkspaceProfile.defaultID
        XCTAssertTrue(SpaceDefaults().tasksCanManageSpaces(inSpace: general))
        XCTAssertFalse(SpaceDefaults().tasksCanManageSpaces(inSpace: "ops"))
        var defaults = SpaceDefaults()
        defaults.setTasksManageSpaces(true, inSpace: general)
        XCTAssertNil(defaults.tasksManageSpaces)
        defaults.setTasksManageSpaces(true, inSpace: "ops")
        XCTAssertEqual(defaults.tasksManageSpaces, true)
        defaults.setTasksManageSpaces(false, inSpace: general)
        XCTAssertFalse(defaults.tasksCanManageSpaces(inSpace: general))

        let store = try store()
        _ = try store.save(defaults, replacing: store.load()).get()
        XCTAssertEqual(store.load().defaults.tasksManageSpaces, false)
        try Data(#"{"tasksManageSpaces": "yes"}"#.utf8).write(to: store.fileURL)
        let unreadable = store.load()
        XCTAssertFalse(unreadable.defaults.tasksCanManageSpaces(inSpace: general))
        XCTAssertEqual(unreadable.status, .readOnly(.unknownSettings(["tasksManageSpaces"])))
    }

    /// Another Nirux saved since the window read the file: left alone.
    func testAFileChangedSinceLoadedIsNotOverwritten() throws {
        let store = try store()
        let before = store.load()
        _ = try store.save(SpaceDefaults(agent: .codex)).get()
        XCTAssertEqual(store.save(SpaceDefaults(agent: .claude), replacing: before), .failure(.changedSinceLoaded))
        XCTAssertEqual(store.load().defaults.agent, .codex)
    }

    /// A newer Nirux's file still applies what this build reads, but is
    /// never rewritten; so are unknown keys and values.
    func testFilesFromANewerNiruxApplyButAreNeverWritten() throws {
        let store = try store()
        try FileManager.default.createDirectory(at: store.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let cases: [(String, SpaceDefaultsStore.ReadOnlyReason)] = [
            (#"{"schemaVersion": 2, "claudeLaunchMode": "plan", "environment": [{"name": "A", "value": "1"}]}"#, .newerSchema(2)),
            (#"{"claudeLaunchMode": "plan", "leadAgent": "future"}"#, .unknownSettings(["leadAgent"])),
            (#"{"claudeLaunchMode": "plan", "leadAgent": "gemini"}"#, .unknownSettings(["leadAgent"])),
            (#"{"claudeLaunchMode": "plan", "setupTimeout": 30}"#, .unknownSettings(["setupTimeout"])),
            (#"{"claudeLaunchMode": "plan", "codexLaunchMode": "turbo"}"#, .unknownSettings(["codexLaunchMode"])),
            (#"{"claudeLaunchMode": "plan", "agyLaunchMode": "turbo"}"#, .unknownSettings(["agyLaunchMode"])),
            (#"{"claudeLaunchMode": "plan", "environment": [{"name": "A", "value": "1", "secret": true}]}"#,
             .unknownSettings(["environment"]))
        ]
        for (text, reason) in cases {
            try Data(text.utf8).write(to: store.fileURL)
            let loaded = store.load()
            XCTAssertEqual(loaded.status, .readOnly(reason), text)
            XCTAssertEqual(loaded.defaults.claudeLaunchMode, .plan, text)
            XCTAssertEqual(store.save(SpaceDefaults(), replacing: loaded), .failure(.readOnly(reason)), text)
            XCTAssertEqual(try String(contentsOf: store.fileURL, encoding: .utf8), text)
        }
        try Data(cases[0].0.utf8).write(to: store.fileURL)
        XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: "space-1", stateDirectory: stateDirectory).effectiveEnvironment, ["A": "1"])
    }

    /// An unreadable file is copied aside, 0600, before a save replaces it.
    func testAnUnreadableFileIsKeptAsideBeforeItIsReplaced() throws {
        let store = try store()
        let folder = store.fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: store.fileURL)
        let loaded = store.load()
        XCTAssertEqual(loaded.status, .unreadable)
        _ = try store.save(SpaceDefaults(agent: .codex), replacing: loaded).get()
        let copies = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("defaults.corrupt.") }
        XCTAssertEqual(copies.count, 1)
        guard let copy = copies.first.map({ folder.appendingPathComponent($0) }) else { return }
        XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "{ not json")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: copy.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(store.load().defaults.agent, .codex)
    }

    /// No copy, no save: the folder takes no new file, or the bytes can't
    /// be read. A copy goes when the file it was made for stays.
    func testAnUnreadableFileStaysWhenItCantBeCopiedOrReplaced() throws {
        let store = try store()
        let folder = store.fileURL.deletingLastPathComponent()
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: store.fileURL)
        func isAsItWas(_ reason: String) throws {
            XCTAssertEqual(try String(contentsOf: store.fileURL, encoding: .utf8), "{ not json", reason)
            XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path), [store.fileURL.lastPathComponent], reason)
        }

        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        guard case .failure(.couldNotSetAside) = store.save(SpaceDefaults()) else { return XCTFail("saved without a copy") }
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try isAsItWas("a folder that takes no file")

        try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: store.fileURL.path)
        guard case .failure(.couldNotSetAside) = store.save(SpaceDefaults()) else { return XCTFail("replaced bytes it couldn't copy") }
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.fileURL.path)
        try isAsItWas("bytes that can't be read")

        try files.setAttributes([.immutable: true], ofItemAtPath: store.fileURL.path)
        defer { try? files.setAttributes([.immutable: false], ofItemAtPath: store.fileURL.path) }
        guard case .failure(.couldNotWrite) = store.save(SpaceDefaults()) else { return XCTFail("replaced a locked file") }
        try isAsItWas("a locked file")
    }

    /// Whose word a merge right is (`GivenRights.keeping`): a file gone holds none, one that isn't read whole says nothing.
    func testWhatEverySpacesFileHolds() throws {
        let files = ["held": #"{"leadStartsMergeQueue": true}"#, "gone": nil, "torn": "{", "newer": #"{"schemaVersion": 99, "leadStartsMergeQueue": true}"#]
        for (id, text) in files {
            let url = try XCTUnwrap(SpaceDefaultsStore(spaceID: id, stateDirectory: stateDirectory)).fileURL
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.map { try Data($0.utf8).write(to: url) }
        }
        let all = try SpaceDefaultsStore.all(stateDirectory: stateDirectory)
        XCTAssertEqual(all, ["held": SpaceDefaults(leadStartsMergeQueue: true), "gone": SpaceDefaults(), "torn": nil, "newer": nil])

        let projects = stateDirectory.appendingPathComponent("projects").path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: projects)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: projects) }
        XCTAssertThrowsError(try SpaceDefaultsStore.all(stateDirectory: stateDirectory), "not the same as no space")
        XCTAssertEqual(try SpaceDefaultsStore.all(stateDirectory: stateDirectory.appendingPathComponent("new")), [:])
    }

    func testALinkIsNeitherReadNorReplaced() throws {
        let store = try store()
        let folder = store.fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let elsewhere = stateDirectory.appendingPathComponent("elsewhere.json")
        try Data(#"{"agent": "codex"}"#.utf8).write(to: elsewhere)
        try FileManager.default.createSymbolicLink(at: store.fileURL, withDestinationURL: elsewhere)
        XCTAssertEqual(store.load().status, .readOnly(.notARegularFile))
        XCTAssertEqual(store.save(SpaceDefaults()), .failure(.readOnly(.notARegularFile)))
        XCTAssertEqual(try String(contentsOf: elsewhere, encoding: .utf8), #"{"agent": "codex"}"#)
    }

    /// The daily pass is on after 06:00 unless the file says; an hour it
    /// can't take keeps the file read-only, and a file it can't read turns
    /// the pass off.
    func testTheDailyPassSetting() throws {
        XCTAssertTrue(SpaceDefaults().dailyPassIsOn)
        XCTAssertEqual(SpaceDefaults().dailyPassHour, DailyPass.defaultHour)
        let set = SpaceDefaultsStore.decode(Data(#"{"leadDailyPass": false, "leadDailyPassHour": 9}"#.utf8))
        XCTAssertEqual(set.status, .loaded)
        XCTAssertFalse(set.defaults.dailyPassIsOn)
        XCTAssertEqual(set.defaults.dailyPassHour, 9)
        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(set.defaults)) as? [String: Any]
        XCTAssertEqual(written?["leadDailyPassHour"] as? Int, 9)
        let odd = SpaceDefaultsStore.decode(Data(#"{"leadDailyPassHour": 24}"#.utf8))
        XCTAssertEqual(odd.status, .readOnly(.unknownSettings(["leadDailyPassHour"])))
        XCTAssertEqual(odd.defaults.dailyPassHour, DailyPass.defaultHour)
        XCTAssertFalse(odd.defaults.dailyPassIsOn, "an hour it can't read: off")
        XCTAssertFalse(SpaceDefaultsStore.unreadDefaults.dailyPassIsOn)
    }

    /// "Lead and team": on wherever the file doesn't say, off only where it says false, and its Lead's switches with
    /// it. A value Nirux can't read keeps today's look.
    func testTheTeamSwitch() throws {
        XCTAssertTrue(SpaceDefaults().hasTeam)
        let off = SpaceDefaultsStore.decode(Data(#"{"team": false, "leadDailyPass": true, "dayPlan": true}"#.utf8))
        XCTAssertEqual(off.status, .loaded)
        XCTAssertFalse(off.defaults.hasTeam)
        XCTAssertFalse(off.defaults.dailyPassIsOn)
        XCTAssertFalse(off.defaults.plansTheDay)
        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(off.defaults)) as? [String: Any]
        XCTAssertEqual(written?["team"] as? Bool, false)
        let unset = try JSONSerialization.jsonObject(with: JSONEncoder().encode(SpaceDefaults())) as? [String: Any]
        XCTAssertNil(unset?["team"])
        let odd = SpaceDefaultsStore.decode(Data(#"{"team": "no"}"#.utf8))
        XCTAssertEqual(odd.status, .readOnly(.unknownSettings(["team"])))
        XCTAssertTrue(odd.defaults.hasTeam)
        XCTAssertTrue(SpaceDefaultsStore.unreadDefaults.hasTeam)
    }

    /// The update: a state shaped like a real one (General and a space without defaults.json, a space whose file
    /// holds what the user set) keeps every team on, and a save by this build writes no team into it.
    func testEverySpaceOfAnUpdatedInstallKeepsItsTeam() throws {
        let set = #"{"schemaVersion": 1, "agent": "claude", "codexLaunchMode": "bypass", "dayPlan": true, "leadStartsMergeQueue": true}"#
        let main = try store("29F2816F-3784-4DD8-BA1E-34280C9D508A")
        try FileManager.default.createDirectory(at: main.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(set.utf8).write(to: main.fileURL)
        for space in [WorkspaceProfile.defaultID, "00572C64-58A7-4852-B5BC-E17A66D19788", main.spaceID] {
            XCTAssertTrue(SpaceDefaultsStore.defaults(forSpace: space, stateDirectory: stateDirectory).hasTeam, space)
        }
        let loaded = main.load()
        XCTAssertEqual(loaded.status, .loaded)
        XCTAssertTrue(loaded.defaults.plansTheDay)
        XCTAssertTrue(loaded.defaults.mergeRights.contains(.leadStartsQueue))
        var changed = loaded.defaults
        changed.leadDailyPassHour = 8
        _ = try main.save(changed, replacing: loaded).get()
        XCTAssertFalse(try String(contentsOf: main.fileURL, encoding: .utf8).contains("team"))
        XCTAssertTrue(main.load().defaults.hasTeam)
    }

    /// A Lead's results are grouped unless the file says; a file Nirux can't
    /// read sends each at once.
    func testTheGroupResultsSetting() throws {
        XCTAssertTrue(SpaceDefaults().groupsResults)
        let off = SpaceDefaultsStore.decode(Data(#"{"leadGroupsResults": false}"#.utf8))
        XCTAssertEqual(off.status, .loaded)
        XCTAssertFalse(off.defaults.groupsResults)
        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(off.defaults)) as? [String: Any]
        XCTAssertEqual(written?["leadGroupsResults"] as? Bool, false)
        XCTAssertFalse(SpaceDefaultsStore.unreadDefaults.groupsResults)
    }

    /// The review checklist is on unless the file says; a file Nirux can't
    /// read turns it off.
    func testTheReviewChecklistSetting() throws {
        XCTAssertTrue(SpaceDefaults().reviewChecklistIsOn)
        let off = SpaceDefaultsStore.decode(Data(#"{"reviewChecklist": false}"#.utf8))
        XCTAssertEqual(off.status, .loaded)
        XCTAssertFalse(off.defaults.reviewChecklistIsOn)
        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(off.defaults)) as? [String: Any]
        XCTAssertEqual(written?["reviewChecklist"] as? Bool, false)
        XCTAssertFalse(SpaceDefaultsStore.unreadDefaults.reviewChecklistIsOn)
    }

    /// A cold Lead's fresh start is on unless the file says; a file Nirux
    /// can't read turns it off.
    func testTheFreshStartSetting() throws {
        XCTAssertTrue(SpaceDefaults().leadStartsFreshWhenCold)
        let off = SpaceDefaultsStore.decode(Data(#"{"leadFreshStart": false}"#.utf8))
        XCTAssertEqual(off.status, .loaded)
        XCTAssertFalse(off.defaults.leadStartsFreshWhenCold)
        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(off.defaults)) as? [String: Any]
        XCTAssertEqual(written?["leadFreshStart"] as? Bool, false)
        XCTAssertFalse(SpaceDefaultsStore.unreadDefaults.leadStartsFreshWhenCold)
    }

    /// On unless the file says: every subagent on Opus, through the
    /// terminal; Fable for a new Claude Lead conversation, on its launch line
    /// only. A variable the user set for the space wins; a file Nirux can't
    /// read leaves Claude Code's own choice.
    func testTheClaudeModelSwitch() throws {
        let on = SpaceDefaults()
        XCTAssertTrue(on.splitsClaudeModels)
        XCTAssertEqual(on.claudeModelEnvironment, ["CLAUDE_CODE_SUBAGENT_MODEL": "opus", "CLAUDE_CODE_SUBAGENT_MODEL_FORCE": "1"])
        XCTAssertNil(on.shellEnvironment["ANTHROPIC_MODEL"], "never the Lead's whole terminal")
        XCTAssertEqual(on.leadModel(for: .claude), "fable")
        XCTAssertNil(on.leadModel(for: .codex))
        XCTAssertNil(on.leadModel(for: .agy))
        var mine = on
        mine.environment = [SpaceDefaults.EnvironmentVariable(name: "CLAUDE_CODE_SUBAGENT_MODEL", value: "sonnet")]
        XCTAssertEqual(mine.shellEnvironment["CLAUDE_CODE_SUBAGENT_MODEL"], "sonnet")
        XCTAssertEqual(mine.shellEnvironment["CLAUDE_CODE_SUBAGENT_MODEL_FORCE"], "1")

        let off = SpaceDefaultsStore.decode(Data(#"{"claudeModelSplit": false}"#.utf8))
        XCTAssertEqual(off.status, .loaded)
        XCTAssertEqual(off.defaults.claudeModelEnvironment, [:])
        XCTAssertNil(off.defaults.leadModel(for: .claude))
        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(off.defaults)) as? [String: Any]
        XCTAssertEqual(written?["claudeModelSplit"] as? Bool, false)
        XCTAssertEqual(SpaceDefaultsStore.unreadDefaults.claudeModelEnvironment, [:])
        XCTAssertNil(SpaceDefaultsStore.unreadDefaults.leadModel(for: .claude))
    }

    /// 25M over 7 days unless the file says; 0 turns it off, and a value it
    /// can't take reads as the default.
    func testTheTaskBudgetSetting() throws {
        XCTAssertEqual(SpaceDefaults().weeklyTaskBudget, SpaceDefaults.defaultTaskBudget)
        XCTAssertNil(SpaceDefaultsStore.decode(Data(#"{"taskBudget": 0}"#.utf8)).defaults.weeklyTaskBudget, "off")
        let set = SpaceDefaultsStore.decode(Data(#"{"taskBudget": 50000000}"#.utf8))
        XCTAssertEqual(set.status, .loaded)
        XCTAssertEqual(set.defaults.weeklyTaskBudget, 50_000_000)
        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(set.defaults)) as? [String: Any]
        XCTAssertEqual(written?["taskBudget"] as? Int, 50_000_000)
        for unreadable in [#"{"taskBudget": -5}"#, #"{"taskBudget": "50M"}"#] {
            let odd = SpaceDefaultsStore.decode(Data(unreadable.utf8))
            XCTAssertEqual(odd.status, .readOnly(.unknownSettings(["taskBudget"])), "kept, never rewritten: \(unreadable)")
            XCTAssertEqual(odd.defaults.weeklyTaskBudget, SpaceDefaults.defaultTaskBudget)
        }
        XCTAssertEqual(SpaceDefaultsStore.unreadDefaults.weeklyTaskBudget, SpaceDefaults.defaultTaskBudget, "a pause is the safe side")
    }

    /// A deleted space's defaults, setup scripts, proposed rules and logs go;
    /// its brief stays, and its Claude settings stay empty for the launch
    /// lines that name them.
    func testADeletedSpaceLeavesNoSecretsBehind() throws {
        let store = try store()
        _ = try store.save(SpaceDefaults(environment: [variable("TOKEN", "s3cr3t")])).get()
        let folder = store.fileURL.deletingLastPathComponent()
        try Data("x".utf8).write(to: folder.appendingPathComponent("defaults.corrupt.1-abc.json"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("setup"), withIntermediateDirectories: true)
        try Data("npm ci\n".utf8).write(to: folder.appendingPathComponent("setup/web-1.sh"))
        try Data("Goals.\n".utf8).write(to: folder.appendingPathComponent("brief.md"))
        let logs = [RuleProposalStore.fileName, LoopLog.lines.fileName, ReviewFindings.lines.fileName, ReviewChecklist.reaches.fileName]
        let states = [DailyPassState.fileName, Plan.Store.fileName, Plan.Store.historyFileName, AgreementLog.shared.lines.fileName]
        for name in logs + states {
            try Data("{}\n".utf8).write(to: folder.appendingPathComponent(name))
        }
        let settings = folder.appendingPathComponent(ClaudeSpaceSettings.fileName)
        try Data(#"{"autoMode": {"environment": ["**Trusted repo**: /Users/me/app"]}}"#.utf8).write(to: settings)
        SpaceDefaultsStore.removeFiles(ofSpace: "space-1", stateDirectory: stateDirectory)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), ["brief.md", ClaudeSpaceSettings.fileName])
        XCTAssertEqual((try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any])?.isEmpty, true)
    }

    // MARK: - Workspaces opened from outside

    /// Kept in state.json only when true, so older states read as started
    /// in Nirux.
    func testStartedOutsideNiruxIsKeptAcrossLaunches() throws {
        let outside = PersistedWorkspace(title: "t", cwd: "/tmp", columns: [], focusedColumnIndex: 0, startedOutsideNirux: true)
        let inside = PersistedWorkspace(title: "t", cwd: "/tmp", columns: [], focusedColumnIndex: 0)
        let decoder = JSONDecoder()
        XCTAssertTrue(try decoder.decode(PersistedWorkspace.self, from: JSONEncoder().encode(outside)).startedOutsideNirux)
        let insideData = try JSONEncoder().encode(inside)
        XCTAssertFalse(String(decoding: insideData, as: UTF8.self).contains("startedOutsideNirux"))
        XCTAssertFalse(try decoder.decode(PersistedWorkspace.self, from: insideData).startedOutsideNirux)
    }

    /// A request the user confirmed (no launch ID) came from outside; one
    /// from a Nirux terminal didn't.
    func testAConfirmedRequestCameFromOutside() throws {
        let url = try XCTUnwrap(URL(string: "nirux://new-workspace?cwd=/tmp&profile=abc"))
        let request = try XCTUnwrap(NiruxURLRequest(url: url))
        XCTAssertFalse(request.cameFromOutside)
        XCTAssertTrue(request.restrictedForConfirmation().cameFromOutside)
    }

    // MARK: - Reading again

    /// Each change shows at the next load: a file renamed over it, one
    /// rewritten in place at the same size, one made unreadable.
    func testLoadSeesEachChangeToTheFile() throws {
        let store = try store()
        let url = store.fileURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"leadStartsTasks":true}"#.utf8).write(to: url)
        XCTAssertEqual(store.load().defaults.leadStartsTasks, true)

        let replacement = url.deletingLastPathComponent().appendingPathComponent("replacement.json")
        try Data(#"{"leadStartsTasks":false}"#.utf8).write(to: replacement)
        XCTAssertEqual(rename(replacement.path, url.path), 0)
        XCTAssertEqual(store.load().defaults.leadStartsTasks, false)

        try Data(#"{"leadStartsTasks": true}"#.utf8).write(to: url)
        XCTAssertEqual(store.load().defaults.leadStartsTasks, true)

        XCTAssertEqual(chmod(url.path, 0), 0)
        defer { chmod(url.path, 0o644) }
        XCTAssertEqual(store.load(), SpaceDefaultsStore.Loaded(defaults: SpaceDefaultsStore.unreadDefaults, status: .unreadable))
        XCTAssertEqual(chmod(url.path, 0o644), 0)
        XCTAssertEqual(store.load().defaults.leadStartsTasks, true)
    }

    /// A folder Nirux can't search hides whether the file is there: it reads
    /// as unreadable, every switch on its safe side, not as missing.
    func testAFolderThatCantBeSearchedReadsAsUnreadable() throws {
        let store = try store()
        let folder = store.fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"leadStartsTasks":true}"#.utf8).write(to: store.fileURL)
        XCTAssertEqual(store.load().status, .loaded)
        XCTAssertEqual(chmod(folder.path, 0), 0)
        defer { chmod(folder.path, 0o755) }
        XCTAssertEqual(store.load(), SpaceDefaultsStore.Loaded(defaults: SpaceDefaultsStore.unreadDefaults, status: .unreadable))
    }

    // MARK: - Quota continuity migration & validation

    func testLegacyQuotaConsentStaysClaudeCodexOnlyAndInvalidPolicyFailsClosed() throws {
        let store = try store()
        try PrivateFileWrite.write(Data(#"{"schemaVersion":1,"continueAtPlanLimit":true}"#.utf8), to: store.fileURL)
        let legacyOn = store.load()
        XCTAssertEqual(legacyOn.status, .loaded)
        XCTAssertEqual(legacyOn.defaults.effectiveQuotaContinuityMode, .automatic)
        XCTAssertEqual(legacyOn.defaults.effectiveQuotaDestinations.map(\.provider), [.claude, .codex])
        XCTAssertFalse(legacyOn.defaults.effectiveQuotaDestinations.contains { $0.provider == .agy })

        try PrivateFileWrite.write(Data(#"{"schemaVersion":1}"#.utf8), to: store.fileURL)
        XCTAssertEqual(store.load().defaults.effectiveQuotaContinuityMode, .off)

        var custom = SpaceDefaults()
        custom.quotaContinuityMode = .ask
        custom.quotaContinuityDestinations = [
            .init(provider: .claude),
            .init(provider: .codex),
            .init(provider: .agy, model: "gemini-pro", modelGroup: "Gemini Models")
        ]
        _ = try store.save(custom, replacing: store.load()).get()
        let reloaded = store.load()
        XCTAssertEqual(reloaded.status, .loaded)
        XCTAssertEqual(reloaded.defaults.effectiveQuotaContinuityMode, .ask)
        XCTAssertEqual(reloaded.defaults.effectiveQuotaDestinations.map(\.provider), [.claude, .codex, .agy])
        XCTAssertEqual(reloaded.defaults.effectiveQuotaDestinations.last?.model, "gemini-pro")
        XCTAssertEqual(reloaded.defaults.effectiveQuotaDestinations.last?.modelGroup, "Gemini Models")

        for malformed in [
            #"{"schemaVersion":1,"quotaContinuityMode":"always"}"#,
            #"{"schemaVersion":1,"continueAtPlanLimit":true,"quotaContinuityDestinations":[{"provider":"grok"}]}"#,
            #"{"schemaVersion":1,"continueAtPlanLimit":true,"quotaContinuityDestinations":"codex"}"#
        ] {
            let decoded = SpaceDefaultsStore.decode(Data(malformed.utf8))
            XCTAssertFalse(decoded.isWritable, malformed)
            XCTAssertEqual(decoded.defaults.effectiveQuotaContinuityMode, .off, malformed)
            XCTAssertEqual(decoded.defaults.continuesAtPlanLimit, false, malformed)
        }
    }

    func testQuotaRoleOptInsStayOffByDefaultAndFailClosed() throws {
        let store = try store()
        // Legacy continueAtPlanLimit=true must NEVER implicitly opt in Lead, kept agents, or Squads.
        try PrivateFileWrite.write(Data(#"{"schemaVersion":1,"continueAtPlanLimit":true}"#.utf8), to: store.fileURL)
        let legacy = store.load().defaults
        XCTAssertFalse(legacy.allowsLeadQuotaContinuity)
        XCTAssertFalse(legacy.allowsKeptQuotaContinuity)
        XCTAssertFalse(legacy.allowsSquadQuotaContinuity)
        XCTAssertFalse(legacy.quotaContinuityPolicy.isRoleAuthorized(.lead))
        XCTAssertFalse(legacy.quotaContinuityPolicy.isRoleAuthorized(.kept))
        XCTAssertFalse(legacy.quotaContinuityPolicy.isRoleAuthorized(.squad))
        XCTAssertFalse(legacy.quotaContinuityPolicy.isRoleAuthorized(.keptSquad))
        XCTAssertFalse(legacy.quotaContinuityPolicy.isRoleAuthorized(.cloud))
        XCTAssertTrue(legacy.quotaContinuityPolicy.isRoleAuthorized(.local))

        // Explicit opt-ins round-trip cleanly and authorize only their own roles.
        var optedIn = SpaceDefaults()
        optedIn.quotaContinuityMode = .automatic
        optedIn.quotaContinuityLead = true
        optedIn.quotaContinuityKept = true
        optedIn.quotaContinuitySquads = false
        _ = try store.save(optedIn, replacing: store.load()).get()
        let reloaded = store.load()
        XCTAssertEqual(reloaded.status, .loaded)
        XCTAssertTrue(reloaded.defaults.quotaContinuityPolicy.isRoleAuthorized(.lead))
        XCTAssertTrue(reloaded.defaults.quotaContinuityPolicy.isRoleAuthorized(.kept))
        XCTAssertFalse(reloaded.defaults.quotaContinuityPolicy.isRoleAuthorized(.squad))
        XCTAssertFalse(reloaded.defaults.quotaContinuityPolicy.isRoleAuthorized(.keptSquad), "Kept squad requires both kept and squads opt-ins")
        XCTAssertFalse(reloaded.defaults.quotaContinuityPolicy.isRoleAuthorized(.cloud), "Cloud stays strictly exclusive")

        // Unreadable or malformed role flags fail closed.
        XCTAssertFalse(SpaceDefaultsStore.unreadDefaults.allowsLeadQuotaContinuity)
        XCTAssertFalse(SpaceDefaultsStore.unreadDefaults.allowsKeptQuotaContinuity)
        XCTAssertFalse(SpaceDefaultsStore.unreadDefaults.allowsSquadQuotaContinuity)
        let bad = SpaceDefaultsStore.decode(Data(#"{"schemaVersion":1,"quotaContinuityMode":"invalid","quotaContinuityLead":true,"quotaContinuityKept":true,"quotaContinuitySquads":true}"#.utf8))
        XCTAssertFalse(bad.isWritable)
        XCTAssertFalse(bad.defaults.allowsLeadQuotaContinuity)
        XCTAssertFalse(bad.defaults.allowsKeptQuotaContinuity)
        XCTAssertFalse(bad.defaults.allowsSquadQuotaContinuity)
    }
}
