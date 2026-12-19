import NiruxCore
import SwiftUI

struct RecoveredEditor: View {
    let message: TaskList.LocalMessage
    let list: TaskList
    let live: LiveTask
    let finished: () -> Void
    @State private var preparation = ReplyPhotos.Preparation()
    @State private var failure: String?
    @State private var deleting = false

    var body: some View {
        if let draft = list.recovered(message) {
            VStack(spacing: 0) {
                HStack(spacing: 16) {
                    Label("Recovered draft", systemImage: "square.and.pencil").fontWeight(.medium)
                    Spacer()
                    Button("Delete Draft", systemImage: "trash", role: .destructive) { deleting = true }
                        .labelStyle(.iconOnly)
                    Button("Close", action: finished)
                }
                .font(.subheadline)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                composer(draft)
            }
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .confirmationDialog("Delete this draft from this iPhone?", isPresented: $deleting, titleVisibility: .visible) {
                Button("Delete Draft", role: .destructive) {
                    if list.discardDraft(message) { finished() }
                }
            }
        }
    }

    private var text: Binding<String> {
        Binding(get: { list.recovered(message)?.text ?? "" }, set: { updated in
            guard let draft = list.recovered(message) else { return }
            list.notes.value.editRecovered(draft, text: updated, images: draft.images)
        })
    }

    private var photos: Binding<ReplyPhotos> {
        Binding(get: {
            let ids = list.recovered(message)?.images ?? []
            return ReplyPhotos(pictures: list.notes.pictures(ids), missing: list.notes.missing(ids), preparation: preparation)
        }, set: { updated in
            guard let draft = list.recovered(message) else { return }
            preparation = updated.preparation
            list.notes.update(draft, with: updated)
        })
    }

    private func composer(_ draft: PhoneNotes.RecoveredDraft) -> some View {
        let state = ThreadState(owner: .mac, status: live.status, waits: [], target: list.recoveredTarget(message),
                                selection: .direct(draft.address), dialogOnMac: live.hasTerminalDialog(in: list)) { $0.answered }
        let submit = {
            guard state.available, photos.wrappedValue.canSend(draft.text),
                  live.status != .stopped || draft.address.mode == .resume else { return }
            failure = list.sendDraft(message, draft: draft)
            if failure == nil { finished() }
        }
        return ThreadComposer(
            state: state, leadReadOnly: message.visit != nil && list.destination(message.task) == nil,
            note: failure ?? list.notes.failure, draft: text, photos: photos,
            choose: { _ in }, viewQuestion: nil,
            action: draft.address.mode == .resume ? .resumeAndSend(submit) : .send(submit)
        ) {
            ReplyPhotoPicker(photos: photos, support: .localDraft, notes: list.notes, activation: message.activation,
                             shown: !state.dialogOnMac)
        }
    }
}
