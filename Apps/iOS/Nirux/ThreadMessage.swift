import NiruxCore
import SwiftUI

struct ThreadMessage: View {
    let author: String
    let text: String
    let question: Bool
    let latest: Bool
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 8))
                layout {
                    Text(author).font(.subheadline.bold())
                    if question {
                        Label {
                            Text("Needs your reply")
                        } icon: {
                            Image(systemName: "bubble.left.fill").foregroundStyle(.orange)
                        }
                    } else {
                        Text(latest ? "Latest" : "Earlier").foregroundStyle(Color.primary.opacity(0.75))
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                MessageMenu(text: text)
            }
            .font(.footnote.weight(.medium))
            Transcript(text: text).equatable()
        }
    }
}

struct ThreadReply: View {
    let text: String
    let images: [UUID]
    let receipt: ThreadHistory.Receipt?
    let task: String
    let list: TaskList
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            HStack {
                Text("You").font(.subheadline.bold())
                if !text.isEmpty { MessageMenu(text: text) }
            }
            VStack(alignment: .trailing, spacing: 8) {
                ForEach(images, id: \.self) { ReplyPhoto(id: $0, task: task, list: list) }
                if !text.isEmpty {
                    Text(text).lineSpacing(3).textSelection(.enabled)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Color.accentColor.opacity(0.13), in: .rect(cornerRadius: 19))
            if let receipt {
                Group {
                    switch receipt {
                    case .sent: Label("Reply sent", systemImage: "checkmark")
                    case .delivered: Label("Reply delivered", systemImage: "checkmark.circle")
                    case .missed: Label("Closed without delivery", systemImage: "exclamationmark.circle")
                    }
                }
                .font(.footnote)
                .foregroundStyle(Color.primary.opacity(0.75))
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, size.isAccessibilitySize ? 0 : 36)
    }
}

private struct Transcript: View, Equatable {
    let text: String

    var body: some View {
        let blocks = ThreadBlock.parse(text)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                BlockView(block: block)
                    .padding(.top, index == 0 ? 0 : block.depth > 0 ? 9 : 15)
            }
        }
        .lineSpacing(3)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct BlockView: View {
    let block: ThreadBlock
    @ScaledMetric(relativeTo: .body) private var indent = 19

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            if block.quoted {
                Capsule().fill(.secondary.opacity(0.5)).frame(width: 3).padding(.trailing, 10)
                    .accessibilityHidden(true)
            }
            if block.depth > 0 {
                Text(block.marker ?? "")
                    .font(.body.weight(.medium).monospacedDigit())
                    .foregroundStyle(Color.primary.opacity(0.75))
                    .frame(minWidth: indent, alignment: .leading)
                    .padding(.trailing, 4)
                    .accessibilityHidden(block.marker == "•")
            }
            bodyText
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, CGFloat(min(3, max(0, block.depth - 1))) * min(indent, 22))
        .accessibilityElement(children: block.depth > 0 ? .combine : .contain)
    }

    @ViewBuilder private var bodyText: some View {
        switch block.style {
        case .paragraph: Text(block.content)
        case .heading(let level):
            Text(block.content)
                .font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline)
                .accessibilityAddTraits(.isHeader)
        case .rule: Divider()
        case .code(let language):
            let code = String(block.content.characters)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(language ?? "Code").font(.footnote.weight(.semibold))
                    Spacer()
                    Button("Copy code", systemImage: "doc.on.doc") { UIPasteboard.general.string = code }
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(.rect)
                }
                .foregroundStyle(Color.primary.opacity(0.75))
                Text(code).font(.callout.monospaced()).padding(.bottom, 14)
            }
            .padding(.horizontal, 14)
            .background(.fill.quaternary, in: .rect(cornerRadius: 14))
        }
    }
}

private struct MessageMenu: View {
    let text: String
    @State private var selecting = false

    var body: some View {
        Menu {
            Button("Copy message", systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
            Button("Select text", systemImage: "selection.pin.in.out") { selecting = true }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.medium))
                .foregroundStyle(Color.primary.opacity(0.75))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Message options")
        .sheet(isPresented: $selecting) {
            NavigationStack {
                SelectableMessage(text: text)
                    .navigationTitle("Select text")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done") { selecting = false } }
            }
        }
    }
}

/// iPhone Text selection is per view. A single text view lets a selection
/// cross Markdown blocks and preserves the original message when copying.
private struct SelectableMessage: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = .init(top: 16, left: 16, bottom: 16, right: 16)
        view.text = text
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {}
}
