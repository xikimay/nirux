import NiruxCore
import SwiftUI

/// A task as it goes, read live: what was said, the agent's steps and what
/// it asks; below, a composer to answer it or to say more.
struct TaskView: View {
    let task: NiruxCloud.TaskSummary
    let list: TaskList
    @State private var live: LiveTask
    @Binding private var draft: String
    /// One key per message: sent again after a failure, it is written once.
    @State private var key = UUID()
    @State private var sending = false
    @State private var photos = ReplyPhotos()
    @State private var refusal: String?
    @State private var confirmingStop = false
    @State private var showingDrafts = false
    @State private var reviewing: NiruxCloud.Wait?
    /// The ring tapped, whose wait shows once the journal has it: the task on screen takes it.
    @Binding var opening: Ringer.Opened?
    /// Whether this is the task on screen: a task twice in the stack opens a ring's wait once.
    @State private var visible = false
    @Environment(\.scenePhase) private var phase

    init(task: NiruxCloud.TaskSummary, list: TaskList, opening: Binding<Ringer.Opened?> = .constant(nil)) {
        self.task = task
        self.list = list
        _live = State(initialValue: LiveTask(id: task.id, journal: list.journal(of: task)))
        _draft = Binding(
            get: { list.notes.value.text(task.id) },
            set: { list.notes.value.edit($0, in: task.id) }
        )
        _opening = opening
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                ForEach(live.moments) { moment in
                    MomentRow(moment: moment, isLast: moment.id == live.moments.last?.id, task: task, list: list, live: live) { reviewing = $0 }
                }
            }
            .padding()
        }
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .overlay {
            if live.moments.isEmpty {
                ContentUnavailableView("Nothing Yet", systemImage: "text.bubble", description: Text("What the agent says and does shows here as it happens."))
            }
        }
        .navigationTitle(task.title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationSubtitle(TaskTitle.line(task, status: live.status ?? TaskList.status(task)))
        .toolbar {
            if !list.notes.value.draftReplies(task.id).isEmpty {
                Button("Draft Replies", systemImage: "square.and.pencil") { showingDrafts = true }
            }
            FollowButton(list: list, task: task)
            if task.owner == .cloud, (live.status ?? TaskList.status(task)) == .working {
                Button("Stop", systemImage: "stop.fill") { confirmingStop = true }
            }
        }
        .safeAreaBar(edge: .bottom) { composer }
        .toolbarVisibility(.hidden, for: .tabBar)
        .task { await live.follow(through: list) }
        .onChange(of: draft) { key = UUID() }
        .onChange(of: photos.pictures.map(\.id)) { key = UUID() }
        .onChange(of: live.digest, initial: true) { review() }
        .onChange(of: opening) { review() }
        .onChange(of: visible) { review() }
        .onAppear {
            visible = true
            markRead()
        }
        .onChange(of: live.journal.last?.seq) { markRead() }
        .onChange(of: phase) { markRead() }
        .onChange(of: list.notes.value.follows(task.id)) { markRead() }
        .sheet(isPresented: $showingDrafts, onDismiss: review) {
            NavigationStack {
                List {
                    ForEach(list.notes.value.draftReplies(task.id), id: \.self) { wait in
                        Text(list.notes.value.text(task.id, wait: wait))
                            .textSelection(.enabled)
                            .swipeActions {
                                Button("Delete Draft", role: .destructive) {
                                    list.notes.value.edit("", in: task.id, wait: wait)
                                    if list.notes.value.draftReplies(task.id).isEmpty { showingDrafts = false }
                                }
                            }
                    }
                }
                .navigationTitle("Draft Replies")
                .toolbar { Button("Done") { showingDrafts = false } }
            }
        }
        .sheet(item: $reviewing) { PermissionSheet(task: task, wait: $0, list: list, waits: live.digest.waits) }
        .onChange(of: live.moments.last) { _, last in
            // A message whose answer got lost shows up in the journal.
            if refusal != nil, case .said(_, .user, let text, let ids)? = last,
               text == draft.trimmingCharacters(in: .whitespacesAndNewlines), ids == photos.pictures.map(\.id) {
                photos = ReplyPhotos()
                draft = ""
                refusal = nil
            }
        }
        // Why: a task pushed over this one (a ring tapped) shows, not this one's sheet.
        .onDisappear { (reviewing, confirmingStop, showingDrafts, visible) = (nil, false, false, false) }
        .confirmationDialog("Stop this task?", isPresented: $confirmingStop, titleVisibility: .visible) {
            Button("Stop", role: .destructive) { Task { refusal = await list.send(.stop, to: task, key: UUID()) } }
        } message: {
            Text("The agent stops where it is. You can say more afterwards.")
        }
    }

    private func markRead() {
        guard visible, phase == .active, let seq = live.journal.last?.seq else { return }
        list.notes.value.read(task.id, through: seq)
    }

    /// Takes a ring of this task once the journal has its wait, showing the wait while it waits.
    private func review() {
        guard visible, let ring = opening, ring.task == task.id else { return }
        if showingDrafts { return showingDrafts = false }
        guard let wait = ring.review else { return opening = nil }
        guard let found = live.digest.waits.first(where: { $0.id == wait }) else { return }
        opening = nil
        if !found.answered { reviewing = found }
    }

    /// The reply the agent waits for, if it waits for one.
    private var replyWait: NiruxCloud.Wait? {
        live.digest.waits.first { wait in
            if case .reply = wait.ask { !list.isAnswered(wait, in: task) } else { false }
        }
    }

    /// A task on the Mac takes a message only as the answer to a wait.
    private var canSay: Bool { task.owner == .cloud || replyWait != nil }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let note = refusal ?? live.trouble.map({ "Not live: \($0)" }) {
                Text(note).font(.footnote).foregroundStyle(.orange).padding(.horizontal, 4)
            }
            ReplyPhotoPreviews(photos: $photos).disabled(sending)
            HStack(alignment: .bottom, spacing: 8) {
                ReplyPhotoPicker(photos: $photos, link: list.link).disabled(!canSay || sending)
                TextField(canSay ? (replyWait == nil ? "Message" : "Reply") : "Answer when the agent asks", text: $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .glassEffect(in: .rect(cornerRadius: 22))
                    .disabled(!canSay)
                Button("Send", systemImage: "arrow.up", action: send)
                    .labelStyle(.iconOnly)
                    .font(.body.weight(.semibold))
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
                    .disabled(!canSay || sending || !photos.canSend(draft))
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    private func send() {
        let typed = draft
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = replyWait.map(TaskList.ReplyTarget.wait) ?? .message(key)
        let pictures = photos.pictures
        sending = true
        Task {
            refusal = await list.reply(text, pictures: pictures, to: task, target: target) { live.digest.waits }
            if refusal == nil {
                if draft.hasPrefix(typed) { draft = String(draft.dropFirst(typed.count)) }
                photos = ReplyPhotos()
            }
            sending = false
        }
    }
}

private struct MomentRow: View {
    let moment: NiruxCloud.Moment
    let isLast: Bool
    let task: NiruxCloud.TaskSummary
    let list: TaskList
    let live: LiveTask
    let review: (NiruxCloud.Wait) -> Void

    var body: some View {
        switch moment {
        case .said(_, .user, let text, let images):
            VStack(alignment: .trailing, spacing: 6) {
                ForEach(images, id: \.self) { ReplyPhoto(id: $0, task: task.id, list: list) }
                if !text.isEmpty { Text(text).textSelection(.enabled) }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.accentColor.opacity(0.15), in: .rect(cornerRadius: 18))
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 48)
        case .said(_, .agent, let text, _):
            Text((try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        case .run(_, let steps, let skipped):
            StepRun(steps: steps, skipped: skipped, isLast: isLast)
        case .asked(_, let wait, let tool, let summary, let allowed):
            PermissionCard(
                tool: tool, summary: summary, allowed: allowed, wait: live.digest.waits.first { $0.id == wait }, task: task, list: list,
                waits: live.digest.waits, review: review
            )
        }
    }
}

/// Steps between two messages: open while they are the last, one line after.
private struct StepRun: View {
    let steps: [NiruxCloud.Step]
    let skipped: Int
    let isLast: Bool
    @State private var opened: Bool?

    var body: some View {
        let open = opened ?? isLast
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy) { opened = !open }
            } label: {
                Label("\(steps.count + skipped) steps", systemImage: open ? "chevron.down" : "chevron.right")
                    .font(.footnote.weight(.semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            if open {
                if skipped > 0 { Text("\(skipped) earlier ones not sent").font(.caption).foregroundStyle(.tertiary) }
                ForEach(Array(steps.enumerated()), id: \.offset) { _, step in step.label }
            } else if let step = steps.last {
                step.label
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.fill.quaternary, in: .rect(cornerRadius: 14))
    }
}

private extension NiruxCloud.Step {
    var label: some View {
        Label(shown, systemImage: symbol)
            .font(.footnote)
            .lineLimit(2)
            .foregroundStyle(.secondary)
    }
}

private struct PermissionCard: View {
    let tool: String
    let summary: String
    let allowed: Bool?
    /// Open, while the agent waits for the answer.
    let wait: NiruxCloud.Wait?
    let task: NiruxCloud.TaskSummary
    let list: TaskList
    /// The task's waits as the live journal says.
    let waits: [NiruxCloud.Wait]
    let review: (NiruxCloud.Wait) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Asks to use \(tool)", systemImage: "hand.raised").font(.subheadline.weight(.semibold))
            Text(summary).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(8).textSelection(.enabled)
            switch (allowed, wait) {
            case (true?, _): Label("Allowed", systemImage: "checkmark.circle").font(.footnote).foregroundStyle(.green)
            case (false?, _): Label("Denied", systemImage: "xmark.circle").font(.footnote).foregroundStyle(.red)
            case (nil, let wait?) where list.isAnswered(wait, in: task):
                Label("Answered: the agent goes on once it reads it.", systemImage: "checkmark.circle").font(.footnote).foregroundStyle(.secondary)
            case (nil, let wait?):
                HStack {
                    Button("Deny", role: .destructive) { answer(wait, allow: false) }.buttonStyle(.glass)
                    Button(wait.pushesOrMerges ? "Allow…" : "Allow") { answer(wait, allow: true) }.buttonStyle(.glassProminent)
                }
                .disabled(list.isAnswering(wait, in: task))
                if let refusal = list.refusal(wait, in: task) { Text(refusal).font(.footnote).foregroundStyle(.orange) }
            case (nil, nil): Label("Ended without an answer", systemImage: "minus.circle").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.fill.quaternary, in: .rect(cornerRadius: 16))
    }

    private func answer(_ wait: NiruxCloud.Wait, allow: Bool) {
        if allow, wait.pushesOrMerges {
            review(wait)
        } else {
            Task { await list.answer(task, .permission(wait: wait.id, allow: allow), wait: wait, among: waits) }
        }
    }
}
