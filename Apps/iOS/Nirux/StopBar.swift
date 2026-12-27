import NiruxCore
import SwiftUI

/// What goes on with a session, above its message field, and what can be done about it.
struct ThreadBar<Mark: View, Control: View>: View {
    let title: String
    let detail: String?
    @ViewBuilder let mark: Mark
    @ViewBuilder let control: Control
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 10))
        layout {
            HStack(spacing: 10) {
                mark.frame(minWidth: 24).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.subheadline.weight(.semibold))
                    if let detail {
                        Text(detail).font(.footnote).foregroundStyle(Color.primary.opacity(0.75))
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            control
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .frame(minHeight: 44)
    }
}

/// The agent's turn, with its Stop, and what became of the last Stop asked.
struct StopBar: View {
    let agent: String
    let state: AgentStop.State?
    /// The agent asks for a permission this iPhone can review.
    let answersHere: Bool
    /// Nil when nothing can be stopped from here.
    let action: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        ThreadBar(title: title, detail: detail) { mark } control: {
            if let action {
                Button(action: action) {
                    Label("Stop", systemImage: "stop.fill").font(.subheadline.weight(.semibold))
                        .frame(maxWidth: size.isAccessibilitySize ? .infinity : nil, minHeight: 32)
                }
                .buttonStyle(.glass)
                .tint(.red)
                .accessibilityLabel("Stop \(agent)")
                .accessibilityHint("Stops the current turn. You can write again right after.")
            }
        }
        .sensoryFeedback(trigger: state) { _, state in
            switch state {
            case .requested: .impact
            case .stopped, .resumed, .returned: .success
            case .refused, .expired, .unconfirmed, .failed: .warning
            case nil: nil
            }
        }
        .onChange(of: state) { _, state in
            guard state != nil else { return }
            AccessibilityNotification.Announcement([title, detail].compactMap(\.self).joined(separator: ". ")).post()
        }
    }

    @ViewBuilder private var mark: some View {
        switch state {
        case nil: Image(systemName: "waveform").foregroundStyle(TaskList.Activity.working.tint)
        case .requested: ProgressView()
        case .stopped, .returned: Image(systemName: "stop.circle.fill").foregroundStyle(.secondary)
        case .resumed: Image(systemName: "arrow.clockwise.circle.fill").foregroundStyle(TaskList.Activity.working.tint)
        case .refused, .expired, .failed: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
        case .unconfirmed: Image(systemName: "questionmark.circle.fill").foregroundStyle(.orange)
        }
    }

    private var title: String { state?.title ?? String(localized: "\(agent) is working") }
    private var detail: String? { state?.detail(agent, answersHere: answersHere) }
}

extension TaskList {
    /// The Stop an agent of the home shows: asked, or done. An alert says the others.
    func shownStop(_ agent: AgentRow) -> AgentStop.State? {
        agent.task.flatMap { askedStop($0) }.flatMap { [.requested, .stopped].contains($0) ? $0 : nil }
    }
}

extension AgentStop.State {
    /// Beside an agent of the home.
    var symbol: String { self == .requested ? "hourglass" : "stop.fill" }

    var title: String {
        switch self {
        case .requested: String(localized: "Stop requested…")
        case .stopped, .resumed, .returned: String(localized: "Stopped")
        case .refused, .expired, .failed: String(localized: "Not stopped")
        case .unconfirmed: String(localized: "Stop unconfirmed")
        }
    }

    func detail(_ agent: String, answersHere: Bool) -> String {
        switch self {
        case .requested: String(localized: "Waiting for your Mac")
        case .stopped: String(localized: "Write to pick up from here.")
        case .resumed: String(localized: "\(agent) went on with your message.")
        case .returned: String(localized: "Your message is back in the prompt on your Mac.")
        case .refused(.question) where answersHere: String(localized: "Answer its request first.")
        case .refused(.question): String(localized: "The agent is waiting for your answer on your Mac.")
        case .refused(.turnOver): String(localized: "That turn was already over.")
        case .refused(.alreadyAsked): String(localized: "A Stop already went out for this turn.")
        case .refused(.agentGone): String(localized: "The agent isn’t at the front of its terminal.")
        case .refused: String(localized: "Nothing was sent to the agent. Check on your Mac.")
        case .expired: String(localized: "Your Mac didn’t answer within 30 seconds.")
        case .unconfirmed: String(localized: "Check on your Mac.")
        case .failed(let why): why
        }
    }
}

/// Moves a bar and what it pushes together, so the message field stays where it is.
struct BarMotion<Shown: Equatable>: ViewModifier {
    /// Nil without a bar.
    let shown: Shown?
    @AppStorage("animatesInterface") private var animates = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(animates && !reduceMotion ? .smooth(duration: 0.25) : nil, value: shown)
    }
}
