import NiruxCore
import SwiftUI

/// The Mac character view's palette on the phone.
enum Theme {
    enum Color {
        static let accent = UIColor(rgb: 0x78A3F7)
        static let working = UIColor(rgb: 0x4CC38A)
        static let waiting = UIColor(rgb: 0xF5A623)
        static let error = UIColor(rgb: 0xF0656B)
        static let permission = UIColor { $0.userInterfaceStyle == .dark ? .systemOrange : UIColor(rgb: 0x9E4708) }
        static let tint = adaptive(light: 0x0F4FA8, dark: 0x78A3F7)
        static let success = adaptive(light: 0x1B7A4B, dark: 0x4CC38A)
        static let removed = adaptive(light: 0xB3261E, dark: 0xF0656B)
        static let characterGlass = UIColor.white.withAlphaComponent(0.14)
        static let characterRim = ([0.85, 0.18, 0.32] as [CGFloat]).map { UIColor.white.withAlphaComponent($0) }
        static let characterShine = UIColor.white.withAlphaComponent(0.42)
        static let characterLids = UIColor.white.withAlphaComponent(0.5)
        static let characterFailed = error

        static func characterLight(_ light: AgentCharacter.Light) -> UIColor { UIColor(rgb: light.rgb) }

        private static func adaptive(light: UInt32, dark: UInt32) -> UIColor {
            UIColor { UIColor(rgb: $0.userInterfaceStyle == .dark ? dark : light) }
        }
    }
}

private extension UIColor {
    convenience init(rgb: UInt32) {
        self.init(red: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}

struct AgentBadge: View {
    let character: AgentCharacter?
    let state: CharacterState
    let side: CGFloat
    var moves = false
    var isLead = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Group {
            if let figure = isLead ? .lead : character.map(GlassFigure.agent) {
                Portrait(figure: figure, state: state, side: side, moves: moves && !reduceMotion && phase == .active)
                    .id(figure)
                    // Why: the view draws its character for one side.
                    .id(side)
            } else {
                Image(systemName: "person.crop.circle")
                    .resizable().scaledToFit().padding(side * 0.12)
                    .foregroundStyle(.white.opacity(0.8))
            }
        }
        .frame(width: side, height: side)
        .accessibilityLabel(isLead ? "Lead" : "Agent")
    }
}

private struct Portrait: UIViewRepresentable {
    let figure: GlassFigure
    let state: CharacterState
    let side: CGFloat
    let moves: Bool

    @MainActor final class Coordinator {
        var blinking: Task<Void, Never>?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> AgentCharacterView {
        AgentCharacterView(figure, state: state, side: side, moves: moves)
    }

    func updateUIView(_ view: AgentCharacterView, context: Context) {
        let previous = view.state
        view.moves = moves
        view.state = state
        view.play(from: previous, since: CACurrentMediaTime())

        let coordinator = context.coordinator
        guard moves, state.looksAround else {
            coordinator.blinking?.cancel()
            coordinator.blinking = nil
            return
        }
        guard coordinator.blinking == nil else { return }
        coordinator.blinking = Task { @MainActor [weak view] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(Double.random(in: 2.6...6.4))) } catch { return }
                guard let view, view.moves, view.state.looksAround else { return }
                view.blink(since: CACurrentMediaTime())
            }
        }
    }

    static func dismantleUIView(_ view: AgentCharacterView, coordinator: Coordinator) {
        view.moves = false
        coordinator.blinking?.cancel()
    }
}
