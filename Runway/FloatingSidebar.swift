import AppKit
import SwiftUI

enum WorkspaceGlass: String, CaseIterable, Identifiable {
    case clear = "Clear"
    case frosted = "Frosted"
    var id: Self { self }
    static let key = "Runway.workspaceGlass"
}

enum WorkspaceLayout {
    static let minimum = CGSize(width: 448, height: 460)
    static let initial = CGSize(width: 556, height: 580)
    static let inset: CGFloat = 8
    static let edge: CGFloat = 80
    static let toolbar: CGFloat = 44
    static let railWidth: CGFloat = 58
    static let row: CGFloat = 42
    static let gap: CGFloat = 12
    static var railHeight: CGFloat { CGFloat(AppSection.allCases.count) * row + 28 }

    static func rail(in size: CGSize) -> CGRect {
        CGRect(x: edge - gap - railWidth, y: (size.height - railHeight) / 2,
               width: railWidth, height: railHeight)
    }

    static func section(at point: CGPoint, height: CGFloat) -> AppSection? {
        let frame = rail(in: CGSize(width: 0, height: height))
        guard frame.contains(point) else { return nil }
        var y = frame.minY + 8
        for item in AppSection.allCases {
            if item == .widgets { y += 12 }
            if point.y >= y && point.y < y + row { return item }
            y += row
        }
        return nil
    }

    static func page(in rect: CGRect) -> CGRect {
        CGRect(x: rect.minX + edge, y: rect.minY + inset,
               width: rect.width - edge - inset, height: rect.height - 2 * inset)
    }
}

/// The left edge rolls into a bead. As its neck narrows to a point, the bead
/// can detach and grow vertically. None of this geometry participates in page layout.
struct WorkspaceOutline: Shape {
    var progress: CGFloat
    var anchor: CGFloat

    static let detachment: CGFloat = 0.50
    static let pullLimit: CGFloat = 0.40

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(progress, anchor) }
        set { progress = newValue.first; anchor = newValue.second }
    }

    static func smooth(_ value: CGFloat, from start: CGFloat, to end: CGFloat) -> CGFloat {
        let t = min(1, max(0, (value - start) / (end - start)))
        return t * t * (3 - 2 * t)
    }

    func drop(in rect: CGRect) -> CGRect {
        let p = min(1, max(0, progress))
        let target = WorkspaceLayout.rail(in: rect.size)
        let diameter = target.width * min(1, p / Self.detachment)
        let gap = WorkspaceLayout.gap * Self.smooth(p, from: 0.22, to: 0.82)
        let height = diameter + (target.height - target.width) * Self.smooth(p, from: Self.detachment, to: 1)
        let start = min(max(anchor, 84), rect.height - 84)
        let center = start + (rect.height / 2 - start) * Self.smooth(p, from: 0.22, to: 0.84)
        return CGRect(x: rect.minX + WorkspaceLayout.edge - gap - diameter,
                      y: rect.minY + center - height / 2, width: diameter, height: height)
    }

    func path(in rect: CGRect) -> Path {
        let main = WorkspaceLayout.page(in: rect)
        guard main.width > 0, main.height > 0 else { return Path() }
        let r: CGFloat = min(26, main.height / 2, main.width / 2)
        let edge = main.minX
        let droplet = drop(in: rect)
        let joined = progress > 0 && progress < Self.detachment
        var path = Path()
        path.move(to: CGPoint(x: edge, y: main.minY + r))
        path.addArc(tangent1End: CGPoint(x: edge, y: main.minY),
                    tangent2End: CGPoint(x: main.maxX, y: main.minY), radius: r)
        path.addArc(tangent1End: CGPoint(x: main.maxX, y: main.minY),
                    tangent2End: CGPoint(x: main.maxX, y: main.maxY), radius: r)
        path.addArc(tangent1End: CGPoint(x: main.maxX, y: main.maxY),
                    tangent2End: CGPoint(x: edge, y: main.maxY), radius: r)
        path.addArc(tangent1End: CGPoint(x: edge, y: main.maxY),
                    tangent2End: CGPoint(x: edge, y: main.minY), radius: r)
        if joined {
            let radius = droplet.width / 2
            let center = CGPoint(x: droplet.midX, y: droplet.midY)
            let angle = CGFloat.pi / 2 * (1 - Self.smooth(progress, from: 0.14, to: Self.detachment))
            let x = center.x + radius * cos(angle)
            let y = radius * sin(angle)
            let reach = min(radius * 0.90, y / max(0.01, cos(angle)))
            let span = 50 * sin(angle)
            path.addLine(to: CGPoint(x: edge, y: center.y + span))
            path.addCurve(to: CGPoint(x: x, y: center.y + y),
                          control1: CGPoint(x: edge, y: center.y + span * 0.52),
                          control2: CGPoint(x: x + reach * sin(angle), y: center.y + y - reach * cos(angle)))
            path.addArc(center: center, radius: radius, startAngle: .radians(angle),
                        endAngle: .radians(2 * .pi - angle), clockwise: false)
            path.addCurve(to: CGPoint(x: edge, y: center.y - span),
                          control1: CGPoint(x: x + reach * sin(angle), y: center.y - y + reach * cos(angle)),
                          control2: CGPoint(x: edge, y: center.y - span * 0.52))
        }
        path.closeSubpath()
        if progress >= Self.detachment {
            let corner = droplet.width / 2 - 5 * Self.smooth(progress, from: Self.detachment, to: 1)
            path.addRoundedRect(in: droplet, cornerSize: CGSize(width: corner, height: corner), style: .circular)
        }
        return path
    }
}

/// Only the vector mask changes on a pull. Keep a single behind-window material
/// alive and avoid creating a window-sized bitmap on every pointer event.
private struct WorkspaceMaterial: NSViewRepresentable {
    let outline: WorkspaceOutline
    let light: Bool

    func makeNSView(context: Context) -> Backdrop {
        let view = Backdrop()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.wantsLayer = true
        view.layer?.mask = view.clip
        return view
    }

    func updateNSView(_ view: Backdrop, context: Context) {
        let appearance: NSAppearance.Name = light ? .aqua : .darkAqua
        if view.appearance?.name != appearance { view.appearance = NSAppearance(named: appearance) }
        view.outline = outline
        view.updateMask()
    }

    final class Backdrop: NSVisualEffectView {
        let clip = CAShapeLayer()
        var outline = WorkspaceOutline(progress: 0, anchor: 0)
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            updateMask()
        }

        func updateMask() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            clip.frame = bounds
            clip.path = outline.path(in: bounds).cgPath
            CATransaction.commit()
        }
    }
}

private struct LiquidSurface: View, Animatable {
    var progress: CGFloat
    var anchor: CGFloat
    let theme: AppTheme
    let finish: WorkspaceGlass
    let lightSource: CursorLight?
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        let outline = WorkspaceOutline(progress: progress, anchor: anchor)
        let light = theme == .runway
        let highContrast = contrast == .increased
        let frosted = finish == .frosted || highContrast
        ZStack {
            if opaque {
                outline.fill(Color(nsColor: .windowBackgroundColor))
                outline.fill(theme.windowTint)
            } else {
                WorkspaceMaterial(outline: outline, light: light)
                // A denser tint under the data protects small labels on bright
                // desktops. Keep the detached glass lighter than the reading area.
                outline.fill(theme.windowTint.opacity(frosted ? 1 : light ? 0.76 : 0.82))
                outline.fill(LinearGradient(
                    colors: [.white.opacity(light ? 0.22 : 0.075), .clear, .black.opacity(light ? 0.016 : 0.06)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                ))
                if #available(macOS 26, *) {
                    // Keep refraction at the perimeter and on the navigation
                    // surface. Text and graphs sit on the quieter material.
                    Color.clear.glassEffect(frosted ? .regular : .clear, in: outline)
                        .mask {
                            ZStack(alignment: .leading) {
                                outline.stroke(.white, lineWidth: 12)
                                Rectangle().frame(width: WorkspaceLayout.edge)
                                LinearGradient(colors: [.white.opacity(0.85), .clear],
                                               startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.18))
                            }
                        }
                }
                // A narrow highlight follows the neck of the drop through
                // detachment, including on systems without Liquid Glass.
                outline.stroke(
                    LinearGradient(stops: [
                        .init(color: .white.opacity(0.30), location: 0),
                        .init(color: .clear, location: 0.42),
                        .init(color: .white.opacity(0.10), location: 1)
                    ], startPoint: .top, endPoint: .bottom),
                    lineWidth: 3
                )
                .clipShape(outline)
                outline.stroke(
                    LinearGradient(colors: [.white.opacity(0.68), .white.opacity(0.09), .white.opacity(0.32)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: 1
                )
            }
            if theme == .christmas && !highContrast {
                outline.fill(LinearGradient(
                    colors: [WidgetTheme.holly.opacity(0.20), .clear, theme.accent.opacity(0.08)],
                    startPoint: .topTrailing, endPoint: .bottomLeading
                ))
            }
            outline.stroke(Color.primary.opacity(highContrast ? 0.55 : light ? 0.15 : 0.07), lineWidth: 0.8)
            if let lightSource {
                CursorGlow(light: lightSource, outline: outline, accent: theme.chartAccent)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Keep actual buttons in a fixed column, reveal them only inside the growing
/// material, and let them settle into their final positions after separation.
private struct RailReveal: ViewModifier, Animatable {
    var progress: CGFloat
    let anchor: CGFloat
    let size: CGSize

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let target = WorkspaceLayout.rail(in: size)
        let drop = WorkspaceOutline(progress: progress, anchor: anchor).drop(in: CGRect(origin: .zero, size: size))
        let visibility = WorkspaceOutline.smooth(progress, from: 0.61, to: 0.93)
        content
            .opacity(visibility)
            .offset(x: (1 - visibility) * 5)
            .mask {
                RoundedRectangle(cornerRadius: 24)
                    .frame(width: drop.width, height: drop.height)
                    .offset(x: drop.midX - target.midX, y: drop.midY - target.midY)
            }
    }
}

/// A gesture has one owner until it finishes. In particular a vertical scroll
/// cannot turn into a sidebar swipe when its direction changes halfway through.
struct SidebarGesture {
    enum Action: Equatable {
        case pull(CGFloat, y: CGFloat)
        case reveal(y: CGFloat)
        case highlight(AppSection?)
        case cancel
        case dismiss
    }

    static let pointerTravel: CGFloat = 24
    static let swipeTravel: CGFloat = 48
    static let hoverDelay = Duration.milliseconds(220)
    private var last: CGPoint?
    private var anchor: CGFloat?
    private var swipeDistance: CGFloat?
    private var snapped = false
    private var enteredRail = false
    private var hovered: AppSection?
    var pulling: Bool { anchor != nil || swipeDistance != nil }

    mutating func reset(open: Bool) {
        let crossedEdge = snapped
        self = Self()
        enteredRail = open && crossedEdge
    }

    mutating func pointer(_ point: CGPoint, height: CGFloat, open: Bool) -> Action? {
        let previous = last
        last = point
        guard swipeDistance == nil else { return nil }
        let edge = WorkspaceLayout.edge
        if open {
            if point.x <= edge + 8 { enteredRail = true }
            if enteredRail && point.x > edge + 38 { return .dismiss }
            let next = WorkspaceLayout.section(at: point, height: height)
            guard next != hovered else { return nil }
            hovered = next
            return .highlight(next)
        }
        guard !snapped else { return nil }
        if point.x > edge + 10 || point.y < 32 || point.y > height - 32 {
            return retract()
        }
        if anchor == nil {
            guard let previous, previous.x >= edge - 1, point.x < edge, previous.x > point.x else { return nil }
            anchor = point.y
        }
        guard let anchor, abs(point.y - anchor) < 64, point.x < edge else { return retract() }
        return advance((edge - point.x) / Self.pointerTravel, y: anchor)
    }

    mutating func beginSwipe(at point: CGPoint, height: CGFloat, open: Bool) {
        guard !open, !snapped, abs(point.x - WorkspaceLayout.edge) <= 18,
              point.y >= 32, point.y <= height - 32 else { return }
        anchor = point.y
        swipeDistance = 0
    }

    mutating func swipe(outward: CGFloat, vertical: CGFloat) -> Action? {
        guard let distance = swipeDistance, let anchor, !snapped else { return nil }
        if distance == 0 && abs(vertical) + abs(outward) > 0 && outward <= abs(vertical) {
            self.anchor = nil
            swipeDistance = nil
            return .cancel
        }
        guard outward != 0 || distance > 0 else { return nil }
        let next = max(0, distance + outward)
        swipeDistance = next
        return advance(next / Self.swipeTravel, y: anchor)
    }

    mutating func endSwipe() -> Action? {
        guard swipeDistance != nil else { return nil }
        swipeDistance = nil
        return retract()
    }

    private mutating func advance(_ fraction: CGFloat, y: CGFloat) -> Action {
        if fraction >= 1 {
            snapped = true
            anchor = nil
            return .reveal(y: y)
        }
        return .pull(max(0, fraction) * WorkspaceOutline.pullLimit, y: y)
    }

    private mutating func retract() -> Action? {
        guard anchor != nil else { return nil }
        anchor = nil
        return .cancel
    }
}

/// A single trackpad contact can advance one page. Lock vertical intent
/// early so sideways drift near the end of a scroll cannot switch agents.
struct AgentSwipe {
    private var distance = CGPoint.zero
    private var active = false

    mutating func begin() {
        distance = .zero
        active = true
    }

    mutating func advance(x: CGFloat, y: CGFloat) -> Int? {
        guard active else { return nil }
        distance.x += x
        distance.y += abs(y)
        let travel = abs(distance.x)
        if distance.y >= 6 && travel < 1.5 * distance.y {
            active = false
        } else if travel >= 52 {
            active = false
            return distance.x < 0 ? 1 : -1
        }
        return nil
    }
}

private struct SidebarSensor: NSViewRepresentable {
    let open: Bool
    let light: CursorLight?
    let pageAgent: ((Int) -> Void)?
    let handle: (SidebarGesture.Action) -> Void

    func makeNSView(context: Context) -> Sensor { Sensor() }
    func updateNSView(_ view: Sensor, context: Context) {
        if view.actions?.open != open { view.reset(open: open) }
        view.actions = self
    }
    static func dismantleNSView(_ view: Sensor, coordinator: ()) { view.stop() }

    final class Sensor: NSView {
        var actions: SidebarSensor?
        private var gesture = SidebarGesture()
        private var paging = AgentSwipe()
        private var tracking: NSTrackingArea?
        private var monitor: Any?
        private var exitTask: Task<Void, Never>?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .mouseEnteredAndExited,
                                                            .mouseMoved, .inVisibleRect], owner: self)
            addTrackingArea(area)
            tracking = area
        }

        override func mouseEntered(with event: NSEvent) {
            exitTask?.cancel()
            mouseMoved(with: event)
        }

        override func mouseMoved(with event: NSEvent) {
            guard let actions else { return }
            let location = convert(event.locationInWindow, from: nil)
            actions.light?.follow(location, open: actions.open)
            if let action = gesture.pointer(location, height: bounds.height, open: actions.open) {
                actions.handle(action)
            }
        }

        override func mouseExited(with event: NSEvent) {
            actions?.light?.follow(nil, open: false)
            reset()
            guard actions?.open == true else { actions?.handle(.cancel); return }
            actions?.handle(.highlight(nil))
            exitTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(230)) } catch { return }
                self?.actions?.handle(.dismiss)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(lostFocus),
                name: NSWindow.didResignKeyNotification, object: window)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown, .keyDown]) { [weak self] event in
                self?.handle(event) == true ? nil : event
            }
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let window, event.window === window, let actions else { return false }
            if event.type == .keyDown {
                guard event.keyCode == 53, actions.open || gesture.pulling else { return false }
                reset()
                actions.handle(.dismiss)
                return true
            }
            let point = convert(event.locationInWindow, from: nil)
            if event.type == .leftMouseDown {
                if actions.open && !WorkspaceLayout.rail(in: bounds.size).contains(point)
                    && point.y > WorkspaceLayout.toolbar + WorkspaceLayout.inset { actions.handle(.dismiss) }
                return false
            }
            guard event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty else { return false }
            if event.phase.contains(.began) {
                paging = AgentSwipe()
                gesture.beginSwipe(at: point, height: bounds.height, open: actions.open)
                if actions.pageAgent != nil, !actions.open, !gesture.pulling,
                   point.x > WorkspaceLayout.edge + 18, point.y > WorkspaceLayout.toolbar + WorkspaceLayout.inset,
                   bounds.contains(point), event.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty {
                    paging.begin()
                }
            }
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                paging = AgentSwipe()
                guard let action = gesture.endSwipe() else { return false }
                actions.handle(action)
                return true
            }
            let outward = event.isDirectionInvertedFromDevice ? -event.scrollingDeltaX : event.scrollingDeltaX
            if let pageAgent = actions.pageAgent,
               let step = paging.advance(x: -outward, y: event.scrollingDeltaY) {
                pageAgent(step)
                return true
            }
            guard let action = gesture.swipe(outward: outward, vertical: event.scrollingDeltaY) else { return false }
            actions.handle(action)
            return action != .cancel
        }

        @objc private func lostFocus() {
            actions?.light?.follow(nil, open: false)
            reset()
            actions?.handle(.dismiss)
        }

        func reset(open: Bool = false) {
            exitTask?.cancel()
            exitTask = nil
            paging = AgentSwipe()
            gesture.reset(open: open)
        }

        func stop() {
            reset()
            NotificationCenter.default.removeObserver(self)
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

struct FloatingWorkspace<Content: View>: View {
    let theme: AppTheme
    let selection: AppSection
    @AppStorage(WorkspaceGlass.key) private var finish = WorkspaceGlass.clear
    @AppStorage(CursorLight.preference) private var showsGlow = true
    @Binding var open: Bool
    let select: (AppSection) -> Void
    let pageAgent: ((Int) -> Void)?
    @ViewBuilder var content: Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var light = CursorLight()
    @State private var pull: CGFloat = 0
    @State private var anchor: CGFloat?
    @State private var hovered: AppSection?
    @Namespace private var marker

    private var glowEnabled: Bool {
        showsGlow && !reduceMotion && !reduceTransparency && contrast != .increased
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let rail = WorkspaceLayout.rail(in: size)
            let center = anchor ?? size.height / 2
            let phase: CGFloat = open ? 1 : (reduceMotion ? 0 : pull)
            let motion: Animation? = reduceMotion ? nil : .spring(duration: 0.40, bounce: 0.08)
            ZStack(alignment: .topLeading) {
                LiquidSurface(progress: phase, anchor: center, theme: theme, finish: finish,
                              lightSource: glowEnabled ? light : nil)
                    .animation(motion, value: open)
                content
                    .padding(.leading, WorkspaceLayout.edge)
                    .padding(.trailing, WorkspaceLayout.inset)
                    .padding(.vertical, WorkspaceLayout.inset)
                Capsule()
                    .fill(Color.primary.opacity(0.25))
                    .frame(width: 3, height: 28)
                    .position(x: WorkspaceLayout.edge + 6, y: size.height / 2)
                    .opacity(open ? 0 : max(0, 1 - pull * 6))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: open)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                navigation
                    .frame(width: rail.width, height: rail.height)
                    .modifier(RailReveal(progress: phase, anchor: center, size: size))
                    .animation(motion, value: open)
                    .position(x: rail.midX, y: rail.midY)
                    .allowsHitTesting(open)
                    .accessibilityHidden(!open)
                SidebarSensor(open: open, light: glowEnabled ? light : nil, pageAgent: pageAgent, handle: handle)
                    .frame(width: size.width, height: size.height)
                    .accessibilityHidden(true)
            }
        }
        .onChange(of: open) {
            pull = 0
            if !open { hovered = nil }
        }
        .onChange(of: glowEnabled) { light.follow(nil, open: false) }
        .background {
            if open || pull > 0 {
                Button("Dismiss navigation") { handle(.dismiss) }
                    .keyboardShortcut(.escape, modifiers: [])
                    .hidden().accessibilityHidden(true)
            }
        }
    }

    private func handle(_ action: SidebarGesture.Action) {
        switch action {
        case let .pull(value, y):
            guard !open, !reduceMotion else { return }
            anchor = y
            pull = value
        case let .reveal(y):
            guard !open else { return }
            anchor = y
            open = true
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        case let .highlight(item):
            if open { hovered = item }
        case .cancel, .dismiss:
            if pull > 0 {
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.18)) { pull = 0 }
            }
            if action == .dismiss { open = false }
        }
    }

    private var navigation: some View {
        VStack(spacing: 0) {
            ForEach(Array(AppSection.allCases.enumerated()), id: \.element) { index, item in
                if item == .widgets {
                    Divider().padding(.horizontal, 13).frame(height: 12)
                }
                Button {
                    select(item)
                    open = false
                } label: {
                    Image(systemName: item.symbol)
                        .font(.system(size: 17, weight: selection == item ? .semibold : .medium))
                        .foregroundStyle(selection == item ? theme.chartAccent : Color.primary.opacity(hovered == item ? 1 : 0.75))
                        .frame(width: 38, height: 38)
                        .background {
                            if selection == item {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(theme.chartAccent.opacity(0.18))
                                    .overlay(alignment: .leading) {
                                        Capsule().fill(theme.chartAccent).frame(width: 3, height: 14)
                                    }
                                    .matchedGeometryEffect(id: "section", in: marker)
                            } else if hovered == item {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.primary.opacity(0.08))
                            }
                        }
                        .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: selection)
                        .frame(width: WorkspaceLayout.railWidth, height: WorkspaceLayout.row)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(KeyEquivalent(Character(String(index))), modifiers: .command)
                .help("\(item.title) · ⌘\(index)")
                .accessibilityLabel(item.title)
                .accessibilityIdentifier("navigation.\(item.rawValue)")
                .accessibilityAddTraits(selection == item ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Navigation")
        .task(id: hovered) {
            guard let hovered, hovered != selection, open else { return }
            do { try await Task.sleep(for: SidebarGesture.hoverDelay) } catch { return }
            if open && self.hovered == hovered { select(hovered) }
        }
    }
}

/// A borderless window leaves actual desktop space for the floating controls.
struct WorkspaceWindowButtons: NSViewRepresentable {
    func makeNSView(context: Context) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 6
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            if let button = NSWindow.standardWindowButton(type, for: [.titled, .closable, .resizable, .miniaturizable]) {
                button.target = context.coordinator
                button.action = #selector(Coordinator.press(_:))
                button.tag = Int(type.rawValue)
                stack.addArrangedSubview(button)
            }
        }
        return stack
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func updateNSView(_ view: NSStackView, context: Context) {}

    @MainActor final class Coordinator: NSObject {
        @objc func press(_ sender: NSButton) {
            switch NSWindow.ButtonType(rawValue: UInt(sender.tag)) {
            case .closeButton: sender.window?.close()
            case .miniaturizeButton: sender.window?.miniaturize(nil)
            case .zoomButton: sender.window?.zoom(nil)
            default: break
            }
        }
    }
}

struct WorkspaceDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> DragArea { DragArea() }
    func updateNSView(_ view: DragArea, context: Context) {}
    final class DragArea: NSView {
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { window?.zoom(nil) } else { window?.performDrag(with: event) }
        }
    }
}
