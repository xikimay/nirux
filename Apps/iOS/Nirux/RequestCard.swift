import NiruxCore
import SwiftUI

struct RequestCard: View {
    let page: RequestPage
    let list: TaskList
    @Binding var selected: Asked?
    @Binding var folded: Bool
    let open: (String) -> Void
    let review: (TaskRequest) -> Void
    let reply: (TaskRequest) -> Void

    var body: some View {
        let task = page.request.task
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button { open(task.id) } label: {
                    HStack(spacing: 8) {
                        if task.role != nil {
                            AgentBadge(character: task.role?.character, state: list.activity(task).pose, side: 32, isLead: task.role?.kind == .lead)
                                .padding(3)
                                .background { AgentPane(character: task.role?.character).clipShape(.circle) }
                        } else {
                            Image(systemName: "bubble.left").foregroundStyle(.tint)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(task.title).font(.subheadline.weight(.semibold))
                            Text(task.space?.name ?? task.agentName).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Open the task")
                if let next = page.next {
                    Button { selected = next.id } label: {
                        HStack(spacing: 5) {
                            Text("\(page.number) of \(page.total)").monospacedDigit()
                            Image(systemName: "chevron.right")
                        }
                        .font(.subheadline.weight(.semibold))
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Next request, \(next.task.title)")
                    .accessibilityValue("\(page.number) of \(page.total)")
                }
                Button { folded.toggle() } label: {
                    Image(systemName: folded ? "chevron.up" : "chevron.down")
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .accessibilityLabel(folded ? "Expand request" : "Collapse request")
                .buttonStyle(.borderless)
            }
            if !folded {
                RequestBody(request: page.request, list: list, review: review, reply: reply)
                    .id(page.request.id)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 6)
        .padding(.bottom, folded ? 6 : 14)
        .glassEffect(.regular, in: .rect(cornerRadius: 28))
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
        .onChange(of: page.request.id, initial: true) { selected = page.request.id }
    }
}

struct RequestBody: View {
    let request: TaskRequest
    let list: TaskList
    let review: (TaskRequest) -> Void
    let reply: (TaskRequest) -> Void
    @Environment(\.verticalSizeClass) private var vertical
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let task = request.task
        let wait = request.wait
        let lines: Int? = typeSize.isAccessibilitySize ? nil : vertical == .compact ? 1 : 3
        VStack(alignment: .leading, spacing: 10) {
            if list.isAnswered(wait, in: task) {
                Label("Answer received. Waiting for the agent to read it.", systemImage: "checkmark.circle")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else if list.isAnswering(wait, in: task) {
                ProgressView("Sending answer…")
            } else {
                switch wait.ask {
                case .permission(let tool, let summary):
                    Button { review(request) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("Asks to use \(tool)", systemImage: "hand.raised").font(.subheadline.weight(.semibold))
                            Text(summary).font(.caption.monospaced()).lineLimit(lines).foregroundStyle(.secondary)
                        }
                        .multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Review the full request")
                    let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout(spacing: 12))
                    layout {
                        Button(role: .destructive) { decide(false) } label: { Text("Deny").frame(maxWidth: .infinity) }
                            .buttonStyle(.glass)
                        Button {
                            if wait.pushesOrMerges { review(request) } else { decide(true) }
                        } label: {
                            Label(wait.pushesOrMerges ? "Review…" : "Allow", systemImage: wait.pushesOrMerges ? "faceid" : "checkmark")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                    }
                case .reply(let said):
                    Text(said ?? "The agent is waiting for your reply.").font(.headline).lineLimit(lines)
                    let drafted = list.notes.value.draftReplies(task.id).contains(wait.id)
                    let layout = typeSize.isAccessibilitySize || drafted ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout(spacing: 8))
                    layout {
                        Button("Hide on this iPhone") { list.setHidden(true, for: wait, in: task) }
                            .font(.subheadline.weight(.medium))
                            .buttonStyle(.glass)
                            .accessibilityHint("Restore this request from the conversation. Keeps your draft.")
                        Button { reply(request) } label: {
                            Text(drafted ? "Resume Draft" : "Reply")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                    }
                }
            }
            if let refusal = list.refusal(wait, in: task) {
                Text(refusal).font(.footnote).foregroundStyle(.orange)
            }
        }
        .controlSize(.large)
    }

    private func decide(_ allow: Bool) {
        let task = request.task
        let wait = request.wait
        let activation = list.notes.activation
        Task {
            guard list.notes.isActive(activation) else { return }
            await list.answer(task, .permission(wait: wait.id, allow: allow), wait: wait, among: list.waits(task))
        }
    }
}

struct PermissionNotice: View {
    let conflict: PermissionConflict
    let acknowledge: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Label(conflict.recorded ? "Allow was already recorded" : "Deny was already recorded", systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold))
                    .symbolRenderingMode(.multicolor)
                let chosen = conflict.chosen ? "Allow" : "Deny"
                Text("You chose \(chosen) for \(conflict.tool) in “\(conflict.title)”.").font(.footnote)
                Text(conflict.summary).font(.caption.monospaced()).lineLimit(2).foregroundStyle(.secondary)
                Text("Request \(conflict.id.wait)").font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            Button("OK", action: acknowledge).buttonStyle(.glass)
        }
        .padding(14)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
        .padding(.horizontal)
    }
}
