import NiruxCore
import SwiftUI

extension EnvironmentValues {
    @Entry var allowsQuotes = false
}

struct ThreadMessage: View {
    let author: String
    let text: String
    let question: Bool
    var answered = false
    var line: ThreadHistory.Line.ID?
    @Environment(ThreadNavigation.self) private var navigation: ThreadNavigation?
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let mark = Color(uiColor: answered ? Theme.Color.success : Theme.Color.tint)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                let compact = size.isAccessibilitySize && line == nil
                let layout = size.isAccessibilitySize && !compact
                    ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 8))
                layout {
                    Text(author).font(.subheadline.bold()).foregroundStyle(.tint)
                    if question || answered {
                        Label(answered ? "Answered" : "Question", systemImage: answered ? "checkmark" : "bubble.left")
                            .foregroundStyle(mark)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                MessageMenu(text: text)
            }
            .font(.footnote.weight(.medium))
            let target = navigation?.target
            Transcript(text: text, passage: target?.line == line ? target : nil).equatable()
        }
        .padding(.leading, question || answered ? 13 : 0)
        .overlay(alignment: .leading) {
            if question || answered { Capsule().fill(mark).frame(width: 3) }
        }
    }
}

struct ThreadReply<Photos: View>: View {
    let text: String
    let hasPhotos: Bool
    let delivery: ThreadDelivery?
    @ViewBuilder let photos: () -> Photos
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let (quote, message) = ThreadQuote.split(text)
        VStack(alignment: .trailing, spacing: 6) {
            HStack {
                Text("You").font(.subheadline.bold())
                if !text.isEmpty { MessageMenu(text: text) }
            }
            if let quote {
                Text(quote)
                    .font(.subheadline)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.tint.opacity(0.12), in: .rect(cornerRadius: 16))
                    .accessibilityLabel("Quote, \(quote)")
            }
            if hasPhotos || !message.isEmpty {
                VStack(alignment: .trailing, spacing: 8) {
                    photos()
                    if !message.isEmpty {
                        Text(message).lineSpacing(3).textSelection(.enabled)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(.tint.opacity(0.22), in: .rect(topLeadingRadius: 20, bottomLeadingRadius: 20,
                                                                 bottomTrailingRadius: 5, topTrailingRadius: 20))
            }
            delivery
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, size.isAccessibilitySize ? 0 : 36)
    }
}

private struct Transcript: View, Equatable {
    let text: String
    let passage: ThreadPassage.ID?
    @Environment(ThreadNavigation.self) private var navigation: ThreadNavigation?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.text == rhs.text && lhs.passage == rhs.passage }

    var body: some View {
        let blocks = ThreadBlock.parse(text)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                BlockView(block: block)
                    .background {
                        if let navigation, let passage, passage.block == index {
                            ThreadLocator(navigation: navigation, passage: passage)
                        }
                    }
                    .padding(.top, index == 0 ? 0 : spacing(before: block))
            }
        }
        .lineSpacing(3)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func spacing(before block: ThreadBlock) -> CGFloat {
        if block.style == .tableRow(header: false) { return 1 }
        if case .heading = block.style { return 23 }
        return block.depth > 0 ? 8 : 14
    }
}

private struct BlockView: View {
    let block: ThreadBlock
    @Environment(\.allowsQuotes) private var allowsQuotes
    @Environment(ThreadNavigation.self) private var navigation: ThreadNavigation?
    @Environment(\.dynamicTypeSize) private var size
    @ScaledMetric(relativeTo: .body) private var indent = 19

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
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
        .padding(.leading, block.quoted ? 15 : 0)
        .padding(.vertical, block.quoted ? 4 : 0)
        .overlay(alignment: .leading) {
            if block.quoted {
                Capsule().fill(Color.accentColor.opacity(0.8)).frame(width: 3)
                    .accessibilityHidden(true)
            }
        }
        .padding(.leading, CGFloat(min(3, max(0, block.depth - 1))) * min(indent, 22))
        .accessibilityElement(children: block.depth > 0 ? .combine : .contain)
    }

    @ViewBuilder private var bodyText: some View {
        switch block.style {
        case .paragraph:
            let text = String(block.content.characters)
            if allowsQuotes, let navigation, block.depth == 0, !block.quoted, text.contains("\n") {
                HStack(alignment: .top) {
                    Text(block.content).frame(maxWidth: .infinity, alignment: .leading)
                    Button("Quote passage", systemImage: "arrowshape.turn.up.left") { navigation.citedPassage = text }
                        .labelStyle(.tapTarget)
                }
                .padding(.leading, 14)
                .padding(.vertical, 10)
                .background(.tint.opacity(0.09), in: .rect(cornerRadius: 17))
            } else {
                Text(block.content)
                    .contextMenu {
                        if allowsQuotes, let navigation {
                            Button("Quote passage", systemImage: "arrowshape.turn.up.left") { navigation.citedPassage = text }
                            // Why: this menu takes the long press that selects text.
                            Button("Copy passage", systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
                        }
                    }
            }
        case .heading(let level):
            Text(block.content)
                .font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline)
                .accessibilityAddTraits(.isHeader)
        case .rule: Divider()
        case .tableRow(let header):
            Group {
                if !size.isAccessibilitySize, (2...3).contains(block.cells.count) {
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(block.cells.indices, id: \.self) { i in
                            Text(block.cells[i]).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .accessibilityElement(children: .combine)
                } else {
                    Text(block.content).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .font(header ? .subheadline.bold() : .subheadline)
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(Color.primary.opacity(header ? 0.1 : 0.045))
        case .code(let language):
            let code = String(block.content.characters)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(language ?? "Code").font(.footnote.weight(.semibold))
                    Spacer()
                    CopyCode(code: code)
                        .labelStyle(.tapTarget)
                }
                .foregroundStyle(Color.primary.opacity(0.75))
                Text(language == "diff" ? Self.diff(code) : AttributedString(code)).font(.callout.monospaced()).padding(.bottom, 14)
            }
            .padding(.horizontal, 14)
            .background(.fill.quaternary, in: .rect(cornerRadius: 14))
        }
    }
}

private extension BlockView {
    static func diff(_ code: String) -> AttributedString {
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            var text = AttributedString(line)
            switch ThreadBlock.change(line) {
            case .added: text.foregroundColor = Color(uiColor: Theme.Color.success)
            case .removed: text.foregroundColor = Color(uiColor: Theme.Color.removed)
            case nil: break
            }
            return text
        }
        return lines.dropFirst().reduce(into: lines.first ?? AttributedString()) { $0 += AttributedString("\n") + $1 }
    }
}

private struct CopyCode: View {
    let code: String
    @State private var copied = false

    var body: some View {
        Button(copied ? "Code copied" : "Copy code", systemImage: copied ? "checkmark" : "doc.on.doc") {
            UIPasteboard.general.string = code
            copied = true
            AccessibilityNotification.Announcement(String(localized: "Code copied")).post()
        }
        .onChange(of: code) { copied = false }
    }
}

private struct MessageMenu: View {
    let text: String
    @State private var selecting = false

    var body: some View {
        Menu {
            Button("Copy message", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = text
                AccessibilityNotification.Announcement(String(localized: "Message copied")).post()
            }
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
        .preference(key: ThreadCovered.self, value: selecting)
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
