import NiruxCore
import SwiftUI

struct SessionMarks: View {
    let list: TaskList
    let task: NiruxCloud.TaskSummary
    var showsDraft = true

    var body: some View {
        HStack(spacing: 5) {
            if showsDraft && list.notes.value.hasDraft(task.id) {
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

/// A session in a List, with the gestures its row answers to.
struct SessionRow: View {
    let card: SessionCard

    var body: some View {
        let (task, list) = (card.task, card.list)
        card
            .swipeActions(edge: .leading) { FollowButton(list: list, task: task) }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) { visibility(of: task, in: list) }
            .listRowSeparator(list.requests(task).isEmpty ? .automatic : .hidden)
            .contextMenu {
                if card.permission != nil { Button("Read thread", systemImage: "text.bubble", action: card.open) }
                FollowButton(list: list, task: task)
                visibility(of: task, in: list)
            }
    }

    @ViewBuilder private func visibility(of task: NiruxCloud.TaskSummary, in list: TaskList) -> some View {
        if let wait = list.digests[task.id]?.question, TaskList.status(task) != .stopped,
           !list.unread.contains(task.id), !list.isAnswered(wait, in: task) {
            let hidden = list.isHidden(wait, in: task)
            Button(hidden ? "Show request again" : "Hide on this iPhone", systemImage: hidden ? "eye" : "eye.slash") {
                list.setHidden(!hidden, for: wait, in: task)
            }
            .accessibilityHint(hidden ? Text(verbatim: "") : Text("Keeps your draft. Restore from the thread."))
            .disabled(list.isAnswering(wait, in: task))
        }
    }
}

struct SessionCard: View {
    static let margins = EdgeInsets(top: 5, leading: 3, bottom: 5, trailing: 3)

    let task: NiruxCloud.TaskSummary
    let list: TaskList
    let history: Bool
    let showsSpace: Bool
    let open: () -> Void
    let review: (TaskRequest) -> Void
    let reply: (TaskRequest) -> Void
    let read: (TaskRequest) -> Void
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.colorScheme) private var scheme

    /// The permission this card only asks to review, when it is all the session wants.
    var permission: (tool: String, summary: String)? {
        let requests = list.requests(task)
        let untouched = requests.allSatisfy { !list.isAnswering($0.wait, in: task) && list.refusal($0.wait, in: task) == nil }
        return requests.count == 1 && untouched ? requests.first?.permission : nil
    }

    var body: some View {
        let requests = list.requests(task)
        let permission = permission
        VStack(alignment: .leading, spacing: 8) {
            if requests.isEmpty {
                Button(action: open) {
                    TaskTitle(task: task, list: list, history: history, showsSpace: showsSpace)
                }
                .buttonStyle(.plain)
            } else if let permission, let request = requests.first {
                permissionButton(request, tool: permission.tool, summary: permission.summary)
            } else {
                sessionButton(singleQuestion: requests.count == 1 && requests.first?.permission == nil)
                ForEach(requests) { request in
                    RequestBody(request: request, list: list, review: review, reply: reply, read: read)
                }
            }
        }
        .padding(.horizontal, requests.isEmpty ? 3 : 16)
        .padding(.vertical, requests.isEmpty ? 7 : 12)
        .background {
            if !requests.isEmpty {
                if scheme == .dark, permission != nil {
                    Color.orange.opacity(0.09).clipShape(.rect(cornerRadius: 21))
                } else {
                    RowPane().clipShape(.rect(cornerRadius: 23))
                }
            }
        }
    }

    private func permissionButton(_ permission: TaskRequest, tool: String, summary: String) -> some View {
        let tint = Color(uiColor: Theme.Color.permission)
        return Button { review(permission) } label: {
            HStack(spacing: 12) {
                Image(systemName: "hand.raised").foregroundStyle(tint)
                    .frame(width: 35, height: 35)
                    .background(tint.opacity(0.12), in: .rect(cornerRadius: 12))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(task.title).font(.headline)
                    if showsSpace { Text(task.space?.name ?? String(localized: "No Space")).font(.caption.weight(.medium)) }
                    caveats
                    Text(summary).font(.subheadline).foregroundStyle(.secondary).lineLimit(size.isAccessibilitySize ? nil : 2)
                }
                SessionMarks(list: list, task: task)
                Spacer(minLength: 0)
                if size <= .xLarge {
                    Text("Permission").font(.caption.weight(.semibold)).foregroundStyle(tint)
                }
            }
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Review permission for \(tool)")
        .disabled(!permission.canDecide(in: list))
    }

    private func sessionButton(singleQuestion: Bool) -> some View {
        Button(action: open) {
            HStack(spacing: 10) {
                if !size.isAccessibilitySize {
                    Image(systemName: "doc.text")
                        .foregroundStyle(.tint)
                        .frame(width: 35, height: 35)
                        .background(.tint.opacity(0.13), in: .rect(cornerRadius: 12))
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(task.title).font(.headline)
                    if showsSpace {
                        Text(task.space?.name ?? String(localized: "No Space")).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    }
                    caveats
                }
                SessionMarks(list: list, task: task)
                Spacer(minLength: 0)
                if singleQuestion, !size.isAccessibilitySize {
                    HStack(spacing: 4) {
                        Image(systemName: "bubble.left")
                        if size <= .xxLarge { Text("Question") }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tint)
                    .accessibilityLabel("Question")
                }
            }
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private var caveats: some View {
        Group {
            if list.unread.contains(task.id) { Label("Last known activity", systemImage: "wifi.slash") }
            if task.owner != task.wanted { Text("Transfer pending") }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
}

struct TaskTitle: View {
    let task: NiruxCloud.TaskSummary
    let list: TaskList
    let history: Bool
    let showsSpace: Bool
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let preview = SessionPreview(journal: list.journal(of: task), question: list.digests[task.id]?.question)
        let activity = list.activity(task)
        let stale = list.unread.contains(task.id)
        let tint = activity == .working ? Color.green : activity == .asking ? Color.accentColor : .secondary
        HStack(spacing: 10) {
            if !size.isAccessibilitySize {
                Image(systemName: activity == .idle ? "doc.text" : activity == .away && task.owner == .cloud ? "server.rack" : activity.symbol)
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
                    Text(task.space?.name ?? String(localized: "No Space")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
                Group {
                    if stale && list.landed == list.listed {
                        Label("Last known activity", systemImage: "wifi.slash")
                    }
                    if task.owner != task.wanted {
                        Text(activity == .stopped ? "Stopped · Transfer pending" : "Transfer pending")
                    } else if activity == .stopped && !history {
                        Text("Stopped · Check delivery")
                    } else if activity == .stopped || activity == .received || activity == .away || activity == .unknown || activity == .asking {
                        Text(source + " · " + activity.title(of: task))
                    }
                    if let change = preview.change {
                        switch change {
                        case .message(let text): Text(text)
                        case .step(let step): Label(step.shown, systemImage: step.symbol)
                        }
                    } else if activity == .working || activity == .idle {
                        Text(source + " · " + activity.title(of: task))
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(size.isAccessibilitySize ? nil : size > .large ? 2 : 1)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityHint("\(source), \(activity.title(of: task))")
    }

    private var source: String {
        let place = task.owner == .mac ? String(localized: "on your Mac") : task.machine.map { String(localized: "on \($0.name)") } ?? String(localized: "online")
        return "\(task.agentName) \(place)"
    }
}
