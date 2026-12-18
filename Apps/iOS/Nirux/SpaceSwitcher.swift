import NiruxCore
import SwiftUI

struct SpaceSwitcher: View {
    let spaces: [NiruxCloud.Space]
    let selected: String?
    let browse: () -> Void

    var body: some View {
        let current = spaces.first { $0.id == selected }?.name ?? String(localized: "All Spaces")
        Button(action: browse) {
            HStack(spacing: 8) {
                Image(systemName: "square.stack.3d.up").foregroundStyle(.tint)
                Text(current).lineLimit(1).truncationMode(.middle)
                if !spaces.isEmpty { Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary) }
            }
            .font(.body.weight(.semibold))
            .padding(.horizontal, 15)
            .frame(minHeight: 44)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .glassEffect(in: .capsule)
        .accessibilityLabel("Space").accessibilityValue(current)
        .disabled(spaces.isEmpty)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SpacePicker: View {
    let list: TaskList
    let selected: String?
    let choose: (String?) -> Void
    let open: (SessionRoute) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List {
                if query.isEmpty { item(nil, title: String(localized: "All Spaces")) }
                ForEach(list.spaces, id: \.id) { space in
                    let matches = query.isEmpty || space.name.localizedStandardContains(query)
                    let rows = list.shortcuts(in: space.id).filter { matches || $0.title.localizedStandardContains(query) }
                    if matches || !rows.isEmpty {
                        Section {
                            item(space.id, title: space.name)
                            ForEach(rows, id: \.id) { task in
                                Button {
                                    let route = SessionRoute(id: task.id, in: list)
                                    guard list.restorableSpace(route) == space.id else { return }
                                    open(route)
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: "doc.text").foregroundStyle(.tint)
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(task.title).font(.headline)
                                            detail(task).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                        Spacer()
                                        SessionMarks(list: list, task: task, showsDraft: false)
                                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                    }
                                    .frame(minHeight: 44)
                                    .contentShape(.rect)
                                }
                                .buttonStyle(.plain)
                                .accessibilityValue(space.name)
                                .accessibilityHint("Open session")
                            }
                        }
                    }
                }
            }
            .listSectionSpacing(12)
            .contentMargins(.top, 6, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .background(HomeBackground())
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Find a space or shortcut")
            .navigationTitle("Spaces")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder private func detail(_ task: NiruxCloud.TaskSummary) -> some View {
        let saved = list.notes.value
        if saved.hasDraft(task.id) {
            let count = ([nil] + saved.draftReplies(task.id).map(Optional.some))
                .reduce(0) { $0 + saved.pictures(task.id, wait: $1).count }
            HStack(spacing: 5) {
                Text("Draft")
                if count > 0 {
                    Image(systemName: "photo")
                    Text(count, format: .number)
                }
            }
        } else if list.requests(task).contains(where: { $0.permission != nil }) {
            Text("Permission")
        } else if list.activity(task) == .asking {
            Text("Question")
        } else {
            let preview = SessionPreview(journal: list.journal(of: task), question: nil)
            switch preview.change {
            case .message(let text): Text(text)
            case .step(let step): Text(step.shown)
            case nil: Text(task.agentName)
            }
        }
    }

    private func item(_ id: String?, title: String) -> some View {
        Button { choose(id) } label: {
            HStack(spacing: 12) {
                Image(systemName: "square.stack.3d.up").foregroundStyle(.tint)
                Text(title).font(.headline)
                Spacer()
                if id == selected { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(id == selected ? .isSelected : [])
    }
}
