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
    @State private var sending = false
    @FocusState private var typing: Bool
    @State private var refusal: String?
    @State private var failed: ThreadSubmission?
    @Environment(\.dynamicTypeSize) private var size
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
        ThreadState(owner: task.owner, status: live.status ?? TaskList.status(task), waits: live.digest.waits) {
            list.isAnswered($0, in: task)
        }
    }

    private var drafts: [String?] {
        let saved = list.notes.value
        var waits = Set<String?>(saved.draftReplies(task.id))
        if !saved.text(task.id).isEmpty { waits.insert(nil) }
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
            .onChange(of: state.input) { typing = false }
            .onChange(of: reading) { markRead() }
            .onChange(of: live.digest, initial: true) { review() }
            .onChange(of: opening) { review() }
            .onChange(of: visible) { review() }
            .onAppear {
                visible = true
                markRead()
            }
            .onChange(of: live.journal.last?.seq) {
                markRead()
                reconcile()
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
                            photos[wait] = nil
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
        Binding(get: { photos[wait] ?? ReplyPhotos() }, set: { photos[wait] = $0 })
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let note = refusal ?? live.trouble.map({ "Not live: \($0)" }) {
                ScrollView {
                    Label(note, systemImage: "exclamationmark.triangle").font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 90)
                .fixedSize(horizontal: false, vertical: true)
            }
            if state.input == .readOnly {
                HStack {
                    availability.frame(maxWidth: .infinity, alignment: .leading)
                    jumpToLatest
                }
                .padding(.vertical, 4)
            } else {
                if state.activity == .received, !typing {
                    availability
                }
                HStack {
                    if let reply = state.reply, let seq = live.history.questions[reply.id] {
                        Button {
                            position.scrollTo(id: seq, anchor: .top)
                        } label: {
                            ViewThatFits(in: .horizontal) {
                                Label("View question", systemImage: "arrowshape.turn.up.left")
                                Image(systemName: "arrowshape.turn.up.left")
                            }
                            .font(.subheadline.weight(.medium))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(.rect)
                        }
                        .accessibilityLabel("View question")
                    }
                    if reading != .latest || typing { Spacer(minLength: 0) }
                    jumpToLatest
                    if typing {
                        Button("Hide keyboard", systemImage: "keyboard.chevron.compact.down") { typing = false }
                            .labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                }
                editor(state.input)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .overlay(alignment: .top) { Divider() }
    }

    @ViewBuilder private var jumpToLatest: some View {
        if reading != .latest {
            let recent = reading == .newActivity
            Button {
                reading = .latest
                position.scrollTo(edge: .bottom)
            } label: {
                Image(systemName: recent ? "arrow.down.circle.fill" : "arrow.down.circle")
                    .font(.title2)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
            }
            .accessibilityLabel(recent ? "Go to new activity" : "Go to latest message")
        }
    }

    private var availability: some View {
        HStack(spacing: 12) {
            Image(systemName: state.activity.symbol)
                .font(.title3)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                switch state.activity {
                case .received:
                    notice("Answer received", detail: "Waiting for the agent to read it.", compact: "Answer sent")
                case .stopped:
                    notice("Session stopped on your Mac", detail: "Resume on your Mac to continue.", compact: "Stopped on Mac")
                case .asking:
                    notice("Permission requested", detail: "Review the request in the conversation.", compact: "Review request")
                default:
                    notice(
                        state.activity == .working ? "Working on your Mac" : "No open question",
                        detail: "You can reply here when the agent asks.", compact: "No open question"
                    )
                }
            }
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func notice(_ title: String, detail: String, compact: String) -> some View {
        if size.isAccessibilitySize {
            Text(compact).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("\(title). \(detail)")
        } else {
            Text(title).fontWeight(.semibold)
            Text(detail).foregroundStyle(Color.primary.opacity(0.75))
        }
    }

    private func editor(_ input: ThreadState.Input) -> some View {
        let wait = state.reply?.id
        let draft = Binding(
            get: { list.notes.value.text(task.id, wait: wait) },
            set: { list.notes.value.edit($0, in: task.id, wait: wait) }
        )
        let pictures = attachments(wait)
        return VStack(spacing: 6) {
            ReplyPhotoPreviews(photos: pictures).disabled(sending)
            HStack(alignment: .bottom, spacing: 8) {
                ReplyPhotoPicker(photos: pictures, link: list.link).disabled(sending)
                TextField(wait == nil ? "New message" : "Reply", text: draft, axis: .vertical)
                    .focused($typing)
                    .lineLimit(1...(size.isAccessibilitySize ? 2 : 4))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .glassEffect(in: .rect(cornerRadius: 22))
                Button {
                    send(input, draft: draft, photos: pictures)
                } label: {
                    if sending { ProgressView() } else { Image(systemName: "arrow.up") }
                }
                .accessibilityLabel(wait == nil ? "Send message" : "Send reply")
                .font(.body.weight(.semibold))
                .buttonStyle(.glassProminent)
                .foregroundStyle(scheme == .dark ? Color.black : Color.white)
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .disabled(sending || !pictures.wrappedValue.canSend(draft.wrappedValue))
            }
        }
        .id(wait)
        .onChange(of: draft.wrappedValue) { if wait == nil { key = UUID() } }
        .onChange(of: pictures.wrappedValue.pictures.map(\.id)) { if wait == nil { key = UUID() } }
    }

    private func send(_ input: ThreadState.Input, draft: Binding<String>, photos: Binding<ReplyPhotos>) {
        guard !sending, input == state.input else { return }
        let target: TaskList.ReplyTarget
        switch input {
        case .reply(let wait): target = .wait(wait)
        case .message:
            target = .message(key)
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
                position.scrollTo(edge: .bottom)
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
            photos[wait] = nil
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
