import Foundation

/// The tool of a task kept as an agent (Promote to Agent…), its space's
/// team on or off, as the searches are: wake_me notes its next wake. The
/// Nirux MCP server lists it to a kept task's agent alone; the app checks
/// each call (NiruxShellView+Wakes).
enum ResidentTools {
    static let wakeMe = "wake_me"

    /// Its role, after the server's own instructions.
    static let instructions = """
        The user keeps this task as an agent: a conversation ends, its folder stays. Before resting, write what you need \
        next time in your memory notes and note your next wake with wake_me if the subject needs one. End on a question \
        only when the user is needed. In a repository, start each new piece of work on a new branch once your pull \
        request has merged.
        """

    static var definition: [String: Any] {
        LeadTools.definition(
            wakeMe, title: "Note your next wake",
            description: """
                Note when Nirux wakes you next, and why: at that time it types the reason into your prompt, in a new \
                conversation if you rested over an hour with a heavy context, so write your notes first. One wake at a \
                time: a new one replaces it. From 15 minutes to a year away. For "every morning", note tomorrow morning \
                at each wake. It waits while the user types, a dialog is open or your last message asks them something, \
                past the space's week budget, and past \(AgentWake.dailyCap) wakes of your own in a day.
                """,
            properties: [
                "at": ["type": "string", "description": "Local date and time, 2026-12-12T09:00, or with an offset (2026-12-12T08:00:00Z)."],
                "reason": [
                    "type": "string",
                    "description": "What it is for, in a few words (at most \(AgentWake.maxReasonLength) characters): "
                        + "typed into your prompt and shown on your row."
                ]
            ],
            required: ["at", "reason"]
        )
    }
}
