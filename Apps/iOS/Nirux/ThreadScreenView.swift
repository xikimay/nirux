import SwiftUI

struct ThreadCovered: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = nextValue() || value
    }
}

struct ThreadScreenView: View {
    let live: LiveTask
    let scope: ScreenFeed.Scope
    let author: String

    var body: some View {
        if let text = live.screen.preview(for: scope, journal: live.journal) {
            VStack(alignment: .leading, spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { heading }
                    VStack(alignment: .leading) { heading }
                }
                .frame(minHeight: 44)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                ScreenText(text: text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .privacySensitive()
            }
            .padding(.horizontal, 20)
            .transition(.identity)
        }
    }

    @ViewBuilder private var heading: some View {
        Text(author).font(.subheadline.bold()).foregroundStyle(.tint)
        Label("Live from Mac", systemImage: "macbook")
            .font(.footnote.weight(.medium))
            .foregroundStyle(.secondary)
    }
}

/// Clear the actual pixels before iOS snapshots the window, even if SwiftUI hasn't redrawn yet.
private struct ScreenText: UIViewRepresentable {
    let text: String

    final class Label: UILabel {
        @objc func clear() {
            isHidden = true
            text = nil
        }
    }

    func makeUIView(context: Context) -> Label {
        let label = Label()
        label.numberOfLines = 0
        for name in [UIApplication.willResignActiveNotification, UIApplication.protectedDataWillBecomeUnavailableNotification] {
            NotificationCenter.default.addObserver(label, selector: #selector(Label.clear), name: name, object: nil)
        }
        return label
    }

    static func dismantleUIView(_ label: Label, coordinator: ()) {
        NotificationCenter.default.removeObserver(label)
        label.clear()
    }

    func updateUIView(_ label: Label, context: Context) {
        guard UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable else { return label.clear() }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        let traits = UITraitCollection(preferredContentSizeCategory: .init(context.environment.dynamicTypeSize))
        label.attributedText = NSAttributedString(string: text, attributes: [
            .font: UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits), .paragraphStyle: style
        ])
        label.isHidden = false
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Label, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        return uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
    }
}
