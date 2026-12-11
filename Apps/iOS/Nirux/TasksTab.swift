import NiruxCore
import SwiftUI

/// The tasks of one space or all: what needs the user first, then what works.
struct TasksTab: View {
    @Bindable var list: TaskList
    let phone: Phone
    @State private var replying: Replying?
    @State private var confirmingUnpair = false

    struct Replying: Identifiable {
        let task: NiruxCloud.TaskSummary
        let wait: NiruxCloud.Wait
        var id: String { wait.id }
    }

    var body: some View {
        NavigationStack {
            List {
                if let failure = list.failure {
                    Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                section("Needs You", list.needsYou) { task in
                    NeedsYouRow(task: task, list: list) { wait, allow in
                        Task { await list.answer(task, .permission(wait: wait.id, allow: allow), wait: wait) }
                    } reply: { replying = Replying(task: task, wait: $0) }
                }
                section("Working", list.working) { task in
                    VStack(alignment: .leading, spacing: 8) {
                        TaskTitle(task: task)
                        StepChips(steps: list.digests[task.id]?.steps ?? [])
                    }
                }
                section("Others", list.others) { TaskTitle(task: $0) }
            }
            .overlay {
                if !list.loaded {
                    ProgressView()
                } else if list.shown.isEmpty && list.failure == nil {
                    ContentUnavailableView("No Tasks", systemImage: "tray", description: Text("Tasks you start in Nirux Cloud show here."))
                }
            }
            .navigationTitle(list.shownSpace?.name ?? "Tasks")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { spaceMenu }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("More", systemImage: "ellipsis") {
                        Button("Unpair This iPhone", systemImage: "iphone.slash", role: .destructive) { confirmingUnpair = true }
                    }
                }
            }
            .refreshable { await list.load() }
            .task {
                while !Task.isCancelled {
                    await list.load()
                    try? await Task.sleep(for: .seconds(10))
                }
            }
            .sheet(item: $replying) { replying in
                ReplySheet(replying: replying, refusal: list.refusals[replying.wait.id]) { text in
                    await list.answer(replying.task, .message(text, answers: replying.wait.id), wait: replying.wait)
                }
            }
            .confirmationDialog("Unpair this iPhone?", isPresented: $confirmingUnpair, titleVisibility: .visible) {
                Button("Unpair", role: .destructive) { Task { await phone.unpair() } }
            } message: {
                Text("To use Nirux here again, pair it from your Mac.")
            }
        }
    }

    private var spaceMenu: some View {
        Menu {
            Picker("Space", selection: Binding { list.shownSpace?.id } set: { list.space = $0 }) {
                Text("All Spaces").tag(String?.none)
                ForEach(list.spaces, id: \.id) { Text($0.name).tag(Optional($0.id)) }
            }
        } label: {
            Label("Spaces", systemImage: "square.stack.3d.up")
        }
        .disabled(list.spaces.isEmpty)
    }

    @ViewBuilder
    private func section(_ title: String, _ tasks: [NiruxCloud.TaskSummary], row: @escaping (NiruxCloud.TaskSummary) -> some View) -> some View {
        if !tasks.isEmpty {
            Section(title) { ForEach(tasks, id: \.id, content: row) }
        }
    }
}

struct TaskTitle: View {
    let task: NiruxCloud.TaskSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(task.title).font(.headline)
            Text(subtitle).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var subtitle: String {
        let agent = switch task.agent.flatMap(NiruxCloud.Agent.init(rawValue:)) {
        case .claude?: "Claude"
        case .codex?: "Codex"
        case .agy?: "Antigravity"
        case nil: "An agent"
        }
        let place = task.owner == .mac ? "on your Mac" : "online"
        let status = switch TaskList.status(task) {
        case .idle?: " · idle"
        case .stopped?: " · stopped"
        default: ""
        }
        return "\(agent) \(place)\(status)"
    }
}

private struct NeedsYouRow: View {
    let task: NiruxCloud.TaskSummary
    let list: TaskList
    let answer: (NiruxCloud.Wait, Bool) -> Void
    let reply: (NiruxCloud.Wait) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TaskTitle(task: task)
            ForEach(list.waits(task), id: \.id) { wait in
                ask(wait)
                if let refusal = list.refusals[wait.id] {
                    Text(refusal).font(.footnote).foregroundStyle(.orange)
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func ask(_ wait: NiruxCloud.Wait) -> some View {
        switch wait.ask {
        case _ where list.isAnswered(wait):
            Label("Answered: the agent goes on once it reads it.", systemImage: "checkmark.circle")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        case .permission(let tool, let summary):
            VStack(alignment: .leading, spacing: 6) {
                Label("Asks to use \(tool)", systemImage: "hand.raised").font(.subheadline.weight(.semibold))
                Text(summary).font(.caption.monospaced()).lineLimit(4).foregroundStyle(.secondary)
                HStack {
                    Button("Deny", role: .destructive) { answer(wait, false) }.buttonStyle(.glass)
                    Button("Allow") { answer(wait, true) }.buttonStyle(.glassProminent)
                }
                .disabled(list.answering.contains(wait.id))
            }
        case .reply(let said):
            VStack(alignment: .leading, spacing: 6) {
                Text(said ?? "The agent waits for your reply.").font(.subheadline).lineLimit(4)
                Button("Reply", systemImage: "arrowshape.turn.up.left") { reply(wait) }
                    .buttonStyle(.glass)
                    .disabled(list.answering.contains(wait.id))
            }
        }
    }
}

/// The agent's last few steps, newest last.
struct StepChips: View {
    let steps: [NiruxCloud.Step]

    var body: some View {
        if !steps.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(Array(steps.suffix(5).enumerated()), id: \.offset) { _, step in
                        HStack(spacing: 4) {
                            Image(systemName: Self.symbol(step))
                            Text(Self.text(step)).lineLimit(1)
                        }
                        .font(.caption)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .glassEffect(in: .capsule)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .defaultScrollAnchor(.trailing)
        }
    }

    static func text(_ step: NiruxCloud.Step) -> String {
        switch step {
        case .tool(let tool, let target):
            let shown = target.contains(" ") || !target.contains("/") ? target : (target as NSString).lastPathComponent
            return shown.isEmpty ? tool : "\(tool) \(shown)"
        case .text(let text): return text
        case .unread: return "…"
        }
    }

    static func symbol(_ step: NiruxCloud.Step) -> String {
        guard case .tool(let tool, _) = step else {
            if case .unread = step { return "ellipsis" }
            return "text.bubble"
        }
        return switch tool.lowercased() {
        case "read": "doc.text"
        case "edit", "write", "multiedit", "apply_patch": "pencil"
        case "bash", "shell", "exec": "terminal"
        case "grep", "glob", "search": "magnifyingglass"
        case let web where web.hasPrefix("web"): "globe"
        default: "hammer"
        }
    }
}

private struct ReplySheet: View {
    let replying: TasksTab.Replying
    let refusal: String?
    let send: (String) async -> Bool
    @State private var text = ""
    @State private var sending = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if case .reply(let said?) = replying.wait.ask {
                    Section("\(replying.task.title) asks") { Text(said) }
                }
                Section {
                    TextField("Reply", text: $text, axis: .vertical).lineLimit(3...8)
                } header: {
                    Text("Your reply")
                } footer: {
                    if let refusal { Text(refusal).foregroundStyle(.orange) }
                }
            }
            .navigationTitle("Reply")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        sending = true
                        Task {
                            if await send(text.trimmingCharacters(in: .whitespacesAndNewlines)) { dismiss() }
                            sending = false
                        }
                    }
                    .disabled(sending || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
