import NiruxCore
import SwiftUI

struct SessionMarks: View {
    let list: TaskList
    let task: NiruxCloud.TaskSummary

    var body: some View {
        HStack(spacing: 5) {
            if list.notes.value.hasDraft(task.id) {
                Image(systemName: "pencil").accessibilityLabel("Draft")
            }
            if list.hasNews(task) {
                Image(systemName: "circle.fill").font(.caption2).accessibilityLabel("New activity")
            } else if list.notes.value.follows(task.id) {
                Image(systemName: "star.fill").accessibilityLabel("Following")
            }
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.tint)
        .fixedSize()
    }
}

struct SessionRow: View {
    let task: NiruxCloud.TaskSummary
    let list: TaskList
    let history: Bool
    let expanded: Bool
    let showsSpace: Bool
    let open: () -> Void
    let review: (TaskRequest) -> Void
    let reply: (TaskRequest) -> Void
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let requests = list.requests(task)
        let detailed = expanded || requests.count > 1
        let preview = SessionPreview(journal: list.journal(of: task), question: list.digests[task.id]?.question)
        let layout = size > .xxLarge ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 6))
        VStack(alignment: .leading, spacing: 8) {
            layout {
                Button(action: open) {
                    TaskTitle(task: task, list: list, history: history, showsSpace: showsSpace,
                              preview: preview, request: detailed ? nil : requests.first)
                }
                .buttonStyle(.plain)
                if !detailed, let request = requests.first { shortcut(request) }
            }
            if detailed {
                ForEach(requests) { request in
                    RequestBody(request: request, list: list, review: review, reply: reply)
                }
            }
        }
        .padding(.vertical, 3)
        .swipeActions(edge: .leading) { FollowButton(list: list, task: task) }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) { visibility }
        .contextMenu {
            FollowButton(list: list, task: task)
            visibility
        }
    }

    @ViewBuilder private var visibility: some View {
        if let wait = list.digests[task.id]?.question, TaskList.status(task) != .stopped,
           !list.unread.contains(task.id), !list.isAnswered(wait, in: task) {
            let hidden = list.isHidden(wait, in: task)
            Button(hidden ? "Show request again" : "Hide on this iPhone", systemImage: hidden ? "eye" : "eye.slash") {
                list.setHidden(!hidden, for: wait, in: task)
            }
            .disabled(list.isAnswering(wait, in: task))
        }
    }

    private func shortcut(_ request: TaskRequest) -> some View {
        let permission = if case .permission = request.wait.ask { true } else { false }
        let tint = permission ? (scheme == .dark ? Color.orange : Color(red: 0.62, green: 0.28, blue: 0.03)) : Color.accentColor
        return Button {
            if permission { review(request) } else { reply(request) }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: permission ? "hand.raised" : "bubble.left").accessibilityHidden(true)
                Text(permission ? "Permission" : "Question")
            }
            .font(.caption.weight(.semibold))
            .fixedSize(horizontal: !size.isAccessibilitySize, vertical: true)
            .padding(.horizontal, 8).padding(.vertical, 6)
            .foregroundStyle(tint)
            .background(tint.opacity(0.11), in: .capsule)
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(list.isAnswering(request.wait, in: task))
        .accessibilityHint(permission ? "Review the full request" : "Reply to the agent")
    }
}

struct TaskTitle: View {
    let task: NiruxCloud.TaskSummary
    let list: TaskList
    let history: Bool
    let showsSpace: Bool
    let preview: SessionPreview
    let request: TaskRequest?
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let activity = list.activity(task)
        let stale = list.unread.contains(task.id)
        let tint = activity == .working ? Color.green : activity == .asking ? Color.accentColor : .secondary
        HStack(spacing: 10) {
            if !size.isAccessibilitySize && request == nil {
                Image(systemName: activity == .idle ? "doc.text" : activity.symbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(tint)
                    .frame(width: 32, height: 34)
                    .background(tint.opacity(0.11), in: .rect(cornerRadius: 11))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(task.title).font(.headline).lineLimit(size.isAccessibilitySize ? nil : 2)
                    SessionMarks(list: list, task: task)
                }
                if showsSpace {
                    Text(task.space?.name ?? "No Space").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
                Group {
                    if stale && (list.landed == list.listed || request != nil) {
                        Label("Last known activity", systemImage: "wifi.slash")
                    }
                    if task.owner != task.wanted {
                        Text(activity == .stopped ? "Stopped · Transfer pending" : "Transfer pending")
                    } else if activity == .stopped && !history {
                        Text("Stopped · Check delivery")
                    } else if activity == .stopped || activity == .received || activity == .unknown || (activity == .asking && request == nil) {
                        Text(Self.line(task, status: nil) + " · " + activity.title)
                    }
                    if let change = preview.change {
                        switch change {
                        case .message(let text): Text(text)
                        case .step(let step): Label(step.shown, systemImage: step.symbol)
                        }
                    } else if request == nil && (activity == .working || activity == .idle) {
                        Text(Self.line(task, status: nil) + " · " + activity.title)
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(size.isAccessibilitySize ? nil : size > .large ? 2 : 1)
                if let request {
                    Group {
                        switch request.wait.ask {
                        case .permission(let tool, let summary):
                            Text(AgentText.clean(summary, maxLength: 180) ?? tool)
                                .foregroundStyle(.secondary)
                        case .reply:
                            Text(preview.question ?? "Waiting for a reply")
                                .foregroundStyle(.tint).fontWeight(.medium)
                        }
                    }
                    .font(.subheadline)
                    .lineLimit(size.isAccessibilitySize ? nil : 2)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityHint("\(Self.line(task, status: nil)), \(activity.title)")
    }

    /// "Claude online · idle": the agent, where it runs, and its status.
    static func line(_ task: NiruxCloud.TaskSummary, status: NiruxCloud.Status?) -> String {
        let place = task.owner == .mac ? "on your Mac" : "online"
        let said = switch status {
        case .working?: " · working"
        case .needsYou?: " · needs you"
        case .idle?: " · idle"
        case .stopped?: " · stopped"
        case nil: ""
        }
        return "\(task.agentName) \(place)\(said)"
    }
}
