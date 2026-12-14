#if canImport(CoreGraphics)
import CoreGraphics

/// What a glass character draws: the Lead's star, or a kept agent's pebble.
public enum GlassFigure: Hashable, Sendable {
    case lead
    case agent(AgentCharacter)
}

/// Lengths are in a 32-point square, y down, whatever size the character shows at.
public extension GlassFigure {
    static let unit: CGFloat = 32
    static let centre = CGPoint(x: 16, y: 16)

    /// The height its eyes sit at.
    var eyeLine: CGFloat {
        guard case .agent(let character) = self else { return 16 }
        return switch character.shape {
        case .round, .squircle: 16.5
        case .capsule: 15.5
        case .pill: 16
        case .triangle: 19.5
        case .hexagon: 16.4
        case .drop: 19.2
        case .diamond: 16.2
        case .dome: 18.5
        case .egg: 18
        case .shield: 13.5
        case .pentagon: 16.8
        }
    }

    /// An eye: how far from the middle, its radius, and shut, half its width and how deep it curves.
    var eye: (spread: CGFloat, radius: CGFloat, shutHalfWidth: CGFloat, shutDepth: CGFloat) {
        self == .lead ? (3, 1.3, 1.8, 1.17) : (4.4, 1.9, 2.4, 1.71)
    }

    var eyeCentres: [CGPoint] { [-1, 1].map { CGPoint(x: Self.centre.x + $0 * eye.spread, y: eyeLine) } }

    /// The light inside: under its eyes.
    var glow: CGRect {
        let radii = self == .lead ? CGSize(width: 4, height: 3) : CGSize(width: 7.5, height: 4.5)
        return CGRect(x: Self.centre.x - radii.width, y: eyeLine + 4.5 - radii.height, width: radii.width * 2, height: radii.height * 2)
    }

    var outline: CGPath {
        guard case .agent(let character) = self else {
            let star = CGMutablePath()
            star.move(to: CGPoint(x: 16, y: 1.8))
            star.addCurve(to: CGPoint(x: 28.2, y: 14), control1: CGPoint(x: 17.3, y: 9.2), control2: CGPoint(x: 20.8, y: 12.7))
            star.addLine(to: CGPoint(x: 28.2, y: 18))
            star.addCurve(to: CGPoint(x: 16, y: 30.2), control1: CGPoint(x: 20.8, y: 19.3), control2: CGPoint(x: 17.3, y: 22.8))
            star.addCurve(to: CGPoint(x: 3.8, y: 18), control1: CGPoint(x: 14.7, y: 22.8), control2: CGPoint(x: 11.2, y: 19.3))
            star.addLine(to: CGPoint(x: 3.8, y: 14))
            star.addCurve(to: CGPoint(x: 16, y: 1.8), control1: CGPoint(x: 11.2, y: 12.7), control2: CGPoint(x: 14.7, y: 9.2))
            star.closeSubpath()
            return star
        }
        func rounded(_ rect: CGRect, _ radius: CGFloat) -> CGPath { CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil) }
        func polygon(_ corners: [(CGFloat, CGFloat)]) -> CGPath {
            let corners = corners.map { CGPoint(x: $0.0, y: $0.1) }
            let path = CGMutablePath()
            path.move(to: CGPoint(x: (corners[0].x + corners[corners.count - 1].x) / 2, y: (corners[0].y + corners[corners.count - 1].y) / 2))
            for (index, corner) in corners.enumerated() {
                path.addArc(tangent1End: corner, tangent2End: corners[(index + 1) % corners.count], radius: 3)
            }
            path.closeSubpath()
            return path
        }
        switch character.shape {
        case .round: return CGPath(ellipseIn: CGRect(x: 3.5, y: 3.5, width: 25, height: 25), transform: nil)
        case .squircle: return rounded(CGRect(x: 4, y: 4, width: 24, height: 24), 8)
        case .capsule: return rounded(CGRect(x: 6.5, y: 2.5, width: 19, height: 27), 9.5)
        case .pill: return rounded(CGRect(x: 2.5, y: 6.5, width: 27, height: 19), 9.5)
        case .triangle: return polygon([(16, 0.67), (30.48, 25.9), (1.52, 25.9)])
        case .hexagon: return polygon([(16, 3.04), (27.7, 9.76), (27.7, 22.24), (16, 28.96), (4.3, 22.24), (4.3, 9.76)])
        case .diamond: return polygon([(16, 2), (30, 16), (16, 30), (2, 16)])
        case .pentagon: return polygon([(16, 2.97), (29.04, 12.58), (24.13, 28), (7.87, 28), (2.96, 12.58)])
        case .drop:
            let drop = CGMutablePath()
            drop.move(to: CGPoint(x: 16, y: 2.4))
            drop.addCurve(to: CGPoint(x: 27.5, y: 19.2), control1: CGPoint(x: 19.6, y: 7.2), control2: CGPoint(x: 27.5, y: 12.8))
            drop.addArc(center: CGPoint(x: 16, y: 19.2), radius: 11.5, startAngle: 0, endAngle: .pi, clockwise: false)
            drop.addCurve(to: CGPoint(x: 16, y: 2.4), control1: CGPoint(x: 4.5, y: 12.8), control2: CGPoint(x: 12.4, y: 7.2))
            drop.closeSubpath()
            return drop
        case .egg:
            let egg = CGMutablePath()
            egg.move(to: CGPoint(x: 16, y: 3))
            egg.addCurve(to: CGPoint(x: 26.5, y: 17.5), control1: CGPoint(x: 21, y: 3), control2: CGPoint(x: 26.5, y: 10))
            egg.addArc(center: CGPoint(x: 16, y: 17.5), radius: 10.5, startAngle: 0, endAngle: .pi, clockwise: false)
            egg.addCurve(to: CGPoint(x: 16, y: 3), control1: CGPoint(x: 5.5, y: 10), control2: CGPoint(x: 11, y: 3))
            egg.closeSubpath()
            return egg
        case .dome:
            let dome = CGMutablePath()
            dome.move(to: CGPoint(x: 28, y: 20))
            dome.addArc(tangent1End: CGPoint(x: 28, y: 27), tangent2End: CGPoint(x: 4, y: 27), radius: 3)
            dome.addArc(tangent1End: CGPoint(x: 4, y: 27), tangent2End: CGPoint(x: 4, y: 20), radius: 3)
            dome.addLine(to: CGPoint(x: 4, y: 20))
            dome.addArc(center: CGPoint(x: 16, y: 20), radius: 12, startAngle: .pi, endAngle: 0, clockwise: false)
            dome.closeSubpath()
            return dome
        case .shield:
            let shield = CGMutablePath()
            shield.move(to: CGPoint(x: 16, y: 4.5))
            shield.addArc(tangent1End: CGPoint(x: 28, y: 4.5), tangent2End: CGPoint(x: 28, y: 14), radius: 2.5)
            shield.addLine(to: CGPoint(x: 28, y: 14))
            shield.addCurve(to: CGPoint(x: 16, y: 28.5), control1: CGPoint(x: 28, y: 21), control2: CGPoint(x: 23, y: 26))
            shield.addCurve(to: CGPoint(x: 4, y: 14), control1: CGPoint(x: 9, y: 26), control2: CGPoint(x: 4, y: 21))
            shield.addArc(tangent1End: CGPoint(x: 4, y: 4.5), tangent2End: CGPoint(x: 16, y: 4.5), radius: 2.5)
            shield.closeSubpath()
            return shield
        }
    }
}
#endif
