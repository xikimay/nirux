import NiruxCore
import SwiftUI

/// The tap area is the label's: a frame around the button leaves it the size of the icon.
struct TapTargetLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        Label(configuration).labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44).contentShape(.rect)
    }
}

extension LabelStyle where Self == TapTargetLabelStyle {
    static var tapTarget: Self { .init() }
}

struct RowLabelStyle: LabelStyle {
    let title: Color
    let icon: Color
    @Environment(\.dynamicTypeSize) private var size

    init(title: Color, icon: Color) {
        self.title = title
        self.icon = icon
    }

    func makeBody(configuration: Configuration) -> some View {
        if size.isAccessibilitySize {
            configuration.title.foregroundStyle(title)
        } else {
            Label { configuration.title.foregroundStyle(title) } icon: { configuration.icon.foregroundStyle(icon) }
        }
    }
}

extension LabelStyle where Self == RowLabelStyle {
    static var row: Self { .init(title: .primary, icon: Color(uiColor: Theme.Color.tint)) }
    static var destructiveRow: Self { .init(title: Color(uiColor: Theme.Color.removed), icon: Color(uiColor: Theme.Color.removed)) }
}

struct RowPane: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if scheme == .dark { AgentPane(character: nil) } else { Color(uiColor: .secondarySystemGroupedBackground) }
    }
}

struct HomeBackground: View {
    @Environment(\.colorScheme) private var scheme

    static let night = Color(red: 0.06, green: 0.06, blue: 0.09)

    static func top(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.10, green: 0.12, blue: 0.21) : Color(red: 0.91, green: 0.93, blue: 1)
    }

    var body: some View {
        LinearGradient(
            colors: [Self.top(scheme), scheme == .dark ? Self.night : Color(uiColor: .systemGroupedBackground)],
            startPoint: .topLeading, endPoint: .center
        )
        .ignoresSafeArea()
    }
}

struct AgentPane: View {
    let character: AgentCharacter?
    @Environment(\.accessibilityReduceTransparency) private var opaque

    var body: some View {
        LinearGradient(
            colors: [Color(red: 0.17, green: 0.19, blue: 0.30), Color(red: 0.12, green: 0.13, blue: 0.20)],
            startPoint: .leading, endPoint: .trailing
        )
        .overlay {
            if let character, !opaque {
                RadialGradient(
                    colors: [Color(uiColor: Theme.Color.characterLight(character.light)).opacity(0.21), .clear],
                    center: UnitPoint(x: 0.12, y: 0.5), startRadius: 0, endRadius: 64
                )
            }
        }
    }
}

struct AgentTitle: View {
    let agent: AgentRow
    let readOnly: Bool
    let activity: TaskList.Activity
    let step: NiruxCloud.Step?
    let animates: Bool
    @State private var visible = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 14))
        layout {
            AgentBadge(
                character: agent.character, state: activity.pose, side: 60,
                moves: animates && visible && ![.stopped, .away, .unknown].contains(activity), isLead: agent.isLead
            )
            VStack(alignment: .leading, spacing: 4) {
                Text(agent.title)
                    .font(.title3.bold())
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                HStack(spacing: 5) {
                    Image(systemName: "square.stack.3d.up").accessibilityHidden(true)
                    let space = agent.space?.name ?? String(localized: "No Space")
                    Text(agent.isLead ? space : "\(space) · \(agent.agentName)")
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    Image(systemName: agent.task?.owner != .cloud ? "laptopcomputer" : "cloud")
                        .accessibilityLabel(agent.task?.owner != .cloud ? "on your Mac" : "online")
                }
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.76))
                let details = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 5))
                details {
                    HStack(spacing: 5) {
                        let locked = readOnly && activity != .away
                        Image(systemName: locked ? "lock" : activity.symbol(of: agent.task)).accessibilityHidden(true)
                        Text(locked ? String(localized: "Read-only") : activity.title(of: agent.task))
                    }
                    .foregroundStyle(activity.tint)
                    .layoutPriority(1)
                    if activity == .working, let step {
                        Text((typeSize.isAccessibilitySize ? "" : "· ") + step.shown)
                            .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                            .foregroundStyle(.white.opacity(0.76))
                    }
                }
                .font(.subheadline.weight(.medium))
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.white)
        .opacity(activity.opacity)
        .onScrollVisibilityChange(threshold: 0.1) { visible = $0 }
    }
}

extension TaskList.Activity {
    var opacity: Double { self == .away ? 0.55 : 1 }

    var pose: CharacterState {
        switch self {
        case .asking: .asking
        case .working: .working
        case .received, .idle, .stopped, .away, .unknown: .idle
        }
    }

    var tint: Color {
        switch self {
        case .asking: Color(uiColor: Theme.Color.waiting)
        case .working: Color(uiColor: Theme.Color.working)
        default: .white.opacity(0.8)
        }
    }

    var symbol: String {
        switch self {
        case .asking: "bubble.left.fill"
        case .received: "checkmark.circle"
        case .working: "waveform"
        case .idle: "circle"
        case .stopped: "stop.circle"
        case .away: "laptopcomputer.slash"
        case .unknown: "questionmark.circle"
        }
    }

    func title(of task: NiruxCloud.TaskSummary?) -> String {
        self == .away && task?.owner == .cloud ? String(localized: "Away") : title
    }

    func symbol(of task: NiruxCloud.TaskSummary?) -> String {
        self == .away && task?.owner == .cloud ? "server.rack" : symbol
    }

    var title: String {
        switch self {
        case .asking: String(localized: "Needs you")
        case .received: String(localized: "Answer received")
        case .working: String(localized: "Working")
        case .idle: String(localized: "Idle")
        case .stopped: String(localized: "Stopped")
        case .away: String(localized: "Mac away")
        case .unknown: String(localized: "Status unknown")
        }
    }
}
