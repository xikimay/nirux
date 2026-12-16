import NiruxCore
import SwiftUI

struct ReplySheet: View {
    let request: TaskRequest
    let list: TaskList
    @State private var preparation: ReplyPhotos.Preparation?
    @State private var sending = false
    @State private var refusal: String?
    @State private var showingProblem = false
    @FocusState private var typing: Bool
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let task = request.task
        let wait = request.wait
        let activation = list.notes.activation
        let text = list.notes.draftText(task.id, wait: wait.id)
        let photos = list.notes.draftPhotos(task.id, wait: wait.id, preparing: $preparation)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() }
                    .buttonStyle(.glass)
                VStack(spacing: 1) {
                    Text(task.title).font(.headline)
                    Text(task.space?.name ?? "No Space").font(.subheadline).foregroundStyle(Color.primary.opacity(0.75))
                }
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                Button {
                    send(text.wrappedValue, photos: photos.wrappedValue, activation: activation)
                } label: {
                    if sending { ProgressView() } else { Image(systemName: "arrow.up") }
                }
                .accessibilityLabel("Send reply")
                .buttonStyle(.glassProminent)
                .disabled(sending || !request.availability(in: list).canSend(text.wrappedValue, photos: photos.wrappedValue))
            }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            ScrollView {
                if case .reply(let said) = wait.ask {
                    ThreadMessage(
                        author: task.role?.kind == .agent ? task.title : task.agentName,
                        text: said ?? "The agent is waiting for your reply.", question: true, latest: true
                    )
                    .padding(.horizontal, 20).padding(.bottom, 20)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                feedback(photos)
                ReplyPhotoThumbnails(photos: photos)
                HStack(alignment: .bottom, spacing: 8) {
                    ReplyPhotoPicker(photos: photos, support: .check(list.link), notes: list.notes, activation: activation)
                    TextField("Reply", text: text, axis: .vertical)
                        .focused($typing)
                        .lineLimit(1...(size.isAccessibilitySize || !photos.wrappedValue.pictures.isEmpty ? 2 : 4))
                        .padding(.horizontal, 16).padding(.vertical, 12)
                        .glassEffect(in: .rect(cornerRadius: 22))
                    if typing {
                        Button("Hide keyboard", systemImage: "keyboard.chevron.compact.down") { typing = false }
                            .labelStyle(.iconOnly)
                            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                }
            }
            .disabled(sending)
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
        .background(Color(uiColor: .systemBackground))
        .presentationDetents([.large])
    }

    @ViewBuilder private func feedback(_ photos: Binding<ReplyPhotos>) -> some View {
        let draft = photos.wrappedValue
        let notice = sending ? nil : request.availability(in: list).notice
        let failure = refusal ?? list.refusal(request.wait, in: request.task)
        let photoProblem = draft.missing.isEmpty ? draft.preparation.failure : "This draft has missing photos."
        if let message = notice ?? photoProblem ?? failure {
            Button { showingProblem = true } label: {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(message).lineLimit(2).multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
                .font(.footnote).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .frame(minHeight: 44).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $showingProblem) {
                NavigationStack {
                    Form {
                        if let notice { Text(notice) }
                        if let failure { Text(failure).textSelection(.enabled) }
                        ReplyPhotoProblems(photos: photos)
                    }
                    .navigationTitle("Reply").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done") { showingProblem = false } }
                }
            }
        }
    }

    private func send(_ draft: String, photos: ReplyPhotos, activation: UUID?) {
        guard list.notes.isActive(activation), !sending, request.availability(in: list).canSend(draft, photos: photos) else { return }
        let task = request.task
        let wait = request.wait
        let submission = ThreadSubmission(
            after: list.journal(of: task).last?.seq ?? 0, wait: wait.id,
            text: draft, images: photos.pictures.map(\.id)
        )
        sending = true
        Task {
            guard list.notes.isActive(activation) else { return }
            let result = await list.reply(submission.message, pictures: photos.pictures, to: task, target: .wait(wait)) {
                list.waits(task)
            }
            guard list.notes.isActive(activation) else { return }
            refusal = result
            if result == nil {
                list.notes.clearSubmitted(submission, in: task.id)
                dismiss()
            }
            sending = false
        }
    }
}
