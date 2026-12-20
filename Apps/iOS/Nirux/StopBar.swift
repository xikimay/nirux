import SwiftUI

/// The agent's turn, with its Stop, and what became of the last Stop asked.
struct StopBar: View {
    let agent: String
    let stop: AgentStop?
    /// Nil when nothing can be stopped from here.
    let action: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 10))
        layout {
            HStack(spacing: 10) {
                mark.frame(width: 24).accessibilityHidden(true)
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
            if let action {
                Button(action: action) {
                    Label("Stop", systemImage: "stop.fill").font(.subheadline.weight(.semibold))
                        .frame(maxWidth: size.isAccessibilitySize ? .infinity : nil, minHeight: 32)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .tint(.red)
                .accessibilityLabel("Stop \(agent)")
                .accessibilityHint("Stops the current turn. You can write again right after.")
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .frame(minHeight: 44)
        .sensoryFeedback(trigger: stop?.state) { _, state in
            switch state {
            case .requested: .impact
            case .stopped, .resumed: .success
            case .refused, .unconfirmed, .failed: .warning
            case nil: nil
            }
        }
        .onChange(of: stop?.state) { _, state in
            guard state != nil else { return }
            AccessibilityNotification.Announcement([title, detail].compactMap(\.self).joined(separator: ". ")).post()
        }
    }

    @ViewBuilder private var mark: some View {
        switch stop?.state {
        case nil: Image(systemName: "waveform").foregroundStyle(TaskList.Activity.working.tint)
        case .requested: ProgressView()
        case .stopped: Image(systemName: "stop.circle.fill").foregroundStyle(.secondary)
        case .resumed: Image(systemName: "arrow.clockwise.circle.fill").foregroundStyle(TaskList.Activity.working.tint)
        case .refused, .failed: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
        case .unconfirmed: Image(systemName: "questionmark.circle.fill").foregroundStyle(.orange)
        }
    }

    private var title: String {
        switch stop?.state {
        case nil: String(localized: "\(agent) is working")
        case .requested: String(localized: "Stop requested…")
        case .stopped: String(localized: "Stopped")
        case .resumed: String(localized: "Stopped, then resumed")
        case .refused, .failed: String(localized: "Not stopped")
        case .unconfirmed: String(localized: "Stop unconfirmed")
        }
    }

    private var detail: String? {
        switch stop?.state {
        case nil: nil
        case .requested: String(localized: "Waiting for your Mac")
        case .stopped: String(localized: "Write to pick up from here.")
        case .resumed: String(localized: "\(agent) went on with your message.")
        case .refused(.permission): String(localized: "A permission is waiting. Answer it on your Mac.")
        case .refused(.turnOver): String(localized: "That turn was already over.")
        case .refused(.agentAway): String(localized: "The agent isn’t at the front of its terminal.")
        case .refused(.expired): String(localized: "Your Mac didn’t answer within 30 seconds.")
        case .refused(.other): String(localized: "Your Mac couldn’t do it now.")
        case .unconfirmed: String(localized: "Check on your Mac.")
        case .failed(let why): why
        }
    }
}
