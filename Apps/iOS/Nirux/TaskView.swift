import NiruxCore
import SwiftUI

/// A task as it goes, read live: what was said, the agent's steps and what
/// it asks; below, a composer to answer it or to say more.
struct TaskView: View {
    let task: NiruxCloud.TaskSummary
    let list: TaskList
    @State private var live: LiveTask
    @State private var navigation: ThreadNavigation
    @State private var visit: UUID?
    @State private var preparations: [String?: ReplyPhotos.Preparation] = [:]
    @State private var selection: ThreadState.Input?
    @State private var sending = false
    @State private var refusal: String?
    @State private var failed: ThreadSubmission?
    @Environment(\.colorScheme) private var scheme
    @State private var confirmingStop = false
    @State private var showingDrafts = false
    @State private var editing: TaskList.LocalMessage?
    @State private var reviewing: NiruxCloud.Wait?
    /// The ring tapped, whose wait shows once the journal has it: the task on screen takes it.
    @Binding var opening: Ringer.Opened?
    /// Whether this is the task on screen: a task twice in the stack opens a ring's wait once.
    @State private var visible = false
    @Environment(\.scenePhase) private var phase

    init(task: NiruxCloud.TaskSummary, list: TaskList, opening: Binding<Ringer.Opened?> = .constant(nil)) {
        self.task = task
        self.list = list
        let journal = list.journal(of: task)
        _live = State(initialValue: LiveTask(id: task.id, journal: journal))
        _visit = State(initialValue: list.notes.readings.visit(task.id))
        _navigation = State(initialValue: ThreadNavigation(restoring: list.notes.readings.mark(task.id) != nil))
        _opening = opening
    }

    private var leadReadOnly: Bool { task.requiresLeadAccess && list.destination(task.id) == nil }

    private var state: ThreadState {
        ThreadState(
            owner: task.owner, status: live.status ?? TaskList.status(task), waits: task.requiresLeadAccess
                ? live.digest.current.filter { ($0 == live.digest.question && list.destination(task.id) != nil) || $0.answered } : live.digest.current,
            target: list.destination(task.id), selection: selection,
            suggests: { list.suggests($0, in: task) }
        ) {
            list.isAnswered($0, in: task)
        }
    }

    private var drafts: [String?] {
        let saved = list.notes.value
        var waits = Set<String?>(saved.draftReplies(task.id))
        if !saved.text(task.id).isEmpty || !saved.pictures(task.id).isEmpty { waits.insert(nil) }
        if state.input != .readOnly { waits.remove(state.reply?.id) }
        return waits.sorted { ($0 ?? "") < ($1 ?? "") }
    }

    private var conversation: some View {
        VStack(spacing: 0) {
            Divider()
            ThreadView(task: task, list: list, live: live, state: state, navigation: navigation, visit: visit,
                       recovered: openRecovered) { reviewing = $0 }
            if let editing, editing.task == task.id, list.recovered(editing) != nil {
                RecoveredEditor(message: editing, list: list, live: live) { self.editing = nil }
                    .id(editing.id)
                    .layoutPriority(1)
            } else {
                composer.layoutPriority(1)
            }
        }
        .tint(scheme == .dark ? Color(uiColor: Theme.Color.accent) : Color(red: 0.06, green: 0.31, blue: 0.66))
        .navigationTitle(task.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbarBackground(HomeBackground.top(scheme), for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) { ThreadTitle(task: task, activity: state.activity, readOnly: leadReadOnly) }
            ToolbarItem(placement: .topBarTrailing) { actions }
        }
        .toolbarVisibility(.hidden, for: .tabBar)
    }

    @ViewBuilder private var actions: some View {
        let canStop = task.owner == .cloud && (live.status ?? TaskList.status(task)) == .working
        Menu("Session options", systemImage: "ellipsis") {
            ThreadActions(navigation: navigation, latestReply: live.history.latestReply)
            Section {
                if let question = live.digest.question, !list.isAnswered(question, in: task), state.activity != .stopped, !leadReadOnly {
                    let hidden = list.isHidden(question, in: task)
                    Button {
                        list.setHidden(!hidden, for: question, in: task)
                        if !hidden, selection == .reply(question) { selection = nil }
                    } label: {
                        Label(hidden ? "Show request again on this iPhone" : "Hide request on this iPhone",
                              systemImage: hidden ? "arrow.uturn.backward" : "eye.slash")
                    }
                    .disabled(sending || list.isAnswering(question, in: task))
                }
                if hasDrafts {
                    Button("Drafts", systemImage: "square.and.pencil") { showingDrafts = true }
                }
                FollowButton(list: list, task: task)
                if canStop {
                    Button("Stop", systemImage: "stop.fill", role: .destructive) { confirmingStop = true }
                }
            }
        }
    }

    private var current: Bool {
        list.readableTask(task, visit: visit) != nil
    }

    var body: some View {
        if current {
            session
        } else {
            ContentUnavailableView("Session no longer available", systemImage: "bubble.left.and.exclamationmark.bubble.right")
        }
    }

    private var session: some View {
        let activation = list.notes.activation
        return conversation
            .task(id: task.requiresLeadAccess && phase != .active ? nil : activation) {
                guard !task.requiresLeadAccess || phase == .active else { return }
                await live.follow(through: list, activation: activation)
            }
            .onChange(of: navigation.reading) { markRead() }
            .onChange(of: live.digest, initial: true) { review() }
            .onChange(of: opening) { review() }
            .onChange(of: visible) { review() }
            .onAppear {
                visible = true
                markRead()
            }
            .onChange(of: list.journal(of: task).last?.seq) { live.take(list.journal(of: task)) }
            .onChange(of: live.journal.last?.seq) {
                guard current else { return }
                markRead()
                reconcile()
                list.takeJournal(live.journal, for: task.id, visit: list.visits[task.id])
            }
            .onChange(of: phase) { markRead() }
            .onChange(of: list.notes.value.follows(task.id)) { markRead() }
            .sheet(isPresented: $showingDrafts, onDismiss: review) {
                draftList
            }
            .sheet(item: $reviewing) { PermissionSheet(task: task, wait: $0, list: list, waits: live.digest.current) }
            // Why: a task pushed over this one (a ring tapped) shows, not this one's sheet.
            .onDisappear { (reviewing, confirmingStop, showingDrafts, visible) = (nil, false, false, false) }
            .confirmationDialog("Stop this task?", isPresented: $confirmingStop, titleVisibility: .visible) {
                Button("Stop", role: .destructive) {
                    Task {
                        guard list.notes.isActive(activation) else { return }
                        let result = await list.send(.stop, to: task, key: UUID())
                        if list.notes.isActive(activation) { refusal = result }
                    }
                }
            } message: {
                Text("The agent stops where it is. You can say more afterwards.")
            }
    }

    private var recovered: [PhoneNotes.RecoveredDraft] {
        list.notes.value.recoveredDrafts.filter { $0.task == task.id }
    }

    private var hasDrafts: Bool { !drafts.isEmpty || !recovered.isEmpty }

    private func openRecovered(_ message: TaskList.LocalMessage) {
        guard message.task == task.id, list.recovered(message) != nil else { return }
        if editing == nil, !sending, state.activity != .asking, state.available, state.reply == nil, list.recoveredTarget(message) != nil,
           list.notes.value.text(task.id).isEmpty, list.notes.value.pictures(task.id).isEmpty, preparations[nil]?.loading != true {
            editing = message
        } else {
            showingDrafts = true
        }
    }

    private var draftList: some View {
        let activation = list.notes.activation
        return NavigationStack {
            List {
                if !recovered.isEmpty {
                    Section("Recovered messages") {
                        ForEach(recovered) { draft in
                            let message = list.localMessage(draft.id, in: task.id)
                            Button {
                                guard list.recovered(message) != nil else { return }
                                editing = message
                                showingDrafts = false
                            } label: {
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(draft.text.isEmpty ? "Message" : draft.text).foregroundStyle(.primary).lineLimit(3)
                                        if !draft.images.isEmpty {
                                            Label("\(draft.images.count)", systemImage: "photo").font(.subheadline)
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: "square.and.pencil").accessibilityLabel("Edit draft")
                                }
                            }
                            .disabled(sending)
                        }
                    }
                }
                ForEach(drafts, id: \.self) { wait in
                    VStack(alignment: .leading) {
                        Text(wait == nil ? "Message" : "Reply").font(.headline)
                        Text(list.notes.value.text(task.id, wait: wait)).textSelection(.enabled)
                        ReplyPhotoPreviews(photos: attachments(wait))
                    }
                    .swipeActions {
                        Button("Delete Draft", role: .destructive) {
                            guard list.notes.isActive(activation) else { return }
                            list.notes.value.edit("", in: task.id, wait: wait)
                            attachments(wait).wrappedValue = ReplyPhotos()
                            if !hasDrafts { showingDrafts = false }
                        }
                    }
                }
            }
            .navigationTitle("Drafts")
            .toolbar { Button("Done") { showingDrafts = false } }
        }
    }

    private func markRead() {
        guard visible, current, navigation.reading == .latest, phase == .active, let seq = live.journal.last?.seq else { return }
        list.notes.value.read(task.id, through: seq)
    }

    /// Takes a ring of this task once the journal has its wait, showing the wait while it waits.
    private func review() {
        guard visible, let ring = opening, ring.task == task.id else { return }
        guard !task.requiresLeadAccess else { return opening = nil }
        if showingDrafts { return showingDrafts = false }
        guard let wait = ring.review else { return opening = nil }
        guard let found = live.digest.current.first(where: { $0.id == wait }) else { return }
        opening = nil
        if case .permission = found.ask, !list.isAnswered(found, in: task),
           ring.opened == nil || ring.opened == found.opened { reviewing = found }
    }

    private func attachments(_ wait: String?) -> Binding<ReplyPhotos> {
        list.notes.draftPhotos(task.id, wait: wait, preparing: $preparations[wait])
    }

    private var composer: some View {
        let state = state
        let wait = state.reply?.id
        let draft = list.notes.draftText(task.id, wait: wait)
        let pictures = attachments(wait)
        let question = state.reply.flatMap { live.history.sequence(for: $0) }
        let notice = state.reply.flatMap { TaskRequest(task: task, wait: $0).availability(in: list).notice }
        let activation = list.notes.activation
        let submit = { send(state.input, draft: draft, photos: pictures, activation: activation) }
        let action: ThreadComposerAction
        if sending { action = .sending }
        else if case .direct(let address) = state.input, address.mode == .resume { action = .resumeAndSend(submit) }
        else { action = .send(submit) }
        return ThreadComposer(
            state: state, leadReadOnly: leadReadOnly, navigation: navigation, notice: sending ? nil : notice,
            note: refusal ?? list.notes.failure ?? live.trouble.map { "Not live: \($0)" },
            draft: draft, photos: pictures,
            choose: {
                selection = $0
                refusal = nil
            },
            viewQuestion: question.map { seq in { navigation.go(to: seq) } },
            action: action
        ) {
            ReplyPhotoPicker(photos: pictures, support: .check(list.link), notes: list.notes, activation: activation) {
                selection = state.input
            }
        }
    }

    private func send(_ input: ThreadState.Input, draft: Binding<String>, photos: Binding<ReplyPhotos>, activation: UUID?) {
        guard current, list.notes.isActive(activation), !sending, state.available, input == state.input,
              photos.wrappedValue.canSend(draft.wrappedValue) else { return }
        let target: TaskList.ReplyTarget
        switch input {
        case .reply(let wait):
            guard TaskRequest(task: task, wait: wait).availability(in: list) == .open else { return }
            target = .wait(wait)
        case .message: target = .message
        case .direct(let address):
            let message = NiruxCloud.DirectMessage(
                id: UUID(), to: address, text: draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines),
                images: photos.wrappedValue.pictures.map(\.id)
            )
            refusal = list.enqueue(message, in: task.id)
            guard refusal == nil else { return }
            photos.wrappedValue = ReplyPhotos()
            return
        case .readOnly: return
        }
        let pictures = photos.wrappedValue.pictures
        let submission = ThreadSubmission(
            after: live.journal.last?.seq ?? 0, wait: state.reply?.id, text: draft.wrappedValue, images: pictures.map(\.id)
        )
        sending = true
        failed = nil
        Task {
            guard current, list.notes.isActive(activation) else { return }
            let result = await list.reply(submission.message, pictures: pictures, to: task, target: target) {
                guard current else { return [] }
                if case .wait(let wait) = target, TaskRequest(task: task, wait: wait).availability(in: list) != .open { return [] }
                return live.digest.current
            }
            guard current, list.notes.isActive(activation) else { return }
            refusal = result
            if refusal == nil {
                if let wait = submission.wait {
                    list.notes.clearSubmitted(submission, in: task.id)
                    preparations[wait] = nil
                } else {
                    if draft.wrappedValue.hasPrefix(submission.text) { draft.wrappedValue.removeFirst(submission.text.count) }
                    if photos.wrappedValue.pictures.map(\.id) == submission.images { photos.wrappedValue = ReplyPhotos() }
                }
                if selection == input && draft.wrappedValue.isEmpty { selection = nil }
                if navigation.reading == .latest { navigation.bottom() }
            } else {
                failed = submission
                reconcile()
            }
            sending = false
        }
    }

    private func reconcile() {
        guard let failed, failed.recorded(in: live.journal) else { return }
        list.notes.clearSubmitted(failed, in: task.id)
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
    let review: ((NiruxCloud.Wait) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Asks to use \(tool)", systemImage: "hand.raised").font(.subheadline.weight(.semibold))
            Text(summary).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(8).textSelection(.enabled)
            switch (allowed, wait) {
            case (true?, _): Label("Allowed", systemImage: "checkmark.circle").font(.footnote).foregroundStyle(.green)
            case (false?, _): Label("Denied", systemImage: "xmark.circle").font(.footnote).foregroundStyle(.red)
            case (nil, let wait?) where list.isAnswered(wait, in: task):
                Label("Answered: the agent goes on once it reads it.", systemImage: "checkmark.circle").font(.footnote).foregroundStyle(.secondary)
            case (nil, _?) where review == nil:
                Label("Review in the session", systemImage: "hand.raised").font(.footnote)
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
            review?(wait)
        } else {
            let activation = list.notes.activation
            Task {
                guard list.notes.isActive(activation) else { return }
                await list.answer(task, .permission(wait: wait.id, allow: allow), wait: wait, among: waits)
            }
        }
    }
}
