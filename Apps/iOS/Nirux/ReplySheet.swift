import NiruxCore
import SwiftUI

struct ReplySheet: View {
    let request: TaskRequest
    let list: TaskList
    @State private var preparation: ReplyPhotos.Preparation?
    @State private var sending = false
    @State private var refusal: String?
    @State private var live: LiveTask
    @State private var navigation = ThreadNavigation()
    @State private var inThread = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    init(request: TaskRequest, list: TaskList) {
        self.request = request
        self.list = list
        let journal = request.current(in: list).map { list.journal(of: $0) } ?? []
        _live = State(initialValue: LiveTask(id: request.task.id, journal: journal))
    }

    private var current: NiruxCloud.TaskSummary? {
        request.current(in: list)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let task = current {
                reply(to: task)
                    .onChange(of: list.journal(of: task).last?.seq) {
                        if let current { live.take(list.journal(of: current)) }
                    }
            } else {
                ContentUnavailableView("Session no longer available", systemImage: "bubble.left.and.exclamationmark.bubble.right")
                Button("Close") { dismiss() }.buttonStyle(.borderedProminent)
            }
        }
        .background(Color(uiColor: .systemBackground))
        .tint(scheme == .dark ? Color(uiColor: Theme.Color.accent) : Color(red: 0.06, green: 0.31, blue: 0.66))
        .presentationDetents([.large])
    }

    @ViewBuilder private func reply(to task: NiruxCloud.TaskSummary) -> some View {
        let wait = request.wait
        let activation = list.notes.activation
        let text = list.notes.draftText(task.id, visit: request.visit, wait: wait.id)
        let photos = list.notes.draftPhotos(task.id, visit: request.visit, wait: wait.id, preparing: $preparation)
        let availability = request.availability(in: list)
        let state = ThreadState(
            owner: task.owner, status: TaskList.status(task), waits: availability == .open ? [wait] : [],
            selection: .reply(wait), answered: { $0.answered }
        )
        let sequence = live.history.sequence(for: wait)
        HStack(spacing: 12) {
            Group {
                if inThread {
                    Button("Back to reply", systemImage: "chevron.left") { inThread = false }
                } else {
                    Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() }
                }
            }
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            ThreadTitle(task: task, activity: list.activity(task), replying: true, readOnly: availability == .readOnly)
                .frame(maxWidth: .infinity)
            Group {
                if inThread {
                    Menu("Thread options", systemImage: "ellipsis") {
                        ThreadActions(navigation: navigation, latestReply: live.history.latestReply)
                    }
                } else {
                    Button("View thread", systemImage: "bubble.left.and.bubble.right") {
                        guard current != nil, let sequence else { return }
                        navigation.go(to: sequence)
                        inThread = true
                    }
                    .disabled(sequence == nil)
                }
            }
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
        .buttonStyle(.glass)
        .labelStyle(.iconOnly)
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .padding(.horizontal, 16).padding(.vertical, 10)
        Divider()
        ZStack {
            ScrollView {
                if case .reply(let said) = wait.ask {
                    ThreadMessage(
                        author: task.role != nil ? task.title : task.agentName,
                        text: said ?? "The agent is waiting for your reply.", question: availability == .open,
                        latest: sequence == live.history.latestReply
                    )
                    .padding(.horizontal, 20).padding(.bottom, 20)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .opacity(inThread ? 0 : 1)
            .allowsHitTesting(!inThread)
            .accessibilityHidden(inThread)
            if inThread {
                ThreadView(task: task, list: list, live: live, state: state, navigation: navigation,
                           visit: request.visit, remembersPosition: false)
            }
        }
        let submit = { send(text.wrappedValue, photos: photos.wrappedValue, activation: activation) }
        ThreadComposer(
            state: state, navigation: inThread ? navigation : nil, notice: sending ? nil : availability.notice,
            note: refusal ?? list.refusal(wait, in: task) ?? list.notes.failure,
            draft: text, photos: photos, choose: nil,
            viewQuestion: inThread ? sequence.map { seq in { navigation.go(to: seq) } } : nil,
            action: sending ? .sending : .send(submit)
        ) {
            ReplyPhotoPicker(photos: photos, support: .check(list.link), notes: list.notes, activation: activation)
        }
        .layoutPriority(1)
    }

    private func send(_ draft: String, photos: ReplyPhotos, activation: UUID?) {
        guard let task = current, list.notes.isActive(activation), !sending,
              request.availability(in: list).canSend(draft, photos: photos) else { return }
        let wait = request.wait
        let submission = ThreadSubmission(
            after: list.journal(of: task).last?.seq ?? 0, wait: wait.id,
            text: draft, images: photos.pictures.map(\.id)
        )
        sending = true
        Task {
            guard current != nil, list.notes.isActive(activation) else { return }
            let result = await list.reply(submission.message, pictures: photos.pictures, to: task, target: .wait(wait)) {
                current != nil && request.availability(in: list) == .open ? list.waits(task) : []
            }
            guard current != nil, list.notes.isActive(activation) else { return }
            refusal = result
            if result == nil {
                list.notes.clearSubmitted(submission, in: task.id)
                dismiss()
            }
            sending = false
        }
    }
}
