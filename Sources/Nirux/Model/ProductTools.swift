import Foundation

/// The tools of a space's product tasks (docs/design/product.md). The Lead's are listed once Product holds a task, and
/// a session's agent gets product_note while its session works for one. Their rules go in their descriptions: the
/// Lead's instructions are full.
enum ProductTools {
    static let readProduct = "read_product"
    static let proposeProduct = "propose_product"
    static let productNote = "product_note"
    static let names = [readProduct, proposeProduct, productNote]
    static let taskNames = [productNote]

    private static var noteText: [String: Any] { ["type": "string", "description": "At most \(ProductRegister.maxNoteLength) characters."] }

    static var leadDefinitions: [[String: Any]] {
        [
            LeadTools.definition(
                readProduct, title: "Read the product tasks",
                description: """
                    The space's product tasks, one line each: a promise to the user and where it stands (Brief, Build \
                    or Proof). With task, that one in full: its brief, what proves it and what a person saw, its \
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
                    drops it in Product, and starts its sessions; once taken, only the user changes it.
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
