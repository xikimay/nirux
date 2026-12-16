import NiruxCore
import SwiftUI

struct AgentCard: View {
    let card: NiruxCloud.AgentPresence
    let activity: TaskList.Activity
    @AppStorage("animatesInterface") private var animates = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 12) {
                    AgentBadge(
                        character: card.character, state: activity.pose, side: 112,
                        moves: animates && !reduceMotion && activity != .unknown && activity != .stopped, isLead: card.isLead
                    )
                    Text(card.title).font(.title.bold())
                    Label(card.space.name, systemImage: "square.stack.3d.up").foregroundStyle(.secondary)
                    if card.isLead {
                        Label("Read-only", systemImage: "lock")
                    } else {
                        Label(activity.title, systemImage: activity.symbol).foregroundStyle(activity.tint)
                    }
                }
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
                .padding(24)
                .frame(maxWidth: .infinity)
                .background(AgentPane(character: card.character))
                .clipShape(.rect(cornerRadius: 28))
                .environment(\.colorScheme, .dark)
                VStack(alignment: .leading, spacing: 10) {
                    Label(card.isLead ? "On your Mac" : card.agentName, systemImage: "laptopcomputer").font(.headline)
                    Text(reason).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
            }
            .padding()
        }
        .background(HomeBackground())
        .navigationTitle(card.isLead ? "Lead" : "Agent")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var reason: String {
        if card.isLead { return "Only your Mac shows the Lead’s activity and conversation. Open this space on your Mac to talk to the Lead." }
        if activity == .stopped { return "This agent is stopped. Resume it on your Mac." }
        switch card.cli {
        case "claude", "codex":
            return "Your Mac hasn’t confirmed a shared conversation for this agent. Check its terminal on your Mac."
        case "agy", "grok", "gemini", "opencode":
            return "Nirux can show this agent, but conversations with \(card.agentName) aren’t available on iPhone. Open the terminal on your Mac."
        default:
            return "Nirux couldn’t identify a compatible terminal. Check this agent on your Mac."
        }
    }
}
