import NiruxCore
import SwiftUI

/// A task as it goes, read live: what was said, the agent's steps and what
/// it asks; below, a composer to answer it or to say more.
struct TaskView: View {
    let task: NiruxCloud.TaskSummary
    let list: TaskList
    @State private var live: LiveTask
    @State private var reading = ThreadReading.latest
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var photos: [String?: ReplyPhotos] = [:]
    @State private var key = UUID()
    @State private var selection: ThreadState.Input?
    @State private var sending = false
    @State private var refusal: String?
    @State private var failed: ThreadSubmission?
    @Environment(\.colorScheme) private var scheme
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
        _opening = opening
    }

    private var state: ThreadState {
        ThreadState(
            owner: task.owner, status: live.status ?? TaskList.status(task), waits: live.digest.waits,
            target: list.destination(task.id), selection: selection
        ) {
            list.isAnswered($0, in: task)
        }
    }

    private var drafts: [String?] {
        let saved = list.notes.value
        var waits = Set<String?>(saved.draftReplies(task.id))
        if !saved.text(task.id).isEmpty || !saved.pictures(task.id).isEmpty { waits.insert(nil) }
        for (wait, attached) in photos where !attached.pictures.isEmpty { waits.insert(wait) }
        if state.input != .readOnly { waits.remove(state.reply?.id) }
        return waits.sorted { ($0 ?? "") < ($1 ?? "") }
    }

    private var conversation: some View {
        VStack(spacing: 0) {
            ThreadView(task: task, list: list, live: live, state: state, reading: $reading, position: $position) { reviewing = $0 }
            composer
        }
        .tint(scheme == .dark ? Color(uiColor: Theme.Color.accent) : Color(red: 0.06, green: 0.31, blue: 0.66))
        .navigationTitle(task.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbarBackground(HomeBackground.top(scheme), for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) { ThreadTitle(task: task, activity: state.activity) }
            ToolbarItem(placement: .topBarTrailing) { actions }
        }
        .toolbarVisibility(.hidden, for: .tabBar)
    }

    @ViewBuilder private var actions: some View {
        let canStop = task.owner == .cloud && (live.status ?? TaskList.status(task)) == .working
        if canStop || !drafts.isEmpty {
            Menu("Session options", systemImage: "ellipsis") {
                if !drafts.isEmpty {
                    Button("Drafts", systemImage: "square.and.pencil") { showingDrafts = true }
                }
                FollowButton(list: list, task: task)
                if canStop {
                    Button("Stop", systemImage: "stop.fill", role: .destructive) { confirmingStop = true }
                }
            }
        } else {
            FollowButton(list: list, task: task)
        }
    }

    var body: some View {
        conversation
            .task { await live.follow(through: list) }
            .onChange(of: reading) { markRead() }
            .onChange(of: live.digest, initial: true) { review() }
            .onChange(of: opening) { review() }
            .onChange(of: visible) { review() }
            .onAppear {
                visible = true
                markRead()
            }
            .onChange(of: list.journal(of: task).last?.seq) { live.take(list.journal(of: task)) }
            .onChange(of: live.journal.last?.seq) {
                markRead()
                reconcile()
                list.notes.value.reconcile(task.id, journal: live.journal)
            }
            .onChange(of: phase) { markRead() }
            .onChange(of: list.notes.value.follows(task.id)) { markRead() }
            .sheet(isPresented: $showingDrafts, onDismiss: review) {
                draftList
            }
            .sheet(item: $reviewing) { PermissionSheet(task: task, wait: $0, list: list, waits: live.digest.waits) }
            // Why: a task pushed over this one (a ring tapped) shows, not this one's sheet.
            .onDisappear { (reviewing, confirmingStop, showingDrafts, visible) = (nil, false, false, false) }
            .confirmationDialog("Stop this task?", isPresented: $confirmingStop, titleVisibility: .visible) {
                Button("Stop", role: .destructive) {
                    Task { refusal = await list.send(.stop, to: task, key: UUID()) }
                }
            } message: {
                Text("The agent stops where it is. You can say more afterwards.")
            }
    }

    private var draftList: some View {
        NavigationStack {
            List {
                ForEach(drafts, id: \.self) { wait in
                    VStack(alignment: .leading) {
                        Text(wait == nil ? "Message" : "Reply").font(.headline)
                        Text(list.notes.value.text(task.id, wait: wait)).textSelection(.enabled)
                        ReplyPhotoPreviews(photos: attachments(wait))
                    }
                    .swipeActions {
                        Button("Delete Draft", role: .destructive) {
                            list.notes.value.edit("", in: task.id, wait: wait)
                            attachments(wait).wrappedValue = ReplyPhotos()
                            if drafts.isEmpty { showingDrafts = false }
                        }
                    }
                }
            }
            .navigationTitle("Drafts")
            .toolbar { Button("Done") { showingDrafts = false } }
        }
    }

    private func markRead() {
        guard visible, reading == .latest, phase == .active, let seq = live.journal.last?.seq else { return }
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

    private func attachments(_ wait: String?) -> Binding<ReplyPhotos> {
        Binding(get: {
            photos[wait] ?? ReplyPhotos(pictures: list.notes.pictures(list.notes.value.pictures(task.id, wait: wait)))
        }, set: { updated in
            photos[wait] = updated
            list.notes.attach(updated.pictures, in: task.id, wait: wait)
        })
    }

    private var composer: some View {
        let state = state
        let wait = state.reply?.id
        let draft = Binding(
            get: { list.notes.value.text(task.id, wait: wait) },
            set: { list.notes.value.edit($0, in: task.id, wait: wait) }
        )
        let pictures = attachments(wait)
        let question = wait.flatMap { live.history.questions[$0] }
        let submit = { send(state.input, draft: draft, photos: pictures) }
        let action: ThreadComposerAction
        if sending { action = .sending }
        else if case .direct(let address) = state.input, address.mode == .resume { action = .resumeAndSend(submit) }
        else { action = .send(submit) }
        return ThreadComposer(
            state: state, reading: reading, note: refusal ?? list.notes.failure ?? live.trouble.map { "Not live: \($0)" },
            draft: draft, photos: pictures,
            choose: {
                selection = $0
                refusal = nil
            },
            viewQuestion: question.map { seq in { position.scrollTo(id: ThreadHistory.Line.ID.journal(seq), anchor: .top) } },
            latest: {
                reading = .latest
                position.scrollTo(edge: .bottom)
            },
            action: action
        ) {
            ReplyPhotoPicker(photos: pictures, link: list.link)
        }
        .onChange(of: draft.wrappedValue) { if wait == nil { key = UUID() } }
        .onChange(of: pictures.wrappedValue.pictures.map(\.id)) { if wait == nil { key = UUID() } }
    }

    private func send(_ input: ThreadState.Input, draft: Binding<String>, photos: Binding<ReplyPhotos>) {
        guard !sending, state.available, input == state.input else { return }
        let target: TaskList.ReplyTarget
        switch input {
        case .reply(let wait): target = .wait(wait)
        case .message:
            target = .message(key)
        case .direct(let address):
            let message = NiruxCloud.DirectMessage(
                id: key, to: address, text: draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines),
                images: photos.wrappedValue.pictures.map(\.id)
            )
            refusal = list.enqueue(message, in: task.id)
            guard refusal == nil else { return }
            key = UUID()
            photos.wrappedValue = ReplyPhotos()
            return
        case .readOnly: return
        }
        let typed = draft.wrappedValue
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let pictures = photos.wrappedValue.pictures
        let submission = ThreadSubmission(after: live.journal.last?.seq ?? 0, wait: state.reply?.id, text: text, images: pictures.map(\.id))
        sending = true
        failed = nil
        Task {
            refusal = await list.reply(text, pictures: pictures, to: task, target: target) { live.digest.waits }
            if refusal == nil {
                if draft.wrappedValue.hasPrefix(typed) { draft.wrappedValue.removeFirst(typed.count) }
                photos.wrappedValue = ReplyPhotos()
                key = UUID()
                if selection == input { selection = nil }
                if reading == .latest { position.scrollTo(edge: .bottom) }
            } else {
                failed = submission
                reconcile()
            }
            sending = false
        }
    }

    private func reconcile() {
        guard let failed, failed.recorded(in: live.journal) else { return }
        let wait = failed.wait
        let draft = list.notes.value.text(task.id, wait: wait)
        if draft.trimmingCharacters(in: .whitespacesAndNewlines) == failed.text,
           (photos[wait]?.pictures.map(\.id) ?? []) == failed.images {
            list.notes.value.edit("", in: task.id, wait: wait)
            attachments(wait).wrappedValue = ReplyPhotos()
        }
        self.failed = nil
        refusal = nil
    }
}

struct PermissionCard: View {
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
