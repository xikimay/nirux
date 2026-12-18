import NiruxCore
import SwiftUI

struct RequestBody: View {
    let request: TaskRequest
    let list: TaskList
    let review: (TaskRequest) -> Void
    let reply: (TaskRequest) -> Void
    var read: ((TaskRequest) -> Void)?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        if let task = request.current(in: list) {
            let wait = request.wait
            VStack(alignment: .leading, spacing: 12) {
                if list.isAnswered(wait, in: task) {
                    Label("Answer received. Waiting for the agent to read it.", systemImage: "checkmark.circle")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else if list.isAnswering(wait, in: task) {
                    ProgressView("Sending answer…")
                } else {
                    switch wait.ask {
                    case .permission(let tool, let summary):
                        Button { review(request) } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 5) {
                                    Label("Allow \(tool)?", systemImage: "hand.raised")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Color(uiColor: Theme.Color.permission))
                                    Text(summary).font(.footnote.monospaced()).lineLimit(size.isAccessibilitySize ? nil : 2)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            }
                            .frame(minHeight: 44)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Review the full request")
                        .disabled(!request.canDecide(in: list))
                    case .reply(let said):
                        let drafted = list.notes.value.draftReplies(task.id).contains(wait.id)
                        let prompt = said.flatMap { $0.count > 360 ? SessionPreview(journal: list.journal(of: task), question: wait).question : $0 }
                        Text(prompt ?? said ?? String(localized: "Waiting for your reply."))
                            .font(.body.weight(.medium))
                            .lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
                        layout {
                            if let read {
                                Button { read(request) } label: {
                                    HStack(spacing: 5) {
                                        Text("Read thread")
                                        Image(systemName: "chevron.right").font(.caption)
                                    }
                                    .frame(minHeight: 44)
                                }
                                .buttonStyle(.borderless)
                                .font(.subheadline.weight(.medium))
                            }
                            if !size.isAccessibilitySize { Spacer(minLength: 0) }
                            Button { reply(request) } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: "arrowshape.turn.up.left")
                                    Text(drafted ? "Resume Draft" : "Reply")
                                }
                                .font(.body.weight(.semibold))
                                .foregroundStyle(scheme == .dark ? Color.black : Color.white)
                            }
                            .buttonStyle(.glassProminent)
                            .controlSize(.large)
                            .buttonBorderShape(.capsule)
                            .disabled(request.availability(in: list) != .open)
                        }
                        if let notice = request.availability(in: list).notice {
                            Text(notice).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                if let refusal = list.refusal(wait, in: task) {
                    Text(refusal).font(.footnote).foregroundStyle(.orange)
                }
            }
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
                let chosen = conflict.chosen ? String(localized: "Allow") : String(localized: "Deny")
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
