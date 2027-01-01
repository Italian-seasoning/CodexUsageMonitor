import AppKit
import Combine
import SwiftUI

extension AppPresenceMode {
    var label: String {
        switch self {
        case .menuBar: "Menu Bar"
        case .dock: "Dock"
        case .background: "Background"
        }
    }

    @MainActor
    static func apply(_ mode: AppPresenceMode) {
        NSApp.setActivationPolicy(mode == .dock ? .regular : .accessory)
    }
}

extension MenuBarDisplayMode {
    var label: String {
        switch self {
        case .icon: "Icon only"
        case .percentage: "Remaining percentage"
        case .meter: "Meter"
        case .reset: "Reset time"
        case .hidden: "Hidden"
        }
    }
}

@MainActor
final class MenuBarSnapshotModel: ObservableObject {
    @Published private(set) var snapshot = CodexUsageSnapshotStore.load() ?? .empty
    @Published private(set) var manualStatus: String?
    @Published private(set) var isRefreshing = false
    @Published private(set) var refreshRecord = BackgroundRefreshAgent.loadRecord()
    /// Claude Code and OpenCode snapshots, only for agents used in the last week.
    @Published private(set) var agents = MenuBarSnapshotModel.loadAgents()
    private var observation: AnyCancellable?

    init() {
        observation = NotificationCenter.default.publisher(for: .codexUsageSnapshotDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reload() }
    }

    var health: SnapshotHealth {
        SnapshotHealth(snapshot: snapshot, record: refreshRecord, isRefreshing: isRefreshing)
    }

    func reload() {
        snapshot = CodexUsageSnapshotStore.load() ?? snapshot
        refreshRecord = BackgroundRefreshAgent.loadRecord()
        agents = Self.loadAgents()
    }

    private static func loadAgents() -> [CodexUsageSnapshot] {
        UsageProvider.active().filter { $0 != .codex }.compactMap { CodexUsageSnapshotStore.load(provider: $0) }
    }

    func refresh() {
        guard !isRefreshing else { return }
        manualStatus = nil
        isRefreshing = true
        Task {
            let scans = [UsageProvider.claude, .opencode].map { provider in
                Task.detached(priority: .userInitiated) { AgentSnapshotRefresh.run(provider, force: true) }
            }
            let result = await RefreshCoordinator.shared.refresh(trigger: .manual)
            var changed = result.outcome == .updated
            for scan in scans {
                if await scan.value { changed = true }
            }
            reload()
            isRefreshing = false
            if result.outcome == .updated || result.outcome == .unchanged {
                manualStatus = changed ? "Updated" : "No changes"
                try? await Task.sleep(for: .seconds(4))
                manualStatus = nil
            }
        }
    }
}

private enum RunwayMark {
    static let image: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            let lines = NSBezierPath()
            lines.lineWidth = 1.8
            lines.lineCapStyle = .round
            lines.lineJoinStyle = .round
            lines.move(to: NSPoint(x: 1.5, y: 15.5))
            lines.line(to: NSPoint(x: 6.5, y: 2.5))
            lines.line(to: NSPoint(x: 11.5, y: 2.5))
            lines.line(to: NSPoint(x: 16.5, y: 15.5))
            lines.move(to: NSPoint(x: 9, y: 6))
            lines.line(to: NSPoint(x: 9, y: 7.5))
            lines.move(to: NSPoint(x: 9, y: 11.5))
            lines.line(to: NSPoint(x: 9, y: 15))
            NSColor.black.setStroke()
            lines.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }()
}

struct CodexMenuBarLabel: View {
    @ObservedObject var model: MenuBarSnapshotModel
    @EnvironmentObject private var settingsModel: CodexUsageSettingsModel

    var body: some View {
        let stale = model.health.kind != .freshComplete && model.health.kind != .freshPartial
        let lines = labelLines
        let mode = settingsModel.settings.menuBarDisplayMode
        Image(nsImage: Self.statusImage(lines: lines, fractions: labelFractions, mode: mode))
            .foregroundStyle(stale ? .secondary : .primary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Runway, Codex allowance")
            .accessibilityValue(lines.joined(separator: ", "))
    }

    static func statusImage(lines: [String], fractions: [Double?], mode: MenuBarDisplayMode) -> NSImage {
        if mode == .icon { return RunwayMark.image }
        let label = labelImage(lines: lines, fractions: fractions, mode: mode)
        let mark = RunwayMark.image
        let size = NSSize(width: label.size.width + 23, height: label.size.height)
        let image = NSImage(size: size, flipped: false) { _ in
            mark.draw(at: NSPoint(x: 0, y: (size.height - 18) / 2), from: .zero, operation: .sourceOver, fraction: 1)
            label.draw(at: NSPoint(x: 23, y: 0), from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        image.isTemplate = true
        return image
    }

    /// Draws the status item at the real menu bar height (taller on notched displays)
    /// and at a fixed width per mode, so neighbouring items do not shift as values change.
    private static func labelImage(lines: [String], fractions: [Double?], mode: MenuBarDisplayMode) -> NSImage {
        let barHeight = max(22, NSStatusBar.system.thickness)
        let singleLine = lines.count == 1
        let fontSize = singleLine ? (barHeight * 0.56).rounded() : (barHeight * 0.42).rounded()
        let font = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let lineHeight = singleLine ? barHeight : barHeight / 2
        let prefixes = lines.map { String($0.split(separator: " ").first ?? "") }

        if mode == .meter {
            let prefixWidth = ceil(("5H" as NSString).size(withAttributes: attributes).width)
            let meterWidth: CGFloat = singleLine ? 34 : 28
            let size = NSSize(width: prefixWidth + 4 + meterWidth, height: barHeight)
            let image = NSImage(size: size, flipped: true) { _ in
                for index in lines.indices {
                    let top = CGFloat(index) * lineHeight
                    let textHeight = (prefixes[index] as NSString).size(withAttributes: attributes).height
                    (prefixes[index] as NSString).draw(at: NSPoint(x: 0, y: top + (lineHeight - textHeight) / 2), withAttributes: attributes)
                    let thickness: CGFloat = singleLine ? 5 : 4
                    let track = NSRect(x: prefixWidth + 4, y: top + (lineHeight - thickness) / 2, width: meterWidth, height: thickness)
                    NSColor.white.withAlphaComponent(0.35).setFill()
                    NSBezierPath(roundedRect: track, xRadius: thickness / 2, yRadius: thickness / 2).fill()
                    if let fraction = fractions[index], fraction > 0 {
                        var fill = track
                        fill.size.width = max(thickness, track.width * CGFloat(min(1, max(0, fraction))))
                        NSColor.white.setFill()
                        NSBezierPath(roundedRect: fill, xRadius: thickness / 2, yRadius: thickness / 2).fill()
                    }
                }
                return true
            }
            image.isTemplate = true
            return image
        }

        // Reserve the widest value this mode can show so the item never changes width.
        let widest: String = switch mode {
        case .reset: "5H 12:59 PM"
        default: "5H 100%"
        }
        let width = ceil(max((widest as NSString).size(withAttributes: attributes).width,
                             lines.map { ($0 as NSString).size(withAttributes: attributes).width }.max() ?? 1))
        let image = NSImage(size: NSSize(width: width, height: barHeight), flipped: true) { _ in
            for (index, line) in lines.enumerated() {
                let textSize = (line as NSString).size(withAttributes: attributes)
                let top = CGFloat(index) * lineHeight + (lineHeight - textSize.height) / 2
                (line as NSString).draw(at: NSPoint(x: width - textSize.width, y: top), withAttributes: attributes)
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    private var labelFractions: [Double?] {
        let limits = model.snapshot.rateLimits
        var values = [limits?.weekly.map { $0.remainingPercent / 100 }]
        if limits?.showsFiveHour == true { values.insert(limits?.fiveHour.map { $0.remainingPercent / 100 }, at: 0) }
        return values
    }

    private var labelLines: [String] {
        let limits = model.snapshot.rateLimits
        let mode = settingsModel.settings.menuBarDisplayMode
        var lines = [Self.labelText(prefix: "W", window: limits?.weekly, mode: mode)]
        if limits?.showsFiveHour == true { lines.insert(Self.labelText(prefix: "5H", window: limits?.fiveHour, mode: mode), at: 0) }
        return lines
    }

    static func labelText(prefix: String, window: RateLimitWindow?, mode: MenuBarDisplayMode) -> String {
        guard let window else { return "\(prefix) —" }
        switch mode {
        case .percentage, .icon:
            return "\(prefix) \(Int(window.remainingPercent.rounded()))%"
        case .meter:
            let filled = min(5, max(0, Int(ceil(window.remainingPercent / 20))))
            return "\(prefix) " + String(repeating: "●", count: filled) + String(repeating: "○", count: 5 - filled)
        case .reset:
            return "\(prefix) \(window.resetsAt.formatted(date: .omitted, time: .shortened))"
        case .hidden:
            return ""
        }
    }
}

struct CodexMenuBarView: View {
    @ObservedObject var model: MenuBarSnapshotModel
    @EnvironmentObject private var settingsModel: CodexUsageSettingsModel

    @State private var selected = UsageProvider.codex

    private var agents: [CodexUsageSnapshot] {
        [model.snapshot] + (settingsModel.settings.tracksClaude ? model.agents : [])
    }

    private var accent: Color { settingsModel.settings.appTheme.accent }

    var body: some View {
        let theme = settingsModel.settings.appTheme
        let snapshot = agents.first { $0.provider == selected } ?? model.snapshot
        let activity = snapshot.sessionActivity.first { $0.status() == "Working" } ?? snapshot.sessionActivity.first
        let health = SnapshotHealth(snapshot: snapshot, record: selected == .codex ? model.refreshRecord : nil,
                                    isRefreshing: model.isRefreshing)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(nsImage: RunwayMark.image).foregroundStyle(accent)
                Text("Runway").font(.headline)
                Spacer()
                Circle().fill(health.color).frame(width: 6, height: 6)
                Text(model.manualStatus ?? health.title).font(.caption).foregroundStyle(.secondary)
                    .help(health.detail)
            }
            if agents.count > 1 {
                Picker("Agent", selection: $selected) {
                    ForEach(agents, id: \.provider) { item in
                        Text(item.provider == .claude ? "Claude" : item.provider.displayName).tag(item.provider)
                    }
                }
                .labelsHidden().pickerStyle(.segmented)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("Tokens today").font(.caption).foregroundStyle(.secondary)
                HStack(alignment: .firstTextBaseline) {
                    Text(snapshot.today.total.compactTokenString)
                        .font(.system(size: 27, weight: .semibold, design: .rounded)).monospacedDigit()
                    Spacer()
                    Text(activity?.status() ?? "Last recorded").font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Text("\((activity?.usage ?? snapshot.currentSession).total.compactTokenString) in session")
                        .fixedSize()
                    Spacer()
                    Text(ModelPricingCatalog.displayName(for: activity?.model ?? snapshot.currentModel))
                        .lineLimit(1).truncationMode(.middle)
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .padding(12)
            .background(accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
            if let limits = snapshot.rateLimits, limits.showsFiveHour || limits.weekly != nil {
                if limits.showsFiveHour {
                    CompactLimitRow(title: "5-hour", window: limits.fiveHour, accent: accent)
                }
                if let weekly = limits.weekly {
                    CompactLimitRow(title: "Weekly", window: weekly, accent: accent)
                }
            } else {
                Text("No allowance readings yet").font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            HStack(spacing: 10) {
                Button { NotificationCenter.default.post(name: .showCodexUsageCompactPreview, object: nil) } label: {
                    Label("Open Runway", systemImage: "arrow.up.forward.app")
                }.foregroundStyle(accent)
                Spacer()
                Button { model.refresh() } label: {
                    Group {
                        if model.isRefreshing { ProgressView().controlSize(.small) }
                        else { Image(systemName: "arrow.clockwise") }
                    }
                    .frame(width: 26, height: 26).contentShape(Rectangle())
                }
                .disabled(model.isRefreshing).help("Refresh now").accessibilityLabel("Refresh now")
                Menu {
                    Picker("Menu label", selection: $settingsModel.settings.menuBarDisplayMode) {
                        ForEach(MenuBarDisplayMode.allCases) { Text($0.label).tag($0) }
                    }
                    Divider()
                    Button("Open workspace") {
                        NotificationCenter.default.post(name: .showCodexUsageCompactPreview, object: nil)
                    }
                    CheckForUpdatesCommand()
                    Button("Quit Runway") { NSApp.terminate(nil) }
                } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).fixedSize()
            }.buttonStyle(.plain)
        }
        .padding(14)
        .frame(width: 310)
        .background {
            ZStack {
                WindowBackdrop(light: theme == .runway)
                theme.windowTint
            }
        }
        .preferredColorScheme(theme.colorScheme)
        .environment(\.colorScheme, theme.colorScheme)
        .tint(accent)
        .onAppear { model.reload() }
        .onChange(of: agents.map(\.provider), initial: true) { _, available in
            if !available.contains(selected) { selected = .codex }
        }
    }
}
