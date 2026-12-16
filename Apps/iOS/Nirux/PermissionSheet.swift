import NiruxCore
import SwiftUI

/// A permission in full on a partial-height sheet: what the agent would
/// run, then Deny or Allow, which takes Face ID for a push or a merge.
struct PermissionSheet: View {
    let task: NiruxCloud.TaskSummary
    let wait: NiruxCloud.Wait
    let list: TaskList
    /// The task's waits, the freshest known: the wait answered elsewhere or
    /// closed ends the sheet.
    let waits: [NiruxCloud.Wait]
    @Environment(\.dismiss) private var dismiss
    @State private var height: CGFloat = 320
    /// Why this sheet's answer didn't hold, kept once the wait has closed.
    @State private var refusal: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if case .permission(let tool, let summary) = wait.ask {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Asks to use \(tool)").font(.title3.weight(.semibold))
                    Text(task.title).font(.subheadline).foregroundStyle(.secondary)
                }
                ScrollView {
                    Text(summary)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 180)
                .fixedSize(horizontal: false, vertical: true)
                .padding(12)
                .background(.fill.quaternary, in: .rect(cornerRadius: 12))
            }
            if wait.pushesOrMerges {
                Label("This pushes or merges: Face ID confirms it’s you.", systemImage: "faceid")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let refusal = refusal ?? list.refusal(wait, in: task) {
                Text(refusal).font(.footnote).foregroundStyle(.orange)
            }
            HStack(spacing: 12) {
                Button(role: .destructive) { decide(false) } label: { Text("Deny").frame(maxWidth: .infinity) }
                    .buttonStyle(.glass)
                Button { decide(true) } label: {
                    Label("Allow", systemImage: wait.pushesOrMerges ? "faceid" : "checkmark").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
            }
            .controlSize(.large)
            .disabled(list.isAnswering(wait, in: task) || !asks)
        }
        .padding(24)
        .padding(.top, 8)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .presentationDetents([.height(height)])
        .presentationDragIndicator(.visible)
        .onChange(of: asks) { if !asks, !list.isAnswering(wait, in: task), refusal == nil { dismiss() } }
    }

    private var asks: Bool { list.asks(wait, in: task, among: waits) }

    private func decide(_ allow: Bool) {
        let activation = list.notes.activation
        Task {
            guard list.notes.isActive(activation) else { return }
            let held = await list.answer(task, .permission(wait: wait.id, allow: allow), wait: wait, among: waits)
            guard list.notes.isActive(activation) else { return }
            refusal = held ? nil : list.refusal(wait, in: task)
            if held { dismiss() }
        }
    }
}
