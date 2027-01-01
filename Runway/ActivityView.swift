import SwiftUI

struct ActivityView: View {
    var snapshot: CodexUsageSnapshot
    var health: SnapshotHealth
    @Binding var selectedSessionID: String?
    var refresh: () -> Void
    @State private var chartMode = SessionChartMode.total
    @State private var showsDetails = false

    private var activity: CodexSessionActivity? {
        snapshot.sessionActivity.first { $0.id == selectedSessionID }
            ?? snapshot.sessionActivity.first { $0.status() == "Working" }
            ?? snapshot.sessionActivity.first
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: AppSpacing.sm) {
                    if activity != nil || snapshot.currentSession.hasUsage {
                        sessionHeader
                        sessionUsage(height: min(336, max(106, geometry.size.height - 316)))
                    } else {
                        emptyActivity
                            .frame(minHeight: geometry.size.height * 0.65)
                    }
                    if let limits = snapshot.rateLimits,
                       limits.showsFiveHour || limits.weekly != nil {
                        AllowanceSummary(limits: limits)
                    } else if snapshot.hasUsage {
                        dailySummary
                    }
                }
                .padding(.horizontal, AppSpacing.md)
                .padding(.top, AppSpacing.xs)
                .padding(.bottom, AppSpacing.sm)
            }
        }
    }

    private var sessionHeader: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xxs) {
            HStack(alignment: .firstTextBaseline, spacing: AppSpacing.xs) {
                let title = activity?.displayTitle ?? "Latest session"
                Menu {
                    Button("Follow latest activity") { selectedSessionID = nil }
                    Divider()
                    ForEach(snapshot.sessionActivity) { item in
                        Button(item.displayTitle) { selectedSessionID = item.id }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.system(size: AppTypeScale.pageTitle, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "chevron.down")
                            .font(.system(size: AppTypeScale.caption, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .disabled(snapshot.sessionActivity.isEmpty)
                .help(title)
                .accessibilityLabel("Choose session")
                .accessibilityValue(title)
                Spacer(minLength: 2)
                if let activity {
                    let working = activity.status() == "Working"
                    HStack(spacing: 5) {
                        Circle().fill(working ? Color.green : Color.secondary).frame(width: 6, height: 6)
                        Text(activity.status())
                    }
                    .font(.system(size: AppTypeScale.caption, weight: .medium))
                    .foregroundStyle(AppPalette.muted)
                    .fixedSize()
                }
            }
            HStack(spacing: 6) {
                if let model = activity?.model ?? snapshot.currentModel {
                    Text(ModelPricingCatalog.displayName(for: model))
                    Text("·").accessibilityHidden(true)
                }
                Text(selectedSessionID == nil ? "Latest chat" : "Selected chat")
                if let effort = activity?.reasoningEffort {
                    Text("·").accessibilityHidden(true)
                    Text("\(effort.capitalized) reasoning")
                }
            }
            .font(.system(size: AppTypeScale.label))
            .foregroundStyle(AppPalette.muted)
            .lineLimit(1)
        }
    }

    private func sessionUsage(height: CGFloat) -> some View {
        let session = activity
        let usage = session?.usage ?? snapshot.currentSession
        let requests = session?.requests ?? snapshot.currentSessionTurns ?? 0
        let series = SessionSeries(history: session?.usageHistory ?? [], requests: requests)
        let mode = series.changes.isEmpty ? .total : chartMode
        return VStack(alignment: .leading, spacing: AppSpacing.sm) {
            HStack(alignment: .firstTextBaseline, spacing: AppSpacing.sm) {
                Text(usage.total.compactTokenString)
                    .font(.system(size: 34, weight: .semibold))
                    .tracking(-1.1).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .help("\(usage.total.formatted()) session tokens")
                    .accessibilityLabel("\(usage.total.formatted()) session tokens")
                Text("tokens")
                    .font(.system(size: AppTypeScale.body, weight: .medium))
                    .foregroundStyle(AppPalette.muted)
                    .padding(.leading, -6)
                    .accessibilityHidden(true)
                Spacer(minLength: 0)
                if !series.changes.isEmpty {
                    Picker("Session chart", selection: $chartMode) {
                        ForEach(SessionChartMode.allCases) { item in
                            Image(systemName: item.symbol)
                                .accessibilityLabel(item.rawValue).help(item.rawValue).tag(item)
                        }
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                    .accessibilityLabel("Session chart")
                    .accessibilityValue(mode.rawValue)
                }
                Button { showsDetails.toggle() } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 15, weight: .medium))
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(AppPalette.muted)
                .accessibilityLabel("Session details")
                .keyboardShortcut(.downArrow, modifiers: .option)
                .help("Session details · ⌥↓")
                .popover(isPresented: $showsDetails) { sessionDetails }
            }
            if series.totals.count > 1 {
                UsageChart(points: mode == .total ? series.totals : series.changes, measure: .tokens,
                           scale: .session(mode), title: "\(mode.rawValue) for this session",
                           truncated: series.truncated)
                    .frame(height: height)
                    .id(session?.id)
            } else if let point = series.totals.first {
                Label("First reading at \(point.date.formatted(date: .omitted, time: .shortened))", systemImage: "clock")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            HStack(alignment: .top, spacing: AppSpacing.sm) {
                WorkspaceStat(title: "Requests", value: requests.formatted())
                if let used = session?.contextTokens ?? (session == nil ? snapshot.currentContextTokens : nil),
                   let size = session?.contextWindow ?? (session == nil ? snapshot.contextWindow : nil), size > 0 {
                    let percent = (Double(used) / Double(size)).formatted(.percent.precision(.fractionLength(0)))
                    WorkspaceStat(title: "Context used", value: percent)
                        .help("\(used.formatted()) of \(size.formatted()) context tokens")
                }
                if let cost = session?.estimatedCostUSD, cost > 0 || ModelPricingCatalog.pricing(for: session?.model) != nil {
                    WorkspaceStat(title: "API estimate", value: UsageMeasure.apiEquivalentCost.format(cost))
                        .help("Session estimate at API rates. Subscription charges are separate.")
                } else {
                    WorkspaceStat(title: "Output tokens", value: usage.output.compactTokenString)
                }
            }
        }
    }

    private var emptyActivity: some View {
        ContentUnavailableView {
            Label(snapshot.hasUsage ? "No recent session" : "No \(snapshot.provider.displayName) activity", systemImage: "waveform.path.ecg")
        } description: {
            Text(snapshot.hasUsage ? "Earlier usage is available in Trends." : health.detail)
        } actions: {
            if health.kind == .permissionRequired {
                Button("Review access") {
                    NotificationCenter.default.post(name: .showCodexUsageTour, object: nil)
                }
            } else {
                Button("Refresh", action: refresh).disabled(health.kind == .refreshing)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 200)
    }

    private var dailySummary: some View {
        let today = snapshot.summary(for: .today, now: .now)
        return HStack(alignment: .top, spacing: AppSpacing.sm) {
            WorkspaceStat(title: "Tokens today", value: today.usage.total.compactTokenString)
            WorkspaceStat(title: "Chats today", value: today.sessionCount.formatted())
            WorkspaceStat(title: "Streak", value: "\(snapshot.currentStreak)d")
        }
        .padding(AppSpacing.sm)
        .appGlassPanel()
    }

    private var sessionDetails: some View {
        VStack(alignment: .leading, spacing: AppSpacing.sm) {
            Text("Session details").font(.headline)
            let current = activity
            let usage = current?.usage ?? snapshot.currentSession
            VStack(spacing: AppSpacing.xs) {
                detail("Input", usage.input.formatted())
                detail("Cached input", usage.cachedInput.formatted())
                detail("Cached share", usage.input > 0 ? (Double(usage.cachedInput) / Double(usage.input) * 100).compactPercentString : nil)
                detail("Output", usage.output.formatted())
                detail("Reasoning output", usage.reasoningOutput.formatted())
                detail("Context", current?.contextTokens?.formatted())
                detail("Context window", current?.contextWindow?.formatted())
                detail("Reasoning", current?.reasoningEffort?.capitalized)
                detail("Recorded events", current?.usageHistory?.count.formatted())
                detail("Tool calls", current?.toolCalls?.formatted())
                detail("Failures", current?.toolFailures?.formatted())
                detail("Last tool", current?.lastTool)
                detail("Turn duration", current?.turnDurationSeconds.map { String(format: "%.1fs", $0) })
                detail("First token", current?.firstTokenSeconds.map { String(format: "%.1fs", $0) })
                detail("Provider", current?.provider)
                detail("CLI version", current?.cliVersion)
                detail("Approvals", current?.approvalPolicy)
                detail("Sandbox", current?.sandboxMode)
            }
            .font(.system(size: AppTypeScale.label))
        }
        .padding(AppSpacing.md)
        .frame(width: 310)
    }

    @ViewBuilder private func detail(_ title: String, _ value: String?) -> some View {
        if let value {
            HStack(alignment: .firstTextBaseline, spacing: AppSpacing.sm) {
                Text(title).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text(value).lineLimit(1).monospacedDigit().textSelection(.enabled).help(value)
            }
        }
    }
}
