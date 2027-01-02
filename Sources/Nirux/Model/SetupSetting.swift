import Foundation
import NiruxCore

/// A setting `change_setup` knows, and how far an agent may move it: a
/// display setting either way, a right only towards less of it. The rest is
/// the user's click, on a card (`SetupAsk`).
struct SetupSetting {
    struct Values {
        var space: SpaceDefaults
        var app: PersistedSettings
        var hasLead = false
        /// Until when, of the rights to merge: none for one given for good. One that is over has its end too, for Undo.
        var rightEnds: [MergeRight: Date] = [:]
    }

    /// As JSON gives it.
    enum Value: Equatable {
        case flag(Bool)
        case number(Double)
        case word(String)

        init?(_ json: Any) {
            switch json {
            case let flag as NSNumber where CFGetTypeID(flag) == CFBooleanGetTypeID(): self = .flag(flag.boolValue)
            case let number as NSNumber: self = .number(number.doubleValue)
            case let word as String: self = .word(word)
            default: return nil
            }
        }

        var json: String {
            switch self {
            case .flag(let on): String(on)
            case .number(let number): Int(exactly: number).map(String.init) ?? String(number)
            case .word(let word): "\"\(word)\""
            }
        }

        var label: String {
            switch self {
            case .flag(let on): on ? "on" : "off"
            case .number: json
            case .word(let word): word
            }
        }
    }

    /// Where the user finds it.
    enum Place: String {
        case lead = "Space Settings › Lead"
        case defaults = "Space Settings › Defaults"
        case safety = "Space Settings › Safety"
        case spaceGeneral = "Space Settings › General"
        case general = "Settings › General"
        case appearance = "Settings › Appearance"
        case agents = "Settings › Agents"
        case notifications = "Settings › Notifications"
        case cloud = "Settings › Nirux Cloud"

        var isSpaces: Bool { rawValue.hasPrefix("Space") }
    }

    /// Who moves a switch.
    enum Mover: Equatable {
        case agentEitherWay
        /// An agent to this side, the user to the other.
        case agentTo(Bool)
        case user
    }

    /// Copies a value the app keeps, for Undo.
    private typealias Field = (_ from: Values, _ to: inout Values) -> Void

    private static func field<Kept>(_ path: WritableKeyPath<Values, Kept>) -> Field { { $1[keyPath: path] = $0[keyPath: path] } }

    let name: String
    /// As the app labels it.
    let title: String
    let place: Place
    let choices: [Value]
    /// A value as the app names it.
    var label: (Value) -> String = \.label
    let value: (Values) -> Value
    /// Whether an agent may set the value, given those of now.
    let allows: (Value, Values) -> Bool
    let set: (Value, inout Values) -> Void
    private let fields: [Field]
    /// The one that has it on whatever it says, while that one is on.
    private var decidedBy: (Values) -> String? = { _ in nil }
    private var needsToo: (Values) -> String? = { _ in nil }

    /// The setting that `value` does nothing without, while that one is off. Going off needs none.
    func needs(_ value: Value, _ values: Values) -> String? {
        guard value != .flag(false) else { return nil }
        let isLeads = place == .lead && !isStaffing && !Self.followedByTasks.contains(name)
        return isLeads && !values.space.hasTeam ? Self.teamTitle : needsToo(values)
    }

    /// Why it would do nothing, in words to follow its name.
    func idles(_ value: Value, _ values: Values) -> String? {
        decidedBy(values).map { "does nothing while \($0) is on" } ?? needs(value, values).map { "does nothing without “\($0)”" }
    }

    /// Off, and still in the space's file (`GivenRights.counted`): off again takes it out.
    private func isLeftInTheFile(_ values: Values) -> Bool { right.map { values.space[keyPath: $0.key] == false } ?? false }

    func isSame(_ one: Values, _ other: Values) -> Bool { value(one) == value(other) && end(one) == end(other) }

    func copy(from: Values, to: inout Values) {
        fields.forEach { $0(from, &to) }
        if let right { to.rightEnds[right] = from.rightEnds[right] }
    }

    var right: MergeRight? { MergeRight(rawValue: name) }

    private func end(_ values: Values) -> Date? { right.flatMap { values.rightEnds[$0] } }

    func line(_ values: Values) -> String {
        line(value(values)) + (value(values) == .flag(true) ? end(values).map { " until \(MergeRule.time($0))" } ?? "" : "")
    }

    func line(_ value: Value) -> String { "\(title): \(label(value).shortModeName)" }

    /// What it may still go to: by an agent alone, and by the user's click on a card.
    func openChoices(_ values: Values) -> (agents: [Value], users: [Value]) {
        let open = decidedBy(values) == nil ? choices.filter { $0 != value(values) } : []
        return (open.filter { allows($0, values) }, open.filter { !allows($0, values) && isAskable($0) })
    }
}

// MARK: - An agent's call

extension SetupSetting {
    struct Change {
        let values: Values
        let changed: [SetupSetting]
        let already: [SetupSetting]
        /// Left for the user's click.
        let asks: [SetupAsk.Setting]
    }

    static func named(inSpace spaceID: String) -> [String: SetupSetting] {
        Dictionary(uniqueKeysWithValues: all(inSpace: spaceID).map { ($0.name, $0) })
    }

    /// `asked` over `values`, or why not: one refusal and nothing changes. The user's click is asked for what only it
    /// gives, and for what is `proposed`.
    static func apply(
        _ asked: [String: Any], proposed: Set<String> = [], to values: Values, inSpace spaceID: String
    ) -> Result<Change, LeadTools.ArgumentProblem> {
        let known = named(inSpace: spaceID)
        var (after, changed, already, asks, refusals) = (values, [SetupSetting](), [SetupSetting](), [SetupAsk.Setting](), [String]())
        for (name, json) in asked.sorted(by: { $0.key < $1.key }) {
            guard let setting = known[name] else {
                refusals.append("\(name) isn't a setting this tool changes: read_setup lists them. The user changes the others in Nirux's Settings.")
                continue
            }
            guard let value = Value(json), setting.choices.contains(value) else {
                refusals.append("\(name) takes \(setting.choices.map(\.json).joined(separator: ", ")).")
                continue
            }
            if let other = setting.decidedBy(values) {
                refusals.append("\(name) does nothing while \(other) is on: turning that one off is the user's click.")
                continue
            }
            if value == setting.value(values), !(value == .flag(false) && setting.isLeftInTheFile(values)) {
                already.append(setting)
            } else if setting.allows(value, values), !proposed.contains(name) {
                setting.set(value, &after)
                changed.append(setting)
            } else if setting.isAskable(value) {
                asks.append(.init(name: name, value: value, isProposed: proposed.contains(name)))
            } else {
                refusals.append("\(name) to \(value.json) is the user's click: “\(setting.title)” in \(setting.place.rawValue).")
            }
        }
        let wanted = asks.reduce(into: after) { known[$1.name]?.set($1.value, &$0) }
        refusals += asks.compactMap { asked in
            known[asked.name]?.needs(asked.value, wanted).map { "\(asked.name) does nothing without “\($0)”: ask for both, or for neither." }
        }
        guard refusals.isEmpty else {
            return .failure(.init(message: "Nothing was changed.\n" + refusals.map { "- " + $0 }.joined(separator: "\n")
                + "\nSay to the user what each click gives. Never write Nirux's files in its place."))
        }
        return .success(Change(values: after, changed: changed, already: already, asks: asks))
    }

    /// For read_setup: what may still change, one a line.
    static func openLines(_ values: Values, inSpace spaceID: String) -> [String] {
        func list(_ choices: [Value]) -> String { choices.map(\.json).joined(separator: ", ") }
        return all(inSpace: spaceID).compactMap { setting in
            let open = setting.openChoices(values)
            let ways = [open.agents.isEmpty ? nil : "you may set " + list(open.agents), open.users.isEmpty ? nil : "the user's click for " + list(open.users)]
            guard ways != [nil, nil] else { return nil }
            return "\(setting.name) (\(setting.title)): \(setting.value(values).json), " + ways.compactMap(\.self).joined(separator: ", ")
        }
    }
}

// MARK: - The settings

extension SetupSetting {
    static func all(inSpace spaceID: String) -> [SetupSetting] {
        [
            // Display and local alerts.
            app(\.app.animatesInterface, "animatesInterface", "Animate the interface", .appearance, .agentEitherWay),
            choice(
                \.app.interfaceTransparency, "interfaceTransparency", "Interface transparency", .appearance,
                InterfaceTransparency.allCases, unset: { _ in .defaultValue }, as: { .word($0.rawValue) }
            ),
            choice(
                \.app.terminalOpacity, "terminalOpacity", "Terminal background", .appearance,
                stride(from: 60.0, through: 100, by: 5).map { TerminalOpacity.clamped($0 / 100) }, unset: { _ in 1 }, as: { .number($0) }
            ),
            flag(\.app.claudeNoFlicker, "claudeNoFlicker", "No-flicker mode in Claude Code", .agents, byDefault: true, .agentEitherWay),
            choice(
                \.app.stuckAgentMinutes, "stuckAgentMinutes", "Flag unanswered requests after, in minutes", .agents,
                PersistedSettings.stuckAgentMinuteChoices, unset: { _ in PersistedSettings.defaultStuckAgentMinutes }, as: { .number(Double($0)) }
            ),
            app(\.app.agentCirclingHint, "agentCirclingHint", "Show “Stuck?” for repeated Claude failures", .agents, .agentEitherWay),
            // Off, it gives up what merged without asking.
            app(\.app.showCatchUp, "showCatchUp", "Show what happened after 15 minutes away", .notifications, .agentTo(true)),
            app(\.app.warnQuotaForecast, "warnQuotaForecast", "Warn before and at Claude or Codex usage limits", .notifications, .agentEitherWay),
            // Each sends something of a task to a model.
            app(\.app.alertOnlyWhenClaudeAsks, "alertOnlyWhenClaudeAsks", "Only alert when Claude needs me", .notifications, .agentTo(false)),
            app(\.app.showTurnStatus, "showTurnStatus", "Show a one-line status per task", .notifications, .agentTo(false)),
            app(\.app.triageCIFailures, "triageCIFailures", "Flag likely flaky CI failures", .notifications, .agentTo(false)),
            app(\.app.generateTaskNames, "generateTaskNames", "Name new tasks with Claude Haiku", .general, .agentTo(false)),
        ] + spaces(spaceID).filter { spaceID != WorkspaceProfile.defaultID || $0.place != .lead }
    }

    private static func spaces(_ spaceID: String) -> [SetupSetting] {
        [
            space(\.space.team, .team, teamTitle, .lead, byDefault: true, .user),
            SetupSetting(
                name: leadName, title: "Lead workspace", place: .lead, choices: [.flag(true)], value: { .flag($0.hasLead) },
                allows: { _, _ in false },
                set: { value, values in (values.hasLead, values.space.team) = (value == .flag(true), nil) },
                fields: [field(\.hasLead), field(\.space.team)]
            ),
            space(\.space.leadStartsTasks, .leadStartsTasks, "Starts tasks without asking", .lead, byDefault: true, .user),
            space(\.space.leadStartsMergeQueue, .leadStartsMergeQueue, "Allow Lead to start the merge queue", .lead, byDefault: false, .agentTo(false)),
            space(
                \.space.leadStartsMergeQueueWithoutLocalReview, .leadStartsMergeQueueWithoutLocalReview, "Allow without local code review", .lead,
                byDefault: false, .agentTo(false), needs: { $0.space.leadStartsMergeQueue == true ? nil : "Allow Lead to start the merge queue" }
            ),
            space(
                \.space.tasksQueuePullRequests, .tasksQueuePullRequests, "Allow tasks to queue their own pull request", .lead,
                byDefault: false, .agentTo(false)
            ),
            space(\.space.leadDailyPass, .leadDailyPass, "Daily pass", .lead, byDefault: true, .agentTo(false)),
            // Off, reviews look for less.
            space(\.space.reviewChecklist, .reviewChecklist, "Review checklist", .lead, byDefault: true, .user),
            space(\.space.leadGroupsResults, .leadGroupsResults, "Group task results", .lead, byDefault: true, .agentTo(false)),
            space(\.space.leadFreshStart, .leadFreshStart, "Fresh start after an idle hour", .lead, byDefault: true, .agentTo(false)),
            space(\.space.dayPlan, .dayPlan, "Day plan (preview)", .lead, byDefault: false, .agentTo(false)),
            space(\.space.prFollowUp, .prFollowUp, "Follow up on pull requests", .defaults, byDefault: true, .agentTo(false)),
            space(\.space.resumeWorkOnRelaunch, .resumeWorkOnRelaunch, "Resume work on relaunch", .defaults, byDefault: true, .agentTo(false)),
            app(
                \.space.continuesAtPlanLimit, SpaceDefaults.CodingKeys.continueAtPlanLimit.rawValue, handoffTitle, .defaults, .agentTo(false),
                fields: [field(\.space.quotaContinuityMode), field(\.space.continueAtPlanLimit)]
            ),
            handoffRole(\.space.quotaContinuityLead, .quotaContinuityLead, "Allow for Lead"),
            handoffRole(\.space.quotaContinuityKept, .quotaContinuityKept, "Allow for kept agents"),
            handoffRole(\.space.quotaContinuitySquads, .quotaContinuitySquads, "Allow for Squad seats"),
            space(
                \.space.tasksManageSpaces, .tasksManageSpaces, "Tasks can manage spaces", .defaults,
                byDefault: SpaceDefaults.tasksManageSpacesByDefault(inSpace: spaceID), .agentTo(false)
            ),
            // Off, subagents may run a dearer model.
            space(
                \.space.claudeModelSplit, .claudeModelSplit, "Use Fable for new Lead sessions and Opus for all Claude subagents", .defaults,
                byDefault: true, .user
            ),
            space(\.space.knowledgeBricks, .knowledgeBricks, "Give agents the space’s bricks", .defaults, byDefault: true, .agentTo(false)),
            space(
                \.space.cloudJournal, .cloudJournal, "Show tasks in Nirux Cloud", .defaults, byDefault: false, .agentTo(false),
                clearing: { ($0.cloudAgentProfiles, $0.cloudLeadProfileID) = (nil, nil) },
                fields: [field(\.space.cloudAgentProfiles), field(\.space.cloudLeadProfileID)],
                decidedBy: { $0.app.showsAllSpacesInCloud ? "“Show all my spaces” in Settings › Nirux Cloud" : nil }
            ),
            space(
                \.space.cloudAgentProfiles, .cloudAgentProfiles, "Show agent profiles on iPhone", .defaults, byDefault: false, .agentTo(false),
                needs: { $0.showsTasksInCloud ? nil : "Show tasks in Nirux Cloud" }
            ),
            space(
                \.space.claudeTrustsRepositories, .claudeTrustsRepositories, "Trust this space’s repositories in auto mode", .safety,
                byDefault: ClaudeSpaceSettings.Part.trustRepositories.isOnByDefault, .agentTo(false)
            ),
            space(
                \.space.claudeDeniesIrreversible, .claudeDeniesIrreversible, "Refuse what can’t be undone", .safety,
                byDefault: ClaudeSpaceSettings.Part.denyIrreversible.isOnByDefault, .agentTo(true)
            ),
            // On, Claude Code may stop asking before a command (autoAllowBashIfSandboxed).
            space(
                \.space.claudeSandbox, .claudeSandbox, "Run commands in Claude Code’s sandbox", .safety,
                byDefault: ClaudeSpaceSettings.Part.sandbox.isOnByDefault, .user
            ),
            // Off, it deletes copies.
            space(\.space.keepsConversations, .keepsConversations, "Keep conversations", .spaceGeneral, byDefault: true, .user),
            mode(\.space.claudeLaunchMode, .claudeLaunchMode, "Claude Code permissions", ClaudeLaunchMode.choices(keeping: nil)) { $0.claudeLaunchMode ?? .default },
            mode(\.space.codexLaunchMode, .codexLaunchMode, "Codex mode", CodexLaunchMode.allCases) { $0.codexLaunchMode ?? .default },
            mode(\.space.agyLaunchMode, .agyLaunchMode, "Antigravity mode", AgyLaunchMode.allCases) { $0.agyLaunchMode ?? .auto },
            choice(
                \.space.taskBudget, SpaceDefaults.CodingKeys.taskBudget.rawValue, "Task budget (7 days)", .defaults,
                SpaceDefaults.taskBudgetChoices, unset: { _ in SpaceDefaults.defaultTaskBudget }, as: { .number(Double($0)) },
                named: { $0 == 0 ? "Off" : UsageText.tokens($0) }
            ) { budget, now in budget > 0 && (now == 0 || budget < now) },
        ]
    }

    private static let teamTitle = "Lead and team"
    private static let handoffTitle = "Quota handoff › Automatic"
    /// The Lead's settings that count without one.
    private static let followedByTasks = [SpaceDefaults.CodingKeys.leadStartsTasks, .reviewChecklist].map(\.rawValue)
    /// The Lead at work, which no file holds.
    static let leadName = "lead"

    var readsTurns: Bool { ["alertOnlyWhenClaudeAsks", "showTurnStatus"].contains(name) }

    /// The team and its Lead open and close workspaces.
    var isStaffing: Bool { [SpaceDefaults.CodingKeys.team.rawValue, Self.leadName].contains(name) }

    // MARK: Each kind

    private static func app(
        _ path: WritableKeyPath<Values, Bool>, _ name: String, _ title: String, _ place: Place, _ mover: Mover, fields: [Field] = []
    ) -> SetupSetting {
        SetupSetting(
            name: name, title: title, place: place, choices: [.flag(true), .flag(false)], value: { .flag($0[keyPath: path]) },
            allows: { value, _ in mover.allows(value) },
            set: { value, values in values[keyPath: path] = value == .flag(true) }, fields: [field(path)] + fields
        )
    }

    private static func handoffRole(_ path: WritableKeyPath<Values, Bool?>, _ key: SpaceDefaults.CodingKeys, _ title: String) -> SetupSetting {
        space(
            path, key, "Quota handoff › \(title)", .defaults, byDefault: false, .agentTo(false),
            needs: { $0.space.effectiveQuotaContinuityMode == .off ? handoffTitle : nil }
        )
    }

    private static func space(
        _ path: WritableKeyPath<Values, Bool?>, _ key: SpaceDefaults.CodingKeys, _ title: String, _ place: Place,
        byDefault: Bool, _ mover: Mover, clearing: @escaping (inout SpaceDefaults) -> Void = { _ in }, fields: [Field] = [],
        decidedBy: @escaping (Values) -> String? = { _ in nil }, needs: @escaping (Values) -> String? = { _ in nil }
    ) -> SetupSetting {
        flag(path, key.rawValue, title, place, byDefault: byDefault, mover, clearing: clearing, fields: fields, decidedBy: decidedBy, needs: needs)
    }

    /// Nothing is written for the default. `clearing`: what goes with it
    /// once off, kept by `fields`.
    private static func flag(
        _ path: WritableKeyPath<Values, Bool?>, _ name: String, _ title: String, _ place: Place, byDefault: Bool, _ mover: Mover,
        clearing: @escaping (inout SpaceDefaults) -> Void = { _ in }, fields: [Field] = [],
        decidedBy: @escaping (Values) -> String? = { _ in nil }, needs: @escaping (Values) -> String? = { _ in nil }
    ) -> SetupSetting {
        SetupSetting(
            name: name, title: title, place: place, choices: [.flag(true), .flag(false)],
            value: { .flag(decidedBy($0) != nil || $0[keyPath: path] ?? byDefault) }, allows: { value, _ in mover.allows(value) },
            set: { value, values in
                values[keyPath: path] = value == .flag(byDefault) ? nil : value == .flag(true)
                if let right = MergeRight(rawValue: name) { values.rightEnds[right] = nil }
                if value == .flag(false) { clearing(&values.space) }
            },
            fields: [field(path)] + fields, decidedBy: decidedBy, needsToo: needs
        )
    }

    /// One of `options`, `unset` while the user chose none. Written even when
    /// it is that one: a mode stays when Settings' changes.
    private static func choice<Option: Equatable>(
        _ path: WritableKeyPath<Values, Option?>, _ name: String, _ title: String, _ place: Place, _ options: [Option],
        unset: @escaping (Values) -> Option, as value: @escaping (Option) -> Value, named label: ((Option) -> String)? = nil,
        allows: @escaping (_ option: Option, _ now: Option) -> Bool = { _, _ in true }
    ) -> SetupSetting {
        SetupSetting(
            name: name, title: title, place: place, choices: options.map(value),
            label: { asked in label.flatMap { options.first { value($0) == asked }.map($0) } ?? asked.label },
            value: { value($0[keyPath: path] ?? unset($0)) },
            allows: { asked, values in
                options.first { value($0) == asked }.map { allows($0, values[keyPath: path] ?? unset(values)) } ?? false
            },
            set: { asked, values in values[keyPath: path] = options.first { value($0) == asked } },
            fields: [field(path)]
        )
    }

    /// A launch mode of the space, only to one that asks more.
    private static func mode<Mode: PermissionMode>(
        _ path: WritableKeyPath<Values, Mode?>, _ key: SpaceDefaults.CodingKeys, _ title: String, _ options: [Mode],
        settings: @escaping (PersistedSettings) -> Mode
    ) -> SetupSetting {
        choice(
            path, key.rawValue, title, .defaults, options,
            unset: { settings($0.app) }, as: { .word($0.rawValue) }, named: \.displayName
        ) { mode, now in
            // Under a configuration Nirux doesn't read, only reading alone is surely stricter.
            mode.reach.map { $0 < now.reach ?? 1 } ?? false
        }
    }
}

private extension SetupSetting.Mover {
    func allows(_ value: SetupSetting.Value) -> Bool {
        switch self {
        case .agentEitherWay: true
        case .agentTo(let side): value == .flag(side)
        case .user: false
        }
    }
}

/// How much an agent does without asking: 0 only reads. Nil: the agent's
/// own configuration says, which Nirux doesn't read.
private protocol PermissionMode: Equatable, RawRepresentable<String> {
    var reach: Int? { get }
    var displayName: String { get }
}

extension ClaudeLaunchMode: PermissionMode {
    fileprivate var reach: Int? {
        switch self {
        case .default: nil
        case .plan: 0
        case .dontAsk: 1
        case .manual: 2
        case .acceptEdits: 3
        case .auto: 4
        case .bypassPermissions, .skipPermissions: 5
        }
    }
}

extension CodexLaunchMode: PermissionMode {
    fileprivate var reach: Int? {
        switch self {
        case .default: nil
        case .readOnly: 0
        case .workspaceWrite: 1
        case .fullAccess: 2
        case .fullAuto, .bypass: 3
        }
    }
}

extension AgyLaunchMode: PermissionMode {
    fileprivate var reach: Int? {
        switch self {
        case .default: nil
        case .plan: 0
        case .acceptEdits: 1
        case .auto: 2
        case .bypassPermissions: 3
        }
    }
}
