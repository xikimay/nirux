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
                        character: card.character, state: activity.pose, side: 100,
                        moves: animates && !reduceMotion && (card.isLead || activity != .unknown) && ![.stopped, .away].contains(activity), isLead: card.isLead
                    )
                    Text(card.title).font(.title.bold())
                    Label(card.space.name, systemImage: "square.stack.3d.up").foregroundStyle(.secondary)
                    Label("Profile only", systemImage: "lock")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(.black.opacity(0.23), in: .capsule)
                    if !card.isLead {
                        Label(activity.title, systemImage: activity.symbol).foregroundStyle(activity.tint)
                    }
                }
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
                .padding(20)
                .frame(maxWidth: .infinity)
                .background(AgentPane(character: card.character))
                .clipShape(.rect(cornerRadius: 28))
                .environment(\.colorScheme, .dark)
                VStack(alignment: .leading, spacing: 10) {
                    Label(card.isLead ? String(localized: "Lead thread") : card.agentName, systemImage: "laptopcomputer").font(.headline)
                    Text(reason).foregroundStyle(Color.primary.opacity(0.78))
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

    private var reason: LocalizedStringKey {
        if card.isLead {
            return """
                On your Mac, open Space Settings › Defaults and choose Share Lead thread…
                Select this paired iPhone for this space.
                """
        }
        if activity == .stopped { return "Stopped. Resume on your Mac." }
        if activity == .away { return "Its Mac is away. Its status comes back when it does." }
        switch card.cli {
        case "claude", "codex":
            return "Thread unconfirmed. Check the agent’s terminal on your Mac."
        case "agy":
            return "No thread on this iPhone yet. Use the agent’s terminal on your Mac."
        case "grok", "gemini", "opencode":
            return "\(card.agentName) threads aren’t available on iPhone. Use the terminal on your Mac."
        default:
            return "No compatible terminal found. Check the agent on your Mac."
        }
    }
}
