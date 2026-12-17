import Foundation

enum ProductTools {
    static let readProduct = "read_product"
    static let proposeProduct = "propose_product"
    static let productNote = "product_note"
    static let linkProduct = "link_product"
    static let names = [readProduct, proposeProduct, linkProduct, productNote]
    static let taskNames = [productNote]

    static var start: [String: Any] {
        [
            "type": "object", "additionalProperties": false, "required": ["launch"],
            "description": """
                Always include when taking on a product request. Read Product first. Use task for an existing brief, \
                even a proposal, including its fixes. Otherwise supply key, title and criteria. Keep launch identical \
                on retry, change only for an intentional additional session. Keys are stable within this space. \
                Omit product for questions and independent technical work.
                """,
            "properties": [
                "task": ["type": "string", "description": "Existing reference from read_product, e.g. P-9."],
                "key": ["type": "string", "description": "Unique request key for a new brief, e.g. phone-reply."],
                "title": ["type": "string", "description": "Short user-facing outcome for a new brief."],
                "brief": ["type": "string"],
                "criteria": ["type": "array", "items": ["type": "string"]],
                "launch": ["type": "string", "description": "Unique start key, e.g. phone-reply-mac. 1–96 ASCII letters, digits, dot, _ or -."]
            ] as [String: Any]
        ]
    }

    private static var noteText: [String: Any] { ["type": "string", "description": "At most \(ProductRegister.maxNoteLength) characters."] }

    static var leadDefinitions: [[String: Any]] {
        [
            LeadTools.definition(
                readProduct, title: "Read the product tasks",
                description: """
                    The space's product tasks, one line each: a promise to the user and where it stands (To do, In progress \
                    or To test). With task, that one in full: its brief, what proves it and what a person saw, its \
                    sessions, its pull requests and the notes. Nobody sets a status: only a person checks a criterion \
                    or confirms a delivery, and merged is not delivered. list_tasks says what the sessions do now.
                    """,
                properties: ["task": ["type": "string", "description": "A product task, like P-3."]], required: [], readOnly: true
            ),
            LeadTools.definition(
                proposeProduct, title: "Propose a product task",
                description: """
                    Propose a product task, or with task change one you proposed that the user hasn't taken: what is \
                    left out stays. Read them first, so as not to propose one twice. The user takes it, rewrites it or \
                    drops it in Product. When work starts, use start_task with product.task. Only the user edits active briefs.
                    """,
                properties: [
                    "task": ["type": "string", "description": "One you proposed, like P-3. Leave out for a new one."],
                    "title": ["type": "string", "description": "At most \(Plan.maxTitleLength) characters."],
                    "brief": ["type": "string", "description": "What will be true for the user once it is delivered, in at most "
                        + "\(ProductRegister.maxDetailLength) characters."],
                    "criteria": ["type": "array", "items": ["type": "string"], "description": "What a person will check on a real build, at most "
                        + "\(ProductRegister.maxCriteria) of \(ProductRegister.maxCriterionLength) characters each. They replace the ones before."],
                    "priority": ["type": "string", "enum": ProductRegister.Priority.allCases.map(\.rawValue)],
                    "linear": ["type": "string", "description": "The address of its Linear issue."]
                ],
                required: []
            ),
            LeadTools.definition(
                linkProduct, title: "Link existing work to Product",
                description: """
                    Without arguments, list session IDs in this space including archived work. Link only known IDs \
                    to an existing Product reference. Never infer from title or text. For ambiguity use suggest to \
                    offer the links to the user in Product. New sessions use start_task with product instead.
                    """,
                properties: [
                    "task": ["type": "string"], "sessions": ["type": "array", "items": ["type": "string"]],
                    "suggest": ["type": "boolean", "description": "Leave these sessions for the user to accept or dismiss."]
                ], required: []
            ),
            LeadTools.definition(
                productNote, title: "Note on a product task",
                description: """
                    Keep a note on a product task, for the sessions that follow: a decision, or what you read about it \
                    elsewhere. It changes nothing in where the task stands.
                    """,
                properties: ["task": ["type": "string", "description": "A product task, like P-3."], "text": noteText], required: ["task", "text"]
            )
        ]
    }

    static var taskDefinitions: [[String: Any]] {
        [
            LeadTools.definition(
                productNote, title: "Note what your session learned",
                description: """
                    Your session works for a product task of the user. Note what the next session on it needs and can't \
                    read in the code: a dead end, a decision and why, what is left. Once or twice a session, not a log. \
                    It changes nothing in where the task stands: only a person checks and delivers.
                    """,
                properties: [
                    "text": noteText,
                    "task": ["type": "string", "description": "Which one, like P-3, when your session works for several."]
                ],
                required: ["text"]
            )
        ]
    }
}

extension ProductRegister.Store {
    init?(spaceID: String, stateDirectory: URL = Persistence.stateDirectory) {
        guard let folder = SpaceBrief.directory(spaceID: spaceID, stateDirectory: stateDirectory) else { return nil }
        self.init(fileURL: folder.appendingPathComponent("product.json"))
    }
}
