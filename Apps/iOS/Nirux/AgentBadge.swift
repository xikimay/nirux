import NiruxCore
import SwiftUI

struct AgentBadge: View {
    let role: NiruxCloud.Role
    @ScaledMetric private var side = 34.0

    var body: some View {
        switch role.kind {
        case .lead: badge(.lead, light: .accentColor)
        case .agent:
            if let character = role.character {
                let rgb = character.light.rgb
                let color = Color(
                    red: Double(rgb >> 16) / 255,
                    green: Double((rgb >> 8) & 255) / 255,
                    blue: Double(rgb & 255) / 255
                )
                badge(.agent(character), light: color)
            } else {
                Image(systemName: "person.crop.circle").frame(width: side, height: side).accessibilityLabel("Agent")
            }
        }
    }

    private func badge(_ figure: GlassFigure, light: Color) -> some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / GlassFigure.unit, y: size.height / GlassFigure.unit)
            let path = Path(figure.outline)
            let fill = Gradient(colors: [.white.opacity(0.9), light, light.opacity(0.55)])
            context.fill(path, with: .linearGradient(fill, startPoint: .zero, endPoint: CGPoint(x: 8, y: 32)))
            context.stroke(path, with: .color(light), lineWidth: 0.8)
            for eye in figure.eyeCentres {
                let radius = figure.eye.radius
                let dot = CGRect(x: eye.x - radius, y: eye.y - radius, width: radius * 2, height: radius * 2)
                context.fill(Path(ellipseIn: dot), with: .color(.black.opacity(0.8)))
            }
        }
        .frame(width: side, height: side)
        .accessibilityLabel(figure == .lead ? "Lead" : "Agent")
    }
}
