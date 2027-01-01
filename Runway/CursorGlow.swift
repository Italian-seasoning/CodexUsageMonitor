import SwiftUI

/// Only the rim observes this location. Moving over data never invalidates a
/// chart, and the glow uses the same tracking area as the pull gesture.
@Observable
final class CursorLight {
    static let preference = "Runway.cursorGlow"
    private(set) var position = CGPoint.zero
    private(set) var strength = 0.0

    func follow(_ point: CGPoint?, open: Bool) {
        let edge = WorkspaceLayout.edge
        guard let point, point.x >= 0, point.x < edge + 56 else {
            if strength != 0 { strength = 0 }
            return
        }
        // Lead the pointer to the left edge, then follow the drop as it detaches.
        let x = open ? point.x : min(point.x, edge)
        position = CGPoint(x: x, y: point.y)
        strength = 1 - WorkspaceOutline.smooth(point.x, from: edge + 4, to: edge + 56)
    }
}

struct CursorGlow: View {
    let light: CursorLight
    let outline: WorkspaceOutline
    let accent: Color

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let center = UnitPoint(x: light.position.x / max(1, size.width),
                                   y: light.position.y / max(1, size.height))
            let halo = RadialGradient(colors: [accent.opacity(0.29), accent.opacity(0.09), .clear],
                                      center: center, startRadius: 0, endRadius: 68)
            let rim = RadialGradient(colors: [.white, accent, accent.opacity(0.48), .clear],
                                     center: center, startRadius: 0, endRadius: 94)
            ZStack {
                outline.fill(halo)
                    .mask(alignment: .leading) {
                        LinearGradient(stops: [.init(color: .white, location: 0.80), .init(color: .clear, location: 1)],
                                       startPoint: .leading, endPoint: .trailing)
                            .frame(width: WorkspaceLayout.edge + 16)
                    }
                outline.stroke(rim, lineWidth: 1.7)
            }
            .opacity(light.strength)
            .animation(.easeOut(duration: 0.16), value: light.strength == 0)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
