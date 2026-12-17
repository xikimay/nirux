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
                    Label(card.isLead ? "Lead thread" : card.agentName, systemImage: "laptopcomputer").font(.headline)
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
        if card.isLead {
            return "Requires Claude or Codex. Antigravity (agy) only shows cards.\n"
                + "Choose one iPhone in Space Settings › Defaults on Mac."
        }
        if activity == .stopped { return "Stopped. Resume on your Mac." }
        switch card.cli {
        case "claude", "codex":
            return "Thread unconfirmed. Check the agent’s terminal on your Mac."
        case "agy", "grok", "gemini", "opencode":
            return "\(card.agentName) threads aren’t available on iPhone. Use the terminal on your Mac."
        default:
            return "No compatible terminal found. Check the agent on your Mac."
        }
    }
}
