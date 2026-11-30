import Foundation

/// The day plan's tools (docs/design/plan.md), listed to a space's agents while its day plan is on
/// (`SpaceDefaults.plansTheDay`). The plan's rules go in their descriptions: the Lead's instructions are full.
enum PlanTools {
    static let readPlan = "read_plan"
    static let addToPlan = "add_to_plan"
    static let checkPlanLine = "check_plan_line"
    static let sortProposals = "sort_proposals"
    static let taskSteps = "task_steps"
    static let leadNames = [readPlan, addToPlan, checkPlanLine, sortProposals]
    static let taskNames = [taskSteps]
    static let names = leadNames + taskNames

    static var leadDefinitions: [[String: Any]] {
        [
            LeadTools.definition(
                readPlan, title: "Read the day plan",
                description: """
                    The space's day plan as Nirux keeps it: features, to-dos for the user, your own lines, sessions \
                    (planned, or a task's) with their steps, each with its id, then what you proposed that the user \
                    hasn't taken, yesterday's completed lines and recent history. Read it after a restart or a /clear rather than rebuilding the plan. When the user \
                    plans the day with you, read it, go round the running tasks and what your connectors reach \
                    (GitHub, Linear, Slack, mail, Figma), then propose each thing to do with add_to_plan, in its feature.
                    """,
                properties: [:], required: [], readOnly: true
            ),
            LeadTools.definition(
                addToPlan, title: "Add to the day plan",
                description: """
                    Add a line at the end of its place in the day plan the user sees, as you plan the day together. \
                    Nothing moves or goes by itself: only the user reorders or removes lines. With propose, it waits \
                    in the morning triage for the user to take or drop: use that for what you read in GitHub, Linear, \
                    Slack, mail or Figma, with source, url and why.
                    """,
                properties: [
                    "kind": ["type": "string", "enum": ["todo", "lead", "session", "step"], "description": """
                        todo: the user does it. lead: you do it yourself. session: work for a task, planned until \
                        it starts, or with task a running task's line. step: one action under a line.
                        """],
                    "title": ["type": "string", "description": "At most \(Plan.maxTitleLength) characters; a task's title for a session with task."],
                    "feature": ["type": "string", "description": "The feature it goes in, by name: a new name makes one at the end."],
                    "under": ["type": "string", "description": "A line's id from read_plan: for a step, or a sub-session in a step's place."],
                    "task": ["type": "string", "description": LeadTools.taskDescription
                        + " With session, that task's line; with step, a step under it (its line is made if missing)."],
                    "for_user": ["type": "boolean", "description": "A step the user does: it stops the task's agent until checked."],
                    "after": ["type": "string", "description": "A line's id: once it is checked, Nirux starts this planned session as "
                        + "start_task would, in the default repository. For another, start it yourself with start_task's plan_line."],
                    "detail": ["type": "string", "description": "What a planned session will do, as you would tell its agent."],
                    "source": ["type": "string", "description": "Where you read it: GitHub, Linear, Slack, Mail, Figma."],
                    "url": ["type": "string", "description": "A link to it, http or https."],
                    "why": ["type": "string", "description": "Why it belongs on the plan, in a few words."],
                    "propose": ["type": "boolean", "description": "true: the user takes or drops it in the triage."]
                ],
                required: ["kind"]
            ),
            LeadTools.definition(
                checkPlanLine, title: "Check a line of the day plan",
                description: """
                    Check a line of the day plan, or uncheck it with done false: your own lines once done, a to-do or \
                    a step for the user when they say it's done. A feature is done when its lines are. A checked line \
                    stays until the next morning.
                    """,
                properties: [
                    "line": ["type": "string", "description": "The line's id, as read_plan shows it."],
                    "done": ["type": "boolean", "description": "false unchecks it. Defaults to true."]
                ],
                required: ["line"]
            ),
            LeadTools.definition(
                sortProposals, title: "Take or drop proposals",
                description: """
                    Take or drop what you proposed, on the user's word only ("all but Figma"), as they would in the \
                    island: a line taken goes at the end of its place. A planned session taken whose line is checked \
                    starts by itself, as the answer says; start another with start_task's plan_line.
                    """,
                properties: [
                    "take": ["type": "array", "items": ["type": "string"], "description": "The ids of the proposals to add, as read_plan shows them."],
                    "drop": ["type": "array", "items": ["type": "string"], "description": "The ids of the proposals to drop."]
                ],
                required: []
            )
        ]
    }

    static var taskDefinitions: [[String: Any]] {
        [
            LeadTools.definition(
                taskSteps, title: "Your task's steps",
                description: """
                    Your task's steps in the space's day plan, which the user sees under your row. Add the steps you \
                    discover: they go at the end, and only the user reorders. Work them in order and check each one \
                    once done. A step for the user stops you: end your turn until they check it. Call it with nothing \
                    to read your steps back after a /clear.
                    """,
                properties: [
                    "add": ["type": "array", "items": ["type": "string"], "description": "Steps to add, in order, at most \(Plan.maxTitleLength) characters each."],
                    "for_user": ["type": "boolean", "description": "The steps added are the user's to do, such as a choice only they can make."],
                    "check": ["type": "array", "items": ["type": "string"], "description": "The ids of your steps that are done."]
                ],
                required: []
            )
        ]
    }
}

extension Plan.Store {
    /// Nil for a space id that isn't a plain name (see `SpaceBrief.directory`).
    init?(spaceID: String, stateDirectory: URL = Persistence.stateDirectory) {
        guard let folder = SpaceBrief.directory(spaceID: spaceID, stateDirectory: stateDirectory) else { return nil }
        self.init(fileURL: folder.appendingPathComponent(Self.fileName))
    }
}

/// The sidebar refreshes several times a second. Reuse its reading until the plan changes or the local day turns.
@MainActor
final class DayPlanFiles {
    private struct Files {
        let store: Plan.Store
        let defaults: FileBackedValue<SpaceDefaultsStore.Loaded>
        var day: Plan.Day?
        var zone: TimeZone?
        var reading: FileBackedValue<Plan.DayReading>?
        var retryAt: TimeInterval?
    }

    private var spaces: [String: Files] = [:]
    private let stateDirectory: URL

    init(stateDirectory: URL = Persistence.stateDirectory) {
        self.stateDirectory = stateDirectory
    }

    private func files(for id: String) -> Files? {
        if let files = spaces[id] { return files }
        guard let store = Plan.Store(spaceID: id, stateDirectory: stateDirectory),
              let defaults = SpaceDefaultsStore(spaceID: id, stateDirectory: stateDirectory) else { return nil }
        return Files(store: store, defaults: FileBackedValue(url: defaults.fileURL, read: { _ in defaults.load() }, write: { _, _ in }))
    }

    func reading(ofSpace spaceID: String, at date: Date = Date()) -> Plan.DayReading? {
        guard var files = files(for: spaceID) else { return nil }
        let store = files.store
        defer { spaces[spaceID] = files }
        let settings = files.defaults.value
        if settings.status == .unreadable { files.defaults.url = files.defaults.url }
        guard settings.defaults.plansTheDay else { return nil }
        let now = date.timeIntervalSince1970
        let zone = TimeZone.current
        if files.day.map({ ($0.start..<$0.end).contains(now) }) != true || files.zone != zone {
            let day = Plan.Day(at: date)
            files.day = day
            files.zone = zone
            files.retryAt = nil
            var needsTrim = true
            files.reading = FileBackedValue(url: store.fileURL, read: { _ in
                let reading = store.read(on: day, trimHistory: needsTrim)
                needsTrim = reading.readsAgain
                return reading
            }, write: { _, _ in })
        }
        guard let reading = files.reading else { return nil }
        if let retry = files.retryAt, now >= retry {
            reading.url = store.fileURL
            files.retryAt = nil
        }
        let result = reading.value
        if result.readsAgain {
            if files.retryAt == nil { files.retryAt = now + 5 }
        } else {
            files.retryAt = nil
        }
        return result
    }
}
