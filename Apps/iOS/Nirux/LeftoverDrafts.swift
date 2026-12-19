import NiruxCore
import SwiftUI

/// What was written in Lead threads this iPhone can't open again. Nothing here can send it.
struct LeftoverDrafts: View {
    let leftovers: [PhoneNotes.Leftover]
    let list: TaskList

    var body: some View {
        if !leftovers.isEmpty {
            Section {
                ForEach(leftovers) { LeftoverDraft(leftover: $0, list: list) }
            } header: {
                Text("Closed threads")
            } footer: {
                Text("These Lead threads no longer open on this iPhone. Copy your text or delete it.")
            }
            .listRowBackground(RowPane())
        }
    }
}

private struct LeftoverDraft: View {
    let leftover: PhoneNotes.Leftover
    let list: TaskList
    @State private var copied = false
    @State private var deleting = false
    @State private var failure: String?

    var body: some View {
        let (quote, body) = ThreadQuote.split(leftover.text)
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let space = list.spaces.first { $0.id == leftover.space }?.name
        VStack(alignment: .leading, spacing: 8) {
            Text(["Lead", space].compactMap(\.self).joined(separator: " · ")).font(.headline)
            if let quote { Text(quote).font(.subheadline).foregroundStyle(.secondary) }
            if !text.isEmpty { Text(text).textSelection(.enabled) }
            let photos = list.notes.pictures(leftover.images)
            if !photos.isEmpty {
                HStack(spacing: 10) {
                    ForEach(photos) { PhotoThumbnail(photo: $0).accessibilityLabel("Photo") }
                }
            }
            if !list.notes.missing(leftover.images).isEmpty { note("This draft has missing photos.") }
            switch leftover.delivery {
            case .unsent: EmptyView()
            case .queued: note("Still queued when last read · check on Mac before resending")
            case .declined: note("Message declined")
            case .unconfirmed: note("Delivery unconfirmed · check on Mac before resending")
            }
            if let failure { Text(failure).font(.footnote).foregroundStyle(.orange) }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 20) { actions(text) }
                VStack(alignment: .leading, spacing: 0) { actions(text) }
            }
            .buttonStyle(.borderless)
            .font(.subheadline.weight(.medium))
        }
        .confirmationDialog("Delete this draft from this iPhone?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Delete Draft", role: .destructive) {
                failure = list.notes.commit { $0.discard(leftover) } ? nil : list.notes.failure
            }
        }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary)
    }

    @ViewBuilder private func actions(_ text: String) -> some View {
        if !text.isEmpty {
            Button {
                UIPasteboard.general.string = text
                copied = true
                AccessibilityNotification.Announcement(String(localized: "Text copied")).post()
            } label: { name(copied ? "Text copied" : "Copy text") }
        }
        Button(role: .destructive) { deleting = true } label: { name("Delete Draft") }
            .foregroundStyle(Color(uiColor: Theme.Color.removed))
    }

    private func name(_ text: LocalizedStringKey) -> some View {
        Text(text).multilineTextAlignment(.leading).frame(minWidth: 44, minHeight: 44).contentShape(.rect)
    }
}
