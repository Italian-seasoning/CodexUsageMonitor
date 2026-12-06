import SwiftUI
import Combine
import AppKit
import Charts

extension Notification.Name {
    static let showCodexUsageCompactPreview = Notification.Name("showCodexUsageCompactPreview")
}

enum SnapshotDisplay {
    static func load(provider: UsageProvider = .codex) -> CodexUsageSnapshot? {
        if provider != .codex { return CodexUsageSnapshotStore.load(provider: provider) }
        guard let snapshot = CodexUsageSnapshotStore.load() else { return nil }
        guard OnboardingStateStore.hasCurrentCodexDataAccess() else { return snapshot }
        return CodexSessionNames.applying(to: snapshot, from: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/session_index.jsonl"))
    }
}

/// Navigation pulls out of the window's glass edge into the transparent gutter.
struct ContentView: View {
    @EnvironmentObject private var settingsModel: CodexUsageSettingsModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage("Runway.provider") private var provider = UsageProvider.codex
    @State private var snapshot = SnapshotDisplay.load(provider: UserDefaults.standard.string(forKey: "Runway.provider")
        .flatMap(UsageProvider.init(rawValue:)) ?? .codex) ?? .empty
    @State private var section = AppSection.analysis
    @State private var selectedSessionID: String?
    @State private var railOpen = false
    @State private var stretch: CGFloat = 0
    @State private var edgeAnchor: CGFloat = 250
    @Namespace private var glassNamespace
    @State private var hoveredSection: AppSection?
    @State private var analysisSelection = AnalysisSelection(period: .sevenDays)
    @State private var showsSessionHistory = false
    @State private var presentsDataHealth = false
    @State private var isRefreshing = false
    @State private var refreshRecord = BackgroundRefreshAgent.loadRecord()
    @State private var showsRefreshFailure = false
    @State private var refreshFailureMessage = ""

    private var activity: CodexSessionActivity? {
        snapshot.sessionActivity.first { $0.id == selectedSessionID }
            ?? snapshot.sessionActivity.first { $0.status() == "Working" }
            ?? snapshot.sessionActivity.first
    }

    private var motion: Animation? { reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.82) }

    var body: some View {
        workspace
        .preferredColorScheme(settingsModel.settings.appTheme.colorScheme)
        .environment(\.colorScheme, settingsModel.settings.appTheme.colorScheme)
        .onChange(of: settingsModel.settings.appTheme, initial: true) { _, theme in
            NSApp.windows.first { $0.identifier?.rawValue == "Runway.MainWindow" }?
                .appearance = NSAppearance(named: theme == .runway ? .aqua : .darkAqua)
        }
        .foregroundStyle(.primary)
        .font(.system(size: AppTypeScale.body))
        .controlSize(.small)
        .tint(settingsModel.settings.appTheme.accent)
        .frame(minWidth: 448, idealWidth: 480, minHeight: 460, idealHeight: 500)
        .background {
            Button("Show navigation") { revealRail() }
                .keyboardShortcut("n", modifiers: [.command, .option])
                .hidden().accessibilityHidden(true)
            ForEach(Array(AppSection.allCases.enumerated()), id: \.element) { index, item in
                Button(item.title) { select(item) }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: [.command])
                    .hidden().accessibilityHidden(true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .codexUsageSnapshotDidChange)) { _ in reload() }
        .onExitCommand(perform: dismissRail)
        .alert("Refresh failed", isPresented: $showsRefreshFailure) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(refreshFailureMessage)
        }
    }

    private var workspace: some View {
        GeometryReader { geometry in
            let shape = WorkspaceGlassShape(pull: reduceMotion ? 0 : stretch, anchor: edgeAnchor)
            ZStack(alignment: .topLeading) {
                workspaceSurface(shape)
                    .allowsHitTesting(false)
                VStack(spacing: 0) {
                    windowControls
                    Group {
                        switch section {
                        case .analysis: activityPage
                        case .history: AnalysisView(snapshot: snapshot, health: health, selection: $analysisSelection, section: .history)
                        case .sessions: sessionsPage
                        case .models: ModelsView(snapshot: snapshot, health: health)
                        case .widgets: WidgetsView(snapshot: snapshot)
                        case .settings: SettingsView()
                        }
                    }
                    .id(section)
                    .transition(.opacity)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(.leading, 76)
                .padding(.trailing, AppSpacing.sm)
                .padding(.vertical, AppSpacing.sm)
                .workspaceGlass(shape: shape, namespace: glassNamespace, opaque: reduceTransparency)

                if !railOpen {
                    // Grab handle on the edge; the drop takes over once a pull starts.
                    Capsule()
                        .fill(Color.primary.opacity(0.28))
                        .frame(width: 3, height: 30)
                        .position(x: 82, y: edgeAnchor)
                        .opacity(max(0, 1 - Double(stretch) * 3))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                railDrop(height: geometry.size.height)
                mouseTracking(height: geometry.size.height)
            }
            .coordinateSpace(name: "workspace")
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: section)
        }
    }

    @ViewBuilder private func workspaceSurface(_ shape: WorkspaceGlassShape) -> some View {
        if reduceTransparency {
            shape.fill(Color(nsColor: .windowBackgroundColor))
        } else {
            WorkspaceBackdrop(pull: shape.pull, anchor: shape.anchor, light: settingsModel.settings.appTheme == .runway)
            if settingsModel.settings.appTheme == .runway {
                shape.fill(settingsModel.settings.appTheme.windowTint)
            }
        }
    }

    private var windowControls: some View {
        HStack(spacing: AppSpacing.xs) {
            Button { NSApp.keyWindow?.close() } label: {
                Circle().fill(Color.red.opacity(0.8)).frame(width: 11, height: 11)
                    .frame(width: 20, height: 20).contentShape(Rectangle())
            }
                .accessibilityLabel("Close window")
                .help("Close window")
            Button { NSApp.keyWindow?.miniaturize(nil) } label: {
                Circle().fill(Color.yellow.opacity(0.9)).frame(width: 11, height: 11)
                    .frame(width: 20, height: 20).contentShape(Rectangle())
            }
                .accessibilityLabel("Minimize window")
                .help("Minimize window")
            Button { NSApp.keyWindow?.zoom(nil) } label: {
                Circle().fill(Color.green.opacity(0.8)).frame(width: 11, height: 11)
                    .frame(width: 20, height: 20).contentShape(Rectangle())
            }
                .accessibilityLabel("Zoom window")
                .help("Zoom window")
            if #available(macOS 15.0, *) {
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(height: 20)
                    .contentShape(Rectangle())
                    .gesture(WindowDragGesture())
                    .accessibilityHidden(true)
            } else {
                Spacer()
            }
            providerPicker.buttonStyle(.automatic)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, AppSpacing.lg).padding(.top, AppSpacing.md).padding(.bottom, AppSpacing.xxs)
    }

    private func mouseTracking(height: CGFloat) -> some View {
        GlassEdgeCapture(
            railOpen: railOpen,
            onHover: { point in
                if let point, WorkspaceNavigationGeometry.isEdge(point, height: height) {
                    withAnimation(motion) {
                        edgeAnchor = min(max(point.y, 98), height - 98)
                    }
                }
                // Moving back into the content closes the peek, like letting go of the edge.
                if railOpen, let point, point.x > WorkspaceNavigationGeometry.dismissX {
                    dismissRail()
                    return
                }
                let item = railOpen ? point.flatMap {
                    WorkspaceNavigationGeometry.section(at: $0, height: height)
                } : nil
                hoveredSection = item
                if let item, item != section {
                    select(item)
                }
            },
            onPull: { progress, y in
                edgeAnchor = min(max(y, 98), height - 98)
                if progress == 0 {
                    withAnimation(liquid) { stretch = 0 }
                } else {
                    withAnimation(.interactiveSpring(response: 0.18, dampingFraction: 0.86)) { stretch = progress }
                }
            },
            onReveal: { y in
                edgeAnchor = min(max(y, 98), height - 98)
                revealRail()
            },
            onDismiss: dismissRail
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// A glass drop grows out of the edge bulge while pulling, then stretches into the rail.
    /// One shape animates the whole way, so the motion reads as liquid instead of a panel swap.
    private func railDrop(height: CGFloat) -> some View {
        let open = railOpen
        let pull = reduceMotion ? 0 : stretch
        let fullHeight = WorkspaceNavigationGeometry.height
        let width = open ? WorkspaceNavigationGeometry.width : 10 + 26 * pull
        let dropHeight = open ? fullHeight : 18 + 70 * pull
        let centerX = open ? 41 : 76 - width / 2 - 4 * pull
        let centerY = open ? height / 2 : edgeAnchor
        let visible = open || pull > 0.02
        return ZStack {
            RoundedRectangle(cornerRadius: min(AppRadius.panel, width / 2), style: .continuous)
                .fill(railFill)
                .overlay {
                    RoundedRectangle(cornerRadius: min(AppRadius.panel, width / 2), style: .continuous)
                        .stroke(AppPalette.panelBorder, lineWidth: 1)
                }
                .shadow(color: .black.opacity(open ? 0.18 : 0.08), radius: open ? 14 : 6, x: 2, y: 4)
            if open {
                navigationRail
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(x: 10)).animation(.easeOut(duration: 0.22).delay(0.08)))
            }
        }
        .frame(width: width, height: dropHeight)
        .position(x: centerX, y: centerY)
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(open)
        .accessibilityHidden(!open)
    }

    private var railFill: AnyShapeStyle {
        if reduceTransparency { return AnyShapeStyle(Color(nsColor: .windowBackgroundColor)) }
        return AnyShapeStyle(.regularMaterial)
    }

    private var navigationRail: some View {
        VStack(spacing: 0) {
            ForEach(AppSection.allCases) { item in
                Button { select(item); dismissRail() } label: {
                    Image(systemName: item.symbol)
                        .font(.system(size: AppTypeScale.pageTitle, weight: .medium))
                        .frame(width: 40, height: 40)
                        .foregroundStyle(section == item ? Color.white : Color.primary.opacity(hoveredSection == item ? 1 : 0.72))
                        .background(
                            section == item ? settingsModel.settings.appTheme.accent
                                : hoveredSection == item ? Color.primary.opacity(0.1) : .clear,
                            in: RoundedRectangle(cornerRadius: AppRadius.control, style: .continuous)
                        )
                        .scaleEffect(hoveredSection == item && !reduceMotion ? 1.06 : 1)
                        .animation(.spring(response: 0.2, dampingFraction: 1), value: hoveredSection)
                        .frame(width: WorkspaceNavigationGeometry.width, height: WorkspaceNavigationGeometry.rowHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(item.title)
                .accessibilityLabel(item.title)
                .accessibilityAddTraits(section == item ? .isSelected : [])
            }
        }
        .padding(.vertical, AppSpacing.xs)
        .frame(width: WorkspaceNavigationGeometry.width, height: WorkspaceNavigationGeometry.height)
    }

    private var activityPage: some View {
        MagneticScrollView { height in
            VStack(alignment: .leading, spacing: AppSpacing.sm) {
                VStack(alignment: .leading, spacing: AppSpacing.xxs) {
                    HStack {
                        Menu {
                            Button("Follow latest activity") { selectedSessionID = nil }
                            Divider()
                            ForEach(snapshot.sessionActivity) { session in
                                Button(session.displayTitle) {
                                    selectedSessionID = session.id
                                }
                            }
                        } label: {
                            Text(selectedSessionID == nil ? "Latest chat" : "Selected chat").lineLimit(1)
                        }.menuStyle(.borderlessButton).fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("Choose session")
                        Spacer(minLength: 8)
                        Text(activity?.status() ?? "Awaiting data")
                            .foregroundStyle(activity?.status() == "Working" ? AppPalette.positive : .secondary)
                    }
                    .font(.system(size: AppTypeScale.caption, weight: .medium))
                    if let title = activity?.displayTitle {
                        Text(title)
                            .font(.system(size: AppTypeScale.sectionTitle, weight: .medium))
                            .lineLimit(2)
                            .help(title)
                    }
                    HStack {
                        Text(ModelPricingCatalog.displayName(for: activity?.model ?? snapshot.currentModel))
                            .lineLimit(1).minimumScaleFactor(0.85)
                        Spacer(minLength: 8)
                        if let tokens = activity?.contextTokens, let window = activity?.contextWindow, window > 0 {
                            Text("\((Double(tokens) / Double(window)).formatted(.percent.precision(.fractionLength(0)))) context")
                                .monospacedDigit()
                                .help("\(tokens.compactTokenString) / \(window.compactTokenString) context tokens")
                        }
                    }
                    .font(.system(size: AppTypeScale.label)).foregroundStyle(.secondary)
                }
                let usage = activity?.usage ?? snapshot.currentSession
                VStack(alignment: .leading, spacing: AppSpacing.xs) {
                    Text("Session usage")
                        .font(.system(size: AppTypeScale.caption, weight: .medium))
                        .foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: AppSpacing.xs) {
                        Text(usage.total.compactTokenString)
                            .font(.system(size: AppTypeScale.display, weight: .semibold)).tracking(-1.2).monospacedDigit()
                        Text("tokens").font(.system(size: AppTypeScale.label)).foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Text("\((activity?.requests ?? snapshot.currentSessionTurns ?? 0).formatted()) requests")
                            .font(.system(size: AppTypeScale.label)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    if let points = activity?.usageHistory, !points.isEmpty {
                        SessionUsageChart(points: points, accent: settingsModel.settings.appTheme.accent,
                                          highlight: activityPalette.highlight)
                        .frame(minHeight: 40, maxHeight: .infinity)
                    } else {
                        Spacer(minLength: 0)
                    }
                }
                .padding(AppSpacing.sm)
                .frame(maxHeight: .infinity, alignment: .top)
                .appGlassPanel()
                .cursorGlowBorder(radius: AppRadius.card, accent: settingsModel.settings.appTheme.accent, isEnabled: !reduceMotion)
                if snapshot.rateLimits?.fiveHour != nil || snapshot.rateLimits?.weekly != nil {
                    VStack(alignment: .leading, spacing: AppSpacing.xs) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("Remaining allowance")
                            Spacer(minLength: AppSpacing.xs)
                            if let observed = snapshot.rateLimits?.weekly?.observedAt ?? snapshot.rateLimits?.fiveHour?.observedAt {
                                Text(observed.formatted(date: .omitted, time: .shortened)).monospacedDigit()
                                    .help("Last read \(observed.formatted(date: .abbreviated, time: .shortened))")
                            }
                        }
                        .font(.system(size: AppTypeScale.caption, weight: .medium))
                        .foregroundStyle(.secondary)
                        HStack(alignment: .top, spacing: AppSpacing.lg) {
                            if snapshot.rateLimits?.showsFiveHour == true {
                            WidgetAllowanceMeter(title: "5-hour", window: snapshot.rateLimits?.fiveHour, palette: activityPalette,
                                showsConsumption: true, consumptionRate: snapshot.rateLimits?.consumptionPer15Minutes(for: snapshot.rateLimits?.fiveHour),
                                showsFootnotes: false)
                            .help(resetHelp(snapshot.rateLimits?.fiveHour))
                            }
                            WidgetAllowanceMeter(title: "Weekly", window: snapshot.rateLimits?.weekly, palette: activityPalette,
                                showsConsumption: true, consumptionRate: snapshot.rateLimits?.consumptionPer15Minutes(for: snapshot.rateLimits?.weekly),
                                showsFootnotes: false)
                            .help(resetHelp(snapshot.rateLimits?.weekly))
                        }
                    }
                    .padding(AppSpacing.sm)
                    .appGlassPanel()
                    .cursorGlowBorder(radius: AppRadius.card, accent: settingsModel.settings.appTheme.accent, isEnabled: !reduceMotion)
                } else {
                    // Claude Code does not report allowance locally; show today's spend instead.
                    HStack(alignment: .firstTextBaseline, spacing: AppSpacing.lg) {
                        summaryValue("Today", snapshot.today.total.compactTokenString)
                        summaryValue("Sessions", (snapshot.recentSessions.filter { Calendar.current.isDateInToday($0.updatedAt) }.count).formatted())
                        summaryValue("Streak", "\(snapshot.currentStreak)d")
                        Spacer(minLength: 0)
                    }
                    .padding(AppSpacing.sm)
                    .appGlassPanel()
                    .cursorGlowBorder(radius: AppRadius.card, accent: settingsModel.settings.appTheme.accent, isEnabled: !reduceMotion)
                }
                HStack {
                    Button { presentsDataHealth = true } label: {
                        HStack(spacing: AppSpacing.xxs) {
                            Circle().fill(health.color).frame(width: 5, height: 5)
                            Text(health.title).font(.system(size: AppTypeScale.caption))
                        }
                    }
                    .buttonStyle(.plain).help(health.detail)
                    .popover(isPresented: $presentsDataHealth) {
                        DataHealthView(snapshot: $snapshot, record: $refreshRecord, isRefreshing: $isRefreshing)
                            .frame(width: 320).padding(AppSpacing.sm)
                    }
                    Spacer()
                    Button {
                        isRefreshing = true
                        Task {
                            let source = provider
                            let result = source != .codex
                                ? await Task.detached(priority: .userInitiated) {
                                    AgentSnapshotRefresh.run(source, force: true)
                                    return RefreshResult(outcome: .updated, snapshot: nil, message: "")
                                }.value
                                : await RefreshCoordinator.shared.refresh(trigger: .manual, force: true)
                            reload()
                            isRefreshing = false
                            if result.outcome == .failed {
                                refreshFailureMessage = result.message
                                showsRefreshFailure = true
                            }
                        }
                    } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).help("Refresh local data")
                    .accessibilityLabel("Refresh local data")
                    .disabled(isRefreshing)
                }
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, AppSpacing.xs)
            .frame(height: height, alignment: .top)
        } details: {
            InspectorSection(title: "Session details") {
                let usage = activity?.usage ?? snapshot.currentSession
                VStack(spacing: AppSpacing.xs) {
                    detail("Reasoning", activity?.reasoningEffort?.capitalized)
                    detail("Recorded events", (activity?.usageHistory).map { $0.count.formatted() })
                    detail("Tools", activity?.toolCalls.map(String.init))
                    detail("Failures", activity?.toolFailures.map(String.init))
                    detail("Last tool", activity?.lastTool)
                    detail("Context", activity?.contextTokens.map { $0.compactTokenString })
                    detail("Context window", activity?.contextWindow.map { $0.compactTokenString })
                    detail("Input", usage.input.compactTokenString)
                    detail("Cached input", usage.cachedInput.compactTokenString)
                    detail("Cached share", usage.input > 0 ? (Double(usage.cachedInput) / Double(usage.input) * 100).compactPercentString : nil)
                    detail("Output", usage.output.compactTokenString)
                    detail("Reasoning output", usage.reasoningOutput.compactTokenString)
                    detail("Turn duration", activity?.turnDurationSeconds.map { String(format: "%.1fs", $0) })
                    detail("First token", activity?.firstTokenSeconds.map { String(format: "%.1fs", $0) })
                    detail("Provider", activity?.provider)
                    detail("CLI version", activity?.cliVersion)
                    detail("Approvals", activity?.approvalPolicy)
                    detail("Sandbox", activity?.sandboxMode)
                }.font(.system(size: AppTypeScale.caption))
            }
        }
    }

    private var sessionsPage: some View {
        VStack(spacing: 0) {
            AppSectionHeader(section: .sessions) {
                Picker("Sessions", selection: $showsSessionHistory) {
                    Text("Recent activity").tag(false)
                    Text("History").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
            }
            if showsSessionHistory {
                SessionsView(snapshot: snapshot, health: health, compact: true) { id in
                    selectedSessionID = id
                    select(.analysis)
                }
            } else { activeSessionsPage }
        }
    }

    private var activeSessionsPage: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: AppSpacing.xs) {
                HStack {
                    Text("Recent chats").font(.system(size: AppTypeScale.sectionTitle, weight: .semibold))
                    Spacer()
                    Text("\(snapshot.sessionActivity.filter { $0.status() == "Working" }.count) working")
                        .font(.system(size: AppTypeScale.micro)).foregroundStyle(.secondary)
                }.padding(.bottom, AppSpacing.xxs)
                if snapshot.sessionActivity.isEmpty {
                    ContentUnavailableView("No recent activity", systemImage: "rectangle.stack",
                        description: Text("Chats appear after the next local refresh."))
                }
                ForEach(snapshot.sessionActivity) { session in sessionButton(session) }
                Button("Browse chat history", systemImage: "clock.arrow.circlepath") { showsSessionHistory = true }
                    .buttonStyle(.plain).font(.system(size: AppTypeScale.caption)).foregroundStyle(.secondary)
                    .padding(.top, AppSpacing.xs)
            }.padding(AppSpacing.md)
        }
    }

    private func sessionButton(_ session: CodexSessionActivity) -> some View {
        Button {
            selectedSessionID = session.id
            select(.analysis)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: AppSpacing.xxs) {
                    Text(session.displayTitle).fontWeight(.medium).lineLimit(2).help(session.displayTitle)
                    Text(ModelPricingCatalog.displayName(for: session.model))
                        .font(.system(size: AppTypeScale.caption)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: AppSpacing.xxs) {
                    Text(session.usage.total.compactTokenString)
                        .font(.system(size: AppTypeScale.sectionTitle, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    Text(session.status()).font(.system(size: AppTypeScale.micro)).foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: AppTypeScale.micro, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(AppSpacing.sm)
            .appGlassPanel(cornerRadius: AppRadius.control)
        }.buttonStyle(.plain)
            .help("View activity for \(session.displayTitle)")
    }

    private func summaryValue(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: AppTypeScale.caption, weight: .medium)).foregroundStyle(.secondary)
            Text(value).font(.system(size: AppTypeScale.value, weight: .semibold)).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private func resetHelp(_ window: RateLimitWindow?) -> String {
        guard let window else { return "Not reported" }
        return "Resets \(window.resetsAt.formatted(date: .abbreviated, time: .shortened))"
    }

    private var health: SnapshotHealth {
        SnapshotHealth(snapshot: snapshot, record: provider == .codex ? refreshRecord : nil, isRefreshing: isRefreshing)
    }

    private var activityPalette: WidgetStylePalette {
        WidgetStylePalette(primary: .primary, secondary: .secondary,
            accent: settingsModel.settings.appTheme.accent,
            track: .primary.opacity(0.12), separator: .primary.opacity(0.08),
            highlight: settingsModel.settings.appTheme == .runway
                ? settingsModel.settings.appTheme.gradientLeading : settingsModel.settings.appTheme.accent)
    }

    @ViewBuilder private func detail(_ title: String, _ value: String?) -> some View {
        if let value { HStack { Text(title).foregroundStyle(.secondary); Spacer(); Text(value).lineLimit(1) } }
    }

    /// A bouncier spring than page changes, so the edge snaps back like a released drop.
    private var liquid: Animation? { reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.62) }

    private func revealRail() {
        guard !railOpen else { return }
        withAnimation(liquid) { railOpen = true; stretch = 0 }
    }

    private func dismissRail() {
        hoveredSection = nil
        guard railOpen || stretch != 0 else { return }
        withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 1)) { railOpen = false; stretch = 0 }
    }

    private func select(_ item: AppSection) {
        guard item != section else { return }
        section = item
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }

    private func reload() {
        activeProviders = UsageProvider.active()
        snapshot = SnapshotDisplay.load(provider: provider) ?? (snapshot.provider == provider ? snapshot : .empty(for: provider))
        refreshRecord = BackgroundRefreshAgent.loadRecord()
    }

    @State private var activeProviders = UsageProvider.active()

    @ViewBuilder private var providerPicker: some View {
        // A single segment would be noise; the switch appears once a second agent is in use.
        if activeProviders.count > 1 || provider != .codex {
        Picker("Source", selection: Binding(get: { provider }, set: { value in
            provider = value
            selectedSessionID = nil
            withAnimation(motion) { reload() }
            if value != .codex { Task.detached(priority: .userInitiated) { AgentSnapshotRefresh.run(value) } }
        })) {
            ForEach(UsageProvider.allCases.filter { activeProviders.contains($0) || $0 == provider }) { source in
                Text(source == .claude ? "Claude" : source.displayName).tag(source)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help("Choose which coding agent to show")
        .accessibilityLabel("Usage source")
        }
    }
}

/// Session activity: the area shows the running total, floor bars show when tokens were spent.
/// Hover reads out one bucket; nothing else is labelled, so the card stays quiet.
struct SessionUsageChart: View {
    var points: [CodexTokenPoint]
    var accent: Color
    var highlight: Color
    @State private var selectedDate: Date?

    private struct Bucket: Identifiable {
        var start: Date
        var end: Date
        var tokens: Int
        var cumulative: Int
        var id: Date { start }
        var mid: Date { start.addingTimeInterval(end.timeIntervalSince(start) / 2) }
    }

    private var buckets: [Bucket] {
        let sorted = points.sorted { $0.date < $1.date }
        guard let first = sorted.first, let last = sorted.last else { return [] }
        let span = max(last.date.timeIntervalSince(first.date), 60)
        let count = min(32, max(8, sorted.count))
        let width = span / Double(count)
        var result = (0..<count).map { index in
            Bucket(start: first.date.addingTimeInterval(Double(index) * width),
                   end: first.date.addingTimeInterval(Double(index + 1) * width), tokens: 0, cumulative: 0)
        }
        var previous = 0
        for point in sorted {
            let index = min(count - 1, Int(point.date.timeIntervalSince(first.date) / width))
            result[index].tokens += max(0, point.totalTokens - previous)
            previous = max(previous, point.totalTokens)
            result[index].cumulative = previous
        }
        var running = 0
        for index in result.indices {
            running = max(running, result[index].cumulative)
            result[index].cumulative = running
        }
        return result
    }

    private func gap(_ bucket: Bucket) -> TimeInterval { bucket.end.timeIntervalSince(bucket.start) * 0.16 }

    @ChartContentBuilder
    private func totalMarks(_ bucket: Bucket, share: Double) -> some ChartContent {
        AreaMark(x: .value("Time", bucket.mid), y: .value("Running total", share))
            .interpolationMethod(.monotone)
            .foregroundStyle(LinearGradient(colors: [highlight.opacity(0.32), highlight.opacity(0.02)],
                                            startPoint: .top, endPoint: .bottom))
        LineMark(x: .value("Time", bucket.mid), y: .value("Running total", share))
            .interpolationMethod(.monotone)
            .foregroundStyle(highlight)
            .lineStyle(StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
    }

    private func spendMark(_ bucket: Bucket, height: Double, dimmed: Bool) -> some ChartContent {
        RectangleMark(xStart: .value("Start", bucket.start.addingTimeInterval(gap(bucket))),
                xEnd: .value("End", bucket.end.addingTimeInterval(-gap(bucket))),
                yStart: .value("Floor", 0.0),
                yEnd: .value("Tokens", height))
            .foregroundStyle(accent.opacity(dimmed ? 0.35 : 0.95))
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 2, topTrailingRadius: 2))
    }

    var body: some View {
        let buckets = buckets
        let peak = Double(max(1, buckets.map(\.tokens).max() ?? 1))
        let total = Double(max(1, buckets.last?.cumulative ?? 1))
        let selected = selectedDate.flatMap { date in buckets.first { $0.start <= date && date < $0.end } }
        Chart {
            ForEach(buckets) { bucket in
                // Running total fills the card; per-interval spend sits along the floor.
                totalMarks(bucket, share: Double(bucket.cumulative) / total)
                spendMark(bucket, height: bucket.tokens == 0 ? 0 : max(0.02, Double(bucket.tokens) / peak * 0.42),
                          dimmed: selected != nil && selected?.id != bucket.id)
            }
            if let selected {
                RuleMark(x: .value("Selected", selected.mid))
                    .foregroundStyle(Color.primary.opacity(0.25))
                    .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("+\(selected.tokens.compactTokenString)").font(.system(size: AppTypeScale.label, weight: .semibold)).monospacedDigit()
                            Text("\(selected.start.formatted(date: .omitted, time: .shortened)) · \(selected.cumulative.compactTokenString) total")
                                .font(.system(size: AppTypeScale.micro)).foregroundStyle(.secondary).monospacedDigit()
                        }
                        .padding(.horizontal, AppSpacing.xs).padding(.vertical, AppSpacing.xxs)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: AppRadius.small))
                    }
                PointMark(x: .value("Selected", selected.mid), y: .value("Running total", Double(selected.cumulative) / total))
                    .foregroundStyle(highlight)
                    .symbolSize(36)
            }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                AxisValueLabel(format: .dateTime.hour().minute())
                    .font(.system(size: AppTypeScale.micro))
                    .foregroundStyle(.secondary)
            }
        }
        .chartYScale(domain: 0...1.12)
        .chartYAxis(.hidden).chartLegend(.hidden)
        .chartXSelection(value: $selectedDate)
        .accessibilityLabel("Session token activity")
        .accessibilityValue(buckets.last.map { "\($0.cumulative.compactTokenString) tokens over \(buckets.count) intervals, busiest interval \(Int(peak).compactTokenString)" } ?? "No events")
    }
}

struct CompactLimitRow: View {
    var title: String
    var window: RateLimitWindow?
    var accent: Color

    var body: some View {
        VStack(spacing: AppSpacing.xxs) {
            HStack {
                Text(title).fontWeight(.medium)
                Spacer()
                if let window, window.isCurrent() {
                    Text("\(window.remainingPercent.compactPercentString) left").monospacedDigit()
                    Text("· \(window.resetText())").foregroundStyle(.secondary)
                } else {
                    Text("Awaiting data").foregroundStyle(.secondary)
                }
            }
            .font(.system(size: AppTypeScale.caption))
            ProgressView(value: window?.isCurrent() == true ? (window?.remainingPercent ?? 0) / 100 : 0)
                .tint(accent)
        }
        .accessibilityElement(children: .combine)
    }
}
