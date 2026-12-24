import NiruxCore
import SwiftUI

/// Offers its first view the height that leaves the second, only measured, in full above the bottom of the screen.
struct FirstScreen: Layout {
    let height: CGFloat

    private func offer(_ width: CGFloat?, _ views: Subviews) -> ProposedViewSize {
        ProposedViewSize(width: width, height: max(0, height - views[1].sizeThatFits(.init(width: width, height: nil)).height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        subviews[0].sizeThatFits(offer(proposal.width, subviews))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        subviews[0].place(at: bounds.origin, proposal: offer(bounds.width, subviews))
        subviews[1].place(at: bounds.origin, proposal: .init(width: bounds.width, height: nil))
    }
}

struct AgentMenu: View {
    let agent: AgentRow
    let list: TaskList
    let stop: (AgentRow, NiruxCloud.DirectTurn) -> Void

    var body: some View {
        if let task = agent.task {
            // Why: the menu opens over the agent it is for.
            Section(agent.title) {
                FollowButton(list: list, task: task)
                if let turn = list.stopOffer(task) {
                    Button("Stop", systemImage: "stop.fill", role: .destructive) { stop(agent, turn) }.tint(.red)
                }
            }
        }
    }
}

struct AgentShelf: View {
    /// Compact shows every agent as a portrait, the Lead included. Only the user folds.
    enum Form { case full, compact, folded }

    let agents: [AgentRow]
    let list: TaskList
    let showsSpace: Bool
    let moves: Bool
    let form: Form
    let fold: (Bool) -> Void
    let open: (AgentRow) -> Void
    let stop: (AgentRow, NiruxCloud.DirectTurn) -> Void
    @Environment(\.dynamicTypeSize) private var size
    /// The width of a letter of a name, once shrunk.
    @ScaledMetric(relativeTo: .subheadline) private var letter: CGFloat = 5.6

    var body: some View {
        let people = agents.filter { !$0.isLead }
        VStack(spacing: 0) {
            Button { fold(form != .folded) } label: {
                ViewThatFits(in: .horizontal) {
                    heading(showsBadges: form == .folded)
                    VStack(alignment: .leading, spacing: 4) {
                        heading(showsBadges: false)
                        if form == .folded { badges }
                    }
                }
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .accessibilityValue(form == .folded ? "Collapsed" : "Expanded")
            .padding(.horizontal, 8)
            switch form {
            case .full:
                ForEach(agents.filter(\.isLead), id: \.displayID) { lead in
                    member(lead, horizontal: true, side: 72)
                        .padding(.horizontal, 6)
                        .padding(.bottom, 10)
                    if !people.isEmpty { Divider().overlay(.white.opacity(0.12)) }
                }
                if !people.isEmpty { grid(people, columns: columns(for: people), horizontal: size.isAccessibilitySize).padding(.vertical, 12) }
            case .compact:
                portraits.padding(.bottom, 10)
            case .folded:
                EmptyView()
            }
        }
        // Why: given less than its height, the portraits would overlap.
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    private func heading(showsBadges: Bool) -> some View {
        HStack(spacing: 7) {
            Text("Agents").font(.headline).fixedSize()
            Text(agents.count, format: .number).font(.subheadline.weight(.medium)).opacity(0.75).fixedSize()
            Spacer(minLength: 0)
            if showsBadges { badges }
            if form != .full && agents.contains(where: { list.activity($0) == .asking }) {
                Image(systemName: "bubble.left.fill").font(.caption).foregroundStyle(.orange).accessibilityLabel("Needs you")
            }
            Image(systemName: form == .folded ? "chevron.down" : "chevron.up").font(.caption).opacity(0.76)
        }
    }

    private var badges: some View {
        HStack(spacing: 2) {
            ForEach(agents.prefix(6), id: \.displayID) { agent in
                AgentBadge(character: agent.character, state: list.activity(agent).pose,
                           side: size.isAccessibilitySize ? 36 : 24, isLead: agent.isLead)
                    .opacity(list.activity(agent).opacity)
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder private var portraits: some View {
        if size.isAccessibilitySize {
            let widest = agents.map(nameWidth).max() ?? 0
            let columns = widest > 150 ? 1 : widest > 100 ? 2 : 3
            grid(agents, columns: columns, horizontal: columns == 1)
        } else {
            let asking = agents.first { list.activity($0) == .asking }?.displayID
            ViewThatFits(in: .horizontal) {
                portraitRow(least: 44, grows: true)
                ScrollViewReader { row in
                    ScrollView(.horizontal) { portraitRow(least: 60, grows: false) }
                        .scrollIndicators(.hidden)
                        .onChange(of: asking, initial: true) {
                            if let asking { row.scrollTo(asking) }
                        }
                }
            }
        }
    }

    private func portraitRow(least: CGFloat, grows: Bool) -> some View {
        HStack(alignment: .top, spacing: 2) {
            ForEach(agents, id: \.displayID) { agent in
                let width = min(96, max(least, nameWidth(agent)))
                member(agent, horizontal: false, side: 44).frame(minWidth: width, idealWidth: width, maxWidth: grows ? .infinity : width)
            }
        }
    }

    /// What the longest word of a name takes, once shrunk.
    private func nameWidth(_ agent: AgentRow) -> CGFloat {
        let words = agent.title.split(whereSeparator: \.isWhitespace).map { CGFloat($0.count) }
        return letter * max(words.first ?? 0, (words.dropFirst().max() ?? 0) * 0.7)
    }

    // Why: in a List row, a lazy grid drops agents once the text size changes.
    private func grid(_ agents: [AgentRow], columns: Int, horizontal: Bool) -> some View {
        let count = min(columns, agents.count)
        return VStack(spacing: 14) {
            ForEach(Array(stride(from: 0, to: agents.count, by: count)), id: \.self) { start in
                let row = agents[start..<min(start + count, agents.count)]
                HStack(alignment: .top, spacing: 6) {
                    ForEach(row, id: \.displayID) { agent in member(agent, horizontal: horizontal, side: 48) }
                    ForEach(row.count..<count, id: \.self) { _ in Color.clear.frame(height: 0) }
                }
            }
        }
    }

    private func columns(for people: [AgentRow]) -> Int {
        if size.isAccessibilitySize { return 1 }
        let names = people.map { $0.title.split(whereSeparator: \.isWhitespace) }
        let longest = names.joined().map(\.count).max() ?? 0
        if longest > 14 { return 2 }
        if showsSpace || longest > 8 || (size > .xxLarge && names.contains { $0.first?.count ?? 0 > 5 }) { return 3 }
        return 5
    }

    @ViewBuilder private func title(_ agent: AgentRow, horizontal: Bool) -> some View {
        let parts = agent.title.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        if !horizontal, let name = parts.first {
            words(name).font(.subheadline.weight(.semibold))
            if parts.count == 2 { words(parts[1]).font(.caption).opacity(0.82) }
        } else {
            Text(agent.title).font(agent.isLead ? .title2.bold() : .subheadline.weight(.semibold))
        }
    }

    /// Why: at large text sizes, a word wider than its column shrinks instead of breaking in two.
    private func words(_ text: Substring) -> some View {
        Text(text)
            .lineLimit(text.split(whereSeparator: \.isWhitespace).count)
            .minimumScaleFactor(0.6)
    }

    private func member(_ agent: AgentRow, horizontal: Bool, side: CGFloat) -> some View {
        let activity = list.activity(agent)
        let readOnly = agent.isLead && agent.task.flatMap { list.destination($0.id) } == nil
        let stopping = list.shownStop(agent)
        let layout = horizontal ? AnyLayout(HStackLayout(spacing: 13)) : AnyLayout(VStackLayout(spacing: 6))
        // Why: in the single List row that holds the agents, a contextMenu never opens.
        return Menu {
            AgentMenu(agent: agent, list: list, stop: stop)
        } label: {
            layout {
                AgentBadge(character: agent.character, state: activity.pose, side: side,
                           moves: moves && ![.stopped, .away].contains(activity), isLead: agent.isLead)
                    .accessibilityHidden(true)
                    .overlay(alignment: .bottomTrailing) {
                        if activity == .asking { mark("bubble.left.fill", Text("Needs you"), .orange) }
                        else if let stopping { mark(stopping.symbol, Text(stopping.title), .white) }
                        else if activity == .away { mark(activity.symbol(of: agent.task), Text(activity.title(of: agent.task)), .white) }
                        else if agent.task == nil { mark("lock.fill", Text("Profile only"), .white) }
                        else if readOnly { mark("book.closed.fill", Text("Read-only"), .white) }
                        else if activity == .working { mark("waveform", Text("Working"), .mint) }
                    }
                    .overlay(alignment: .topTrailing) {
                        if let task = agent.task { SessionMarks(list: list, task: task).tint(.white).shadow(radius: 2) }
                    }
                VStack(alignment: horizontal ? .leading : .center, spacing: 3) {
                    title(agent, horizontal: horizontal)
                        .multilineTextAlignment(horizontal ? .leading : .center)
                        .fixedSize(horizontal: false, vertical: true)
                    if showsSpace && (form != .compact || agents.count { $0.title == agent.title } > 1) {
                        Text(agent.space?.name ?? String(localized: "No Space")).font(.caption).opacity(0.8)
                            .lineLimit(form == .compact ? 1 : nil).minimumScaleFactor(form == .compact ? 0.6 : 1)
                    }
                    if horizontal {
                        Text([.asking, .away].contains(activity) ? activity.title(of: agent.task) : stopping?.title ?? (agent.task == nil ? String(localized: "Profile only") : readOnly ? String(localized: "Read-only") : activity.title))
                            .font(.subheadline).opacity(0.78)
                    }
                }
                if horizontal {
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption.weight(.medium)).opacity(0.8)
                }
            }
            .opacity(activity.opacity)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(.rect)
        } primaryAction: {
            open(agent)
        }
        .accessibilityHint(agent.task == nil ? "Open profile" : "Open session")
    }

    private func mark(_ symbol: String, _ label: Text, _ color: Color) -> some View {
        Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(color)
            .frame(width: 18, height: 18).background(HomeBackground.night, in: .circle)
            .accessibilityLabel(label)
    }
}
