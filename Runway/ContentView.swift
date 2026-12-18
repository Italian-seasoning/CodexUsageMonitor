import SwiftUI
import Combine
import AppKit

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

struct ContentView: View {
    @EnvironmentObject private var settingsModel: CodexUsageSettingsModel
    @AppStorage("Runway.provider") private var provider = UsageProvider.codex
    @State private var snapshots: [UsageProvider: CodexUsageSnapshot] = [:]
    @State private var section = AppSection.overview
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var overviewAgent: UsageProvider?
    @State private var overviewScope = OverviewScope.usage
    @State private var t3Only = false
    @State private var t3 = T3Usage(status: .missing)
    @State private var t3Monitor: SourceChangeMonitor?
    @State private var t3Generation = 0
    @State private var overviewMeasure = UsageMeasure.tokens
    @State private var selectedSessionID: String?
    @State private var railOpen = false
    @State private var analysisSelection = AnalysisSelection(period: .sevenDays)
    @State private var showsSessionHistory = false
    @State private var presentsDataHealth = false
    @State private var isRefreshing = false
    @State private var refreshRecord: BackgroundRefreshRecord?
    @State private var readGeneration = 0
    @State private var appliedGeneration: Int?
    @State private var isLoading = true
    @State private var showsRefreshFailure = false
    @State private var refreshFailureMessage = ""

    private var theme: AppTheme { settingsModel.settings.appTheme }

    private var snapshot: CodexUsageSnapshot { snapshots[provider] ?? .empty(for: provider) }

    var body: some View {
        FloatingWorkspace(theme: theme, selection: section, open: $railOpen, select: select, pageAgent: agentPaging) {
            VStack(spacing: 0) {
                toolbar
                Group {
                    if isLoading && snapshots.isEmpty {
                        ProgressView("Reading local usage…")
                    } else {
                        page
                    }
                }
                    .id(section)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, AppSpacing.xxs)
                    .padding(.bottom, AppSpacing.xs)
            }
        }
        .frame(minWidth: WorkspaceLayout.minimum.width, idealWidth: WorkspaceLayout.initial.width,
               minHeight: WorkspaceLayout.minimum.height, idealHeight: WorkspaceLayout.initial.height)
        .preferredColorScheme(theme.colorScheme)
        .environment(\.colorScheme, theme.colorScheme)
        .onChange(of: theme, initial: true) { _, theme in
            NSApp.windows.first { $0.identifier?.rawValue == "Runway.MainWindow" }?
                .appearance = NSAppearance(named: theme == .runway ? .aqua : .darkAqua)
        }
        .foregroundStyle(.primary)
        .font(.system(size: AppTypeScale.body))
        .controlSize(.small)
        .tint(theme.accent)
        .task(id: [readGeneration, t3Generation]) { await readSnapshots() }
        .onChange(of: settingsModel.settings.tracksT3, initial: true) { previous, enabled in
            t3Monitor?.stop()
            if enabled {
                let generation = $t3Generation
                let monitor = SourceChangeMonitor(t3Database: T3UsageReader().databaseURL) {
                    guard NSApp.windows.contains(where: {
                        $0.identifier?.rawValue == "Runway.MainWindow" && $0.isVisible
                    }) else { return }
                    generation.wrappedValue &+= 1
                }
                t3Monitor = monitor
                monitor.start()
            } else {
                t3Monitor = nil
                t3 = T3Usage(status: .disabled)
                t3Only = false
            }
            if previous != enabled { reload() }
        }
        .onChange(of: sources) { _, available in
            if let overviewAgent, !available.contains(overviewAgent) { self.overviewAgent = nil }
        }
        .onChange(of: settingsModel.settings.tracksClaude) { _, enabled in
            if !enabled {
                snapshots = snapshots.filter { $0.key == .codex }
                t3 = T3Usage(status: settingsModel.settings.tracksT3 ? .missing : .disabled)
                if provider != .codex {
                    provider = .codex
                    selectedSessionID = nil
                }
            }
            reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: .codexUsageSnapshotDidChange)) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: .codexDataAccessApproved)) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notice in
            if (notice.object as? NSWindow)?.identifier?.rawValue == "Runway.MainWindow" {
                railOpen = false
                section = .overview
                overviewScope = .usage
                overviewAgent = nil
                t3Only = false
            }
        }
        .alert("Refresh failed", isPresented: $showsRefreshFailure) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(refreshFailureMessage)
        }
    }

    @ViewBuilder private var page: some View {
        switch section {
        case .overview:
            OverviewView(snapshots: snapshots, measure: overviewMeasure, t3: t3, scope: $overviewScope, t3Only: $t3Only,
                         sources: sources, agent: $overviewAgent, showAgent: showAgent, refresh: refresh)
        case .analysis:
            ActivityView(snapshot: snapshot, health: health, selectedSessionID: $selectedSessionID, refresh: refresh)
        case .history: AnalysisView(snapshot: snapshot, health: health, selection: $analysisSelection)
        case .sessions: sessionsPage
        case .models: ModelsView(snapshot: snapshot, health: health)
        case .widgets: WidgetsView(snapshot: snapshot)
        case .settings: SettingsView()
        }
    }

    private var toolbar: some View {
        GeometryReader { geometry in
            toolbar(compact: geometry.size.width < 425)
        }
        .frame(height: WorkspaceLayout.toolbar)
    }

    private func toolbar(compact: Bool) -> some View {
        HStack(spacing: compact ? 3 : 5) {
            WorkspaceWindowButtons().frame(width: 56, height: 18)
                .padding(.trailing, compact ? 0 : AppSpacing.xxs)
            Button { railOpen.toggle() } label: {
                Image(systemName: "sidebar.left").font(.system(size: 15, weight: .medium))
                    .foregroundStyle(railOpen ? theme.chartAccent : AppPalette.muted)
                    .frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut("n", modifiers: [.option, .command])
            .accessibilityLabel(railOpen ? "Hide navigation" : "Show navigation")
            .accessibilityIdentifier("navigation.toggle")
            .help("Toggle navigation · ⌥⌘N")
            Text(section.title)
                .font(.system(size: compact ? 14 : 15, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .lineLimit(1).minimumScaleFactor(0.9)
                .layoutPriority(1)
            WorkspaceDragArea().frame(minWidth: AppSpacing.xxs, maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityHidden(true)
            if section == .overview && overviewScope != .forecast {
                Picker("Measure", selection: $overviewMeasure) {
                    ForEach(UsageMeasure.allCases) { item in Text(item.title).tag(item) }
                }
                .labelsHidden().pickerStyle(.menu).frame(width: compact ? 101 : 112)
            } else if section != .settings && section != .overview {
                providerPicker(compact: compact)
            }
            Button { presentsDataHealth.toggle() } label: {
                Image(systemName: showsAll ? "info.circle" : health.symbol)
                    .font(.system(size: AppTypeScale.sectionTitle, weight: .medium))
                    .foregroundStyle(showsAll ? AppPalette.muted : health.color)
                    .frame(width: 26, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(showsAll ? "Usage sources" : "\(health.title) · \(health.detail)")
            .accessibilityLabel(showsAll ? "Usage sources" : "Data status, \(health.title)")
            .accessibilityHint(showsAll ? "View each agent’s local data and tracking status" : health.detail)
            .popover(isPresented: $presentsDataHealth) {
                if showsAll {
                    AgentSourcesView(snapshots: snapshots, record: refreshRecord, t3: t3,
                                     tracksAgents: settingsModel.settings.tracksClaude) {
                        presentsDataHealth = false
                        select(.settings)
                    }
                } else {
                    DataHealthView(snapshot: snapshot, record: provider == .codex ? refreshRecord : nil,
                                   isRefreshing: isRefreshing, refresh: refresh)
                }
            }

            Button(action: refresh) {
                Image(systemName: isRefreshing ? "arrow.triangle.2.circlepath" : "arrow.clockwise")
                    .symbolEffect(.pulse, isActive: isRefreshing)
                    .font(.system(size: AppTypeScale.sectionTitle, weight: .medium))
                    .frame(width: 26, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(AppPalette.muted)
            .help("\(refreshLabel) · ⌘R")
            .keyboardShortcut("r", modifiers: .command)
            .accessibilityLabel(isRefreshing ? "Refreshing" : refreshLabel)
            .disabled(isRefreshing)
        }
        .padding(.leading, compact ? 12 : 16)
        .padding(.trailing, compact ? 8 : 12)
        .frame(height: WorkspaceLayout.toolbar)
    }

    private var showsAll: Bool { section == .overview || section == .settings }
    private var refreshLabel: String { showsAll ? "Refresh all agents" : "Refresh \(provider.displayName)" }

    private var sources: [UsageProvider] {
        UsageProvider.allCases.filter {
            $0 == .codex || $0 == provider || snapshots[$0]?.isRecentlyUsed() == true
        }
    }

    private var agentPaging: ((Int) -> Void)? {
        guard sources.count > 1, section != .widgets, section != .settings, !presentsDataHealth else { return nil }
        return { step in
            let pages: [UsageProvider?] = (section == .overview ? [nil] : []) + sources.map { Optional($0) }
            guard let index = pages.firstIndex(of: section == .overview ? overviewAgent : provider),
                  pages.indices.contains(index + step) else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                if section == .overview { overviewAgent = pages[index + step] }
                else if let next = pages[index + step] { changeProvider(next) }
            }
        }
    }

    @ViewBuilder private func providerPicker(compact: Bool) -> some View {
        if sources.count > 1 {
            let binding = Binding(get: { provider }, set: changeProvider)
            ViewThatFits(in: .horizontal) {
                Picker("Source", selection: binding) {
                    ForEach(sources) { source in
                        Text(source == .claude ? "Claude" : source.displayName).tag(source)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.mini)
                .fixedSize()
                Picker("Source", selection: binding) {
                    ForEach(sources) { source in Text(source.displayName).tag(source) }
                }
                .labelsHidden()
                .frame(width: compact ? 101 : 116)
            }
            .help("Choose an agent or swipe horizontally with two fingers")
            .accessibilityLabel("Usage source")
        } else {
            Text(provider.displayName)
                .font(.system(size: AppTypeScale.label, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }

    private func changeProvider(_ source: UsageProvider) {
        guard provider != source else { return }
        railOpen = false
        selectedSessionID = nil
        provider = source
        if source != .codex {
            Task.detached(priority: .userInitiated) { AgentSnapshotRefresh.run(source) }
        }
    }

    private func select(_ item: AppSection) {
        presentsDataHealth = false
        section = item
    }

    private func showAgent(_ source: UsageProvider) {
        changeProvider(source)
        selectedSessionID = t3Only ? snapshots[source]?.sessionActivity.first {
            t3.contains($0.id, provider: source)
        }?.id : nil
        select(.analysis)
    }

    private var allowedProviders: Set<UsageProvider> {
        var providers: Set<UsageProvider> = settingsModel.settings.tracksClaude ? [.claude, .opencode] : []
        if OnboardingStateStore.hasCurrentCodexDataAccess() { providers.insert(.codex) }
        return providers
    }

    private var health: SnapshotHealth {
        SnapshotHealth(snapshot: snapshot, record: provider == .codex ? refreshRecord : nil, isRefreshing: isRefreshing)
    }

    private func refresh() {
        guard !isRefreshing else { return }
        let source = provider
        let all = showsAll
        let additional = all ? UsageProvider.allCases.filter { $0 != .codex && settingsModel.settings.tracksClaude }
            : source == .codex ? [] : [source]
        isRefreshing = true
        Task {
            let localReads = Task.detached(priority: .userInitiated) {
                for agent in additional { AgentSnapshotRefresh.run(agent, force: true) }
            }
            if all || source == .codex {
                let result = await RefreshCoordinator.shared.refresh(trigger: .manual, force: true)
                if result.outcome == .failed {
                    refreshFailureMessage = result.message
                    showsRefreshFailure = true
                }
            }
            await localReads.value
            reload()
            isRefreshing = false
        }
    }

    private func reload() { readGeneration &+= 1 }

    /// Publish agent snapshots and T3 attribution together. A later database
    /// event cancels a pending read without skipping any native changes.
    private func readSnapshots() async {
        let tracksAgents = settingsModel.settings.tracksClaude
        if !tracksAgents && provider != .codex { provider = .codex }
        let generation = readGeneration
        let needsAgentRead = appliedGeneration != generation
        let previous = snapshots
        let previousRecord = refreshRecord
        let tracksT3 = settingsModel.settings.tracksT3
        let allowed = allowedProviders
        let (updated, record, report) = await Task.detached(priority: .userInitiated) {
            var result = previous
            if needsAgentRead {
                result = [:]
                for source in UsageProvider.allCases where tracksAgents || source == .codex {
                    result[source] = SnapshotDisplay.load(provider: source) ?? previous[source]
                }
            }
            let t3 = tracksT3 ? T3UsageReader().read(snapshots: result, allowed: allowed) : T3Usage(status: .disabled)
            return (result, needsAgentRead ? BackgroundRefreshAgent.loadRecord() : previousRecord, t3)
        }.value
        guard !Task.isCancelled, generation == readGeneration, tracksAgents == settingsModel.settings.tracksClaude,
              tracksT3 == settingsModel.settings.tracksT3 else { return }
        if needsAgentRead {
            snapshots = updated
            refreshRecord = record
            appliedGeneration = generation
        }
        t3 = report
        isLoading = false
        if let id = selectedSessionID, !snapshot.sessionActivity.contains(where: { $0.id == id }) {
            selectedSessionID = nil
        }
    }

    private var sessionsPage: some View {
        VStack(spacing: 0) {
            HStack(spacing: AppSpacing.sm) {
                Picker("Sessions", selection: $showsSessionHistory) {
                    Text("Recent activity").tag(false)
                    Text("History").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer(minLength: 0)
                if !showsSessionHistory {
                    Text("\(snapshot.sessionActivity.filter { $0.status() == "Working" }.count) working")
                        .font(.system(size: AppTypeScale.caption)).foregroundStyle(AppPalette.muted)
                }
            }
            .padding(.horizontal, AppSpacing.md)
            .padding(.top, AppSpacing.xs)
            if showsSessionHistory {
                SessionsView(snapshot: snapshot) { id in
                    selectedSessionID = id
                    railOpen = false
                    select(.analysis)
                }
            } else { activeSessionsPage }
        }
    }

    private var activeSessionsPage: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if snapshot.sessionActivity.isEmpty {
                    ContentUnavailableView("No recent activity", systemImage: "rectangle.stack",
                        description: Text("Chats appear after the next local refresh."))
                }
                ForEach(snapshot.sessionActivity) { session in
                    if session.id != snapshot.sessionActivity.first?.id { Divider().padding(.horizontal, AppSpacing.xs) }
                    sessionButton(session)
                }
                Button("Browse chat history", systemImage: "clock.arrow.circlepath") { showsSessionHistory = true }
                    .buttonStyle(.plain).font(.system(size: AppTypeScale.caption)).foregroundStyle(.secondary)
                    .padding(.top, AppSpacing.xs)
            }.padding(AppSpacing.xs)
        }
    }

    private func sessionButton(_ session: CodexSessionActivity) -> some View {
        let client = t3.contains(session.id, provider: provider) ? "T3 Code · " : ""
        return Button {
            selectedSessionID = session.id
            select(.analysis)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: AppSpacing.xxs) {
                    Text(session.displayTitle).fontWeight(.medium).lineLimit(2).help(session.displayTitle)
                    Text(client + ModelPricingCatalog.displayName(for: session.model))
                        .font(.system(size: AppTypeScale.caption)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: AppSpacing.xxs) {
                    Text(session.usage.total.compactTokenString)
                        .font(.system(size: AppTypeScale.sectionTitle, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    Text(session.status()).font(.system(size: AppTypeScale.caption)).foregroundStyle(AppPalette.muted)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: AppTypeScale.micro, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, AppSpacing.sm)
            .padding(.horizontal, AppSpacing.xs)
            .contentShape(Rectangle())
        }.buttonStyle(SessionButtonStyle())
            .accessibilityLabel("\(client)\(session.displayTitle), \(session.usage.total.formatted()) tokens, \(session.status())")
            .help("View activity for \(session.displayTitle)")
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
