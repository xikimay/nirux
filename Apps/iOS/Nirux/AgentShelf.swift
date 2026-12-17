import NiruxCore
import SwiftUI

struct AgentShelf: View {
    let agents: [AgentRow]
    let list: TaskList
    let showsSpace: Bool
    @Binding var expanded: Bool
    let open: (SessionRoute) -> Void
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        VStack(spacing: 0) {
            Button { expanded.toggle() } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        heading.fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 0)
                        legend.fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        heading
                        legend
                    }
                    .padding(.vertical, 6)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .font(.caption.weight(.medium))
                .frame(minHeight: 44)
                .contentShape(.rect)
                .padding(.horizontal, 14)
            }
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            if !expanded {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 0) {
                        ForEach(agents, id: \.displayID) { agent in
                            portrait(agent)
                                .containerRelativeFrame(.horizontal, count: columns, span: 1, spacing: 0)
                                .contextMenu {
                                    if let task = agent.task { FollowButton(list: list, task: task) }
                                }
                        }
                    }
                    .padding(.bottom, 12)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.hidden)
                .contentMargins(.horizontal, 7, for: .scrollContent)
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
    }

    private var heading: some View {
        HStack(spacing: 6) {
            Text("Agents").font(.headline)
            Text(agents.count, format: .number).monospacedDigit()
            Image(systemName: expanded ? "chevron.up" : "chevron.down")
            if !expanded && agents.count > columns {
                Image(systemName: "arrow.left.and.right").accessibilityLabel("Scroll for more agents")
            }
        }
    }

    @ViewBuilder private var legend: some View {
        if agents.contains(where: { $0.task == nil }) {
            HStack(spacing: 6) {
                Image(systemName: "lock").accessibilityHidden(true)
                Text("Profile only")
            }
        }
    }

    private var columns: Int {
        if size.isAccessibilitySize { return 2 }
        if showsSpace || agents.count <= 3 { return 3 }
        return size > .xLarge ? 4 : 6
    }

    private func portrait(_ agent: AgentRow) -> some View {
        let activity = list.activity(agent)
        return Button { open(SessionRoute(agent, in: list)) } label: {
            VStack(spacing: 4) {
                AgentBadge(character: agent.character, state: activity.pose, side: 38, isLead: agent.isLead)
                    .accessibilityHidden(true)
                    .overlay(alignment: .bottomTrailing) {
                        if agent.task == nil { mark("lock.fill", "Profile only", .white) }
                        else if agent.isLead, let task = agent.task, list.destination(task.id) == nil { mark("book.closed.fill", "Read-only", .white) }
                        else if activity == .asking { mark("bubble.left.fill", "Needs you", .orange) }
                        else if activity == .working { mark("waveform", "Working", .mint) }
                    }
                    .overlay(alignment: .topTrailing) {
                        if let task = agent.task {
                            SessionMarks(list: list, task: task).tint(.white).shadow(radius: 2)
                        }
                    }
                Text(agent.title).font(.caption.weight(.semibold))
                    .lineLimit(size.isAccessibilitySize ? 2 : 1)
                    .truncationMode(.middle)
                if showsSpace {
                    Text(agent.space?.name ?? "No Space")
                        .font(.caption2).foregroundStyle(.white.opacity(0.78))
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity)
            .contentShape(.rect)
        }
        .accessibilityHint(agent.task == nil ? "Open profile" : "Open session")
    }

    private func mark(_ symbol: String, _ label: String, _ color: Color) -> some View {
        Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(color)
            .frame(width: 17, height: 17).background(HomeBackground.night, in: .circle)
            .accessibilityLabel(label)
    }
}
