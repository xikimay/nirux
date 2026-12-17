import NiruxCore
import SwiftUI

struct SpaceSwitcher: View {
    let spaces: [NiruxCloud.Space]
    let selected: String?
    @Binding var browsing: Bool
    let choose: (String?) -> Void
    @Environment(\.dynamicTypeSize) private var size

    private var current: String { spaces.first { $0.id == selected }?.name ?? "All Spaces" }

    var body: some View {
        HStack(spacing: 4) {
            Button { browsing = true } label: {
                HStack(spacing: 5) {
                    Image(systemName: "square.stack.3d.up")
                    if size.isAccessibilitySize || spaces.isEmpty {
                        Text(current).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.down").font(.caption)
                    }
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
            }
            .accessibilityLabel("Space").accessibilityValue(current)
            .disabled(spaces.isEmpty)
            if !size.isAccessibilitySize && !spaces.isEmpty {
                ScrollViewReader { reader in
                    ScrollView(.horizontal) {
                        HStack(spacing: 2) {
                            if selected == nil { tab(nil, title: "All Spaces") }
                            ForEach(spaces, id: \.id) { space in
                                tab(space.id, title: space.name).id(space.id)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize)
                    .onChange(of: selected, initial: true) {
                        if let selected { reader.scrollTo(selected, anchor: .center) }
                    }
                }
            }
        }
        .font(.subheadline.weight(.semibold))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.trailing, 3)
        .background(.quaternary.opacity(0.65), in: .rect(cornerRadius: 16))
    }

    private func tab(_ id: String?, title: String) -> some View {
        Button { choose(id) } label: {
            Text(title)
                .lineLimit(1).truncationMode(.middle)
                .padding(.horizontal, 12)
                .frame(minWidth: 76, maxWidth: 175, minHeight: 38)
                .foregroundStyle(id == selected ? Color.accentColor : .secondary)
                .background {
                    if id == selected {
                        RoundedRectangle(cornerRadius: 13)
                            .fill(Color(uiColor: .secondarySystemGroupedBackground))
                            .shadow(color: .black.opacity(0.09), radius: 2, y: 1)
                    }
                }
                .frame(minHeight: 44)
                .contentShape(.rect)
        }
        .accessibilityAddTraits(id == selected ? .isSelected : [])
    }
}

struct SpacePicker: View {
    let spaces: [NiruxCloud.Space]
    let selected: String?
    let choose: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List {
                if query.isEmpty { item(nil, title: "All Spaces") }
                ForEach(spaces.filter { query.isEmpty || $0.name.localizedStandardContains(query) }, id: \.id) { space in
                    item(space.id, title: space.name)
                }
            }
            .searchable(text: $query, prompt: "Find a space")
            .navigationTitle("Spaces")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }

    private func item(_ id: String?, title: String) -> some View {
        Button { choose(id) } label: {
            HStack {
                Text(title).foregroundStyle(.primary)
                Spacer()
                if selected == id { Image(systemName: "checkmark") }
            }
        }
        .accessibilityAddTraits(selected == id ? .isSelected : [])
    }
}
