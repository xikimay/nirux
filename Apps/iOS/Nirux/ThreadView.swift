import NiruxCore
import SwiftUI

struct ThreadTitle: View {
    let task: NiruxCloud.TaskSummary
    let activity: TaskList.Activity
    @AppStorage("animatesInterface") private var animates = true

    var body: some View {
        HStack(spacing: 8) {
            if task.role?.kind == .agent {
                AgentBadge(
                    character: task.role?.character, state: activity.pose, side: 36,
                    moves: animates && (activity == .working || activity == .asking)
                )
                .padding(2)
                .background { AgentPane(character: task.role?.character).clipShape(.circle) }
                .accessibilityHidden(true)
            }
            VStack(alignment: task.role?.kind == .agent ? .leading : .center, spacing: 1) {
                Text(task.title).font(.headline)
                HStack(spacing: 4) {
                    Image(systemName: task.owner == .mac ? "laptopcomputer" : "cloud")
                    Text("\(task.owner == .mac ? "Mac" : "Cloud") · \(activity.title)").fontWeight(.medium)
                }
                .font(.caption)
                .foregroundStyle(.primary)
            }
            .lineLimit(1)
            .dynamicTypeSize(...DynamicTypeSize.large)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(task.title), \(TaskTitle.line(task, status: nil)), \(activity.title)")
        .accessibilityAddTraits(.isHeader)
    }
}

enum ThreadReading { case latest, earlier, newActivity }

struct ThreadView: View {
    let task: NiruxCloud.TaskSummary
    let list: TaskList
    let live: LiveTask
    let state: ThreadState
    @Binding var reading: ThreadReading
    @Binding var position: ScrollPosition
    let review: (NiruxCloud.Wait) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                ForEach(live.moments) { moment in
                    row(moment).padding(.horizontal, 20).id(moment.id)
                }
            }
            .scrollTargetLayout()
            .padding(.vertical, 16)
        }
        .scrollDismissesKeyboard(.interactively)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(reading == .latest ? .bottom : .top, for: .sizeChanges)
        .scrollPosition($position)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentSize.height + geometry.contentInsets.bottom - geometry.visibleRect.maxY < 28
        } action: { _, atEnd in
            guard atEnd || position.isPositionedByUser || position.viewID(type: Int.self) != nil else { return }
            if atEnd {
                reading = .latest
            } else if reading == .latest {
                reading = .earlier
            }
        }
        .onChange(of: live.moments.last) {
            if reading == .latest { position.scrollTo(edge: .bottom) } else { reading = .newActivity }
        }
        .overlay {
            if live.moments.isEmpty {
                ContentUnavailableView(
                    "Nothing Yet", systemImage: "text.bubble",
                    description: Text("What the agent says and does shows here as it happens.")
                )
            }
        }
        .background(scheme == .dark ? HomeBackground.night : Color(uiColor: .systemBackground))
    }

    @ViewBuilder private func row(_ moment: NiruxCloud.Moment) -> some View {
        switch moment {
        case .said(let seq, .user, let text, let images):
            ThreadReply(text: text, delivery: live.history.receipts[seq].map(ThreadDelivery.reply)) {
                ForEach(images, id: \.self) { ReplyPhoto(id: $0, task: task.id, list: list) }
            }
        case .said(let seq, .agent, let text, _):
            ThreadMessage(
                author: task.role?.kind == .agent ? task.title : task.agentName, text: text,
                question: state.reply.flatMap { live.history.questions[$0.id] } == seq,
                latest: seq == live.moments.last?.id
            )
        case .run(_, let steps, let skipped):
            StepRun(steps: steps, skipped: skipped)
        case .asked(_, let wait, let tool, let summary, let allowed):
            PermissionCard(
                tool: tool, summary: summary, allowed: allowed, wait: live.digest.waits.first { $0.id == wait }, task: task, list: list,
                waits: live.digest.waits, review: review
            )
        }
    }
}

private struct StepRun: View {
    let steps: [NiruxCloud.Step]
    let skipped: Int
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { open.toggle() } label: {
                HStack(spacing: 10) {
                    Image(systemName: "terminal").accessibilityHidden(true)
                    let count = steps.count + skipped
                    Text(count == 1 ? "1 step" : "\(count) steps").fontWeight(.medium)
                    Spacer()
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption.bold()).accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            if open {
                if skipped > 0 { Text("\(skipped) earlier steps not sent") }
                ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                    Label {
                        if case .tool(let name, let target) = step {
                            Text(name + (target.isEmpty ? "" : " " + target)).font(.footnote.monospaced())
                        } else {
                            Text(step.shown)
                        }
                    } icon: { Image(systemName: step.symbol) }
                    .textSelection(.enabled)
                }
            }
        }
        .font(.subheadline)
        .foregroundStyle(Color.primary.opacity(0.75))
        .padding(.horizontal, 14)
        .padding(.bottom, open ? 14 : 0)
        .background(.fill.quaternary, in: .rect(cornerRadius: 14))
    }
}
