import NiruxCore
import SwiftUI

/// The way on for a session whose Mac is out of reach.
struct MoveBar: View {
    let offer: SessionMove.Offer
    let move: SessionMove?
    let action: (NiruxCloud.Machine) -> Void
    @Environment(\.dynamicTypeSize) private var size

    private var destination: String? { move?.isUnderway == true ? move?.machine.name : nil }
    private var problem: String? { move?.problem }

    var body: some View {
        ThreadBar(title: title, detail: detail) { mark } control: {
            if destination == nil, !offer.machines.isEmpty { control }
        }
        .sensoryFeedback(trigger: move?.stage) { _, stage in
            switch stage {
            case .asking: .impact
            case .failed: .warning
            case .taken, .over, nil: nil
            }
        }
        .onChange(of: title) { AccessibilityNotification.Announcement([title, detail].compactMap(\.self).joined(separator: ". ")).post() }
    }

    private var title: String {
        if let destination { return String(localized: "Going to \(destination)…") }
        return problem == nil ? String(localized: "Your Mac is away") : String(localized: "Not continued yet")
    }

    private var detail: String? {
        guard problem == nil, let copy = offer.copy else { return problem }
        let left = copy.leftAt?.formatted(.relative(presentation: .named)) ?? copy.at
        return copy.complete
            ? String(localized: "Its last copy: \(left).")
            : String(localized: "Its last copy: \(left). What came after stays on your Mac.")
    }

    @ViewBuilder private var mark: some View {
        if destination != nil { ProgressView() }
        else if problem != nil { Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange) }
        else { Image(systemName: "laptopcomputer.slash").foregroundStyle(.secondary) }
    }

    private var control: some View {
        Group {
            if offer.machines.count == 1, let machine = offer.machines.first {
                Button { action(machine) } label: { label("Continue on \(machine.name)") }
            } else {
                Menu { ForEach(offer.machines) { machine in Button(machine.name) { action(machine) } } } label: { label("Continue on…") }
            }
        }
        .buttonStyle(.glass)
        .accessibilityHint("Messages waiting for your Mac go along. On your Mac, Resume Here brings the session back.")
    }

    private func label(_ title: LocalizedStringKey) -> some View {
        Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
            .frame(maxWidth: size.isAccessibilitySize ? .infinity : nil, minHeight: 32)
    }
}
