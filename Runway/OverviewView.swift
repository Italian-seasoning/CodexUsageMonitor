import SwiftUI

extension UsageProvider {
    /// Keep the agent order and colors identical in the plot and its key.
    @MainActor var chartColor: Color {
        RunwayApp.sharedSettingsModel.settings.appTheme.agentColor(self)
    }
}

/// The same fill sits on a chart segment and its legend swatch when the Mac
/// is set to Differentiate Without Color. Codex keeps a solid fill.
struct AgentTexture: View {
    let provider: UsageProvider
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let ink = scheme == .dark ? Color.black.opacity(0.50) : Color.white.opacity(0.78)
        Canvas { context, size in
            switch provider {
            case .codex:
                break
            case .claude:
                var stripes = Path()
                for x in stride(from: -size.height, to: size.width, by: 6) {
                    stripes.move(to: CGPoint(x: x, y: size.height))
                    stripes.addLine(to: CGPoint(x: x + size.height, y: 0))
                }
                context.stroke(stripes, with: .color(ink), lineWidth: 1.4)
            case .opencode:
                var dots = Path()
                for y in stride(from: CGFloat(2), to: size.height, by: 6) {
                    for x in stride(from: CGFloat(2), to: size.width, by: 6) {
                        dots.addEllipse(in: CGRect(x: x, y: y, width: 2.5, height: 2.5))
                    }
                }
                context.fill(dots, with: .color(ink))
            }
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Compare the same local calendar days from each agent's own reader. Codex
/// account totals can include the very same sessions and are never added here.
struct OverviewUsage {
    struct Agent: Identifiable {
        let provider: UsageProvider
        let days: [Date: Double]
        let unavailable: Set<Date>

        var id: UsageProvider { provider }
        var total: Double? {
            let sum = days.values.reduce(0, +)
            // The Codex reader pads inactive days with zeros.
            return sum > 0 || unavailable.isEmpty ? sum : nil
        }
        func value(on date: Date) -> Double? {
            if unavailable.contains(date) && days[date] == nil { return nil }
            return days[date, default: 0]
        }
    }

    struct Totals {
        var tokens = 0
        var requests = 0
        var missingRequests = false
        var sessions = 0

        mutating func add(_ day: DailyUsage) {
            tokens += day.usage.total
            requests += day.turns ?? 0
            if day.turns == nil && day.usage.hasUsage { missingRequests = true }
            sessions += day.sessions
        }
    }

    let agents: [Agent]
    let points: [AnalysisChartPoint]
    let today: Date
    let measure: UsageMeasure
    let todayUsage: Totals
    let weekUsage: Totals
    let partial: Bool
    var weekValue: Double? {
        let sum = points.reduce(0) { $0 + $1.value }
        guard sum > 0 || agents.allSatisfy({ $0.unavailable.isEmpty }) else { return nil }
        return agents.isEmpty ? nil : sum
    }
    var todayValue: Double? {
        guard !agents.isEmpty, let last = points.last, last.reported else { return nil }
        return last.value
    }

    init(snapshots: [UsageProvider: CodexUsageSnapshot], measure: UsageMeasure,
         t3: T3Usage? = nil, t3Only: Bool = false,
         calendar: Calendar = .current, now: Date = .now) {
        self.measure = measure
        let end = calendar.startOfDay(for: now)
        today = end
        let start = calendar.date(byAdding: .day, value: -6, to: end) ?? end
        var rows: [Agent] = []
        var week = Totals()
        var current = Totals()
        var incomplete = t3?.incomplete == true
        for provider in UsageProvider.allCases {
            let snapshot = snapshots[provider] ?? .empty(for: provider)
            guard snapshot.provider == provider else { continue }
            let days = t3?.activity(for: provider, native: snapshot.activityDays, t3Only: t3Only)
                ?? (t3Only ? [] : snapshot.activityDays)
            let recent = days.filter { $0.date >= start && $0.date <= now }
            guard recent.contains(where: { $0.usage.hasUsage || $0.sessions > 0 || ($0.turns ?? 0) > 0 }) else { continue }
            var values: [Date: Double] = [:]
            var unknown = Set<Date>()
            for day in recent {
                let date = calendar.startOfDay(for: day.date)
                if date == end { current.add(day) }
                week.add(day)
                // A padded zero cannot fill in the unknown price or request
                // count of a T3-only session on the same date.
                if let amount = day.reportedValue(for: measure), amount > 0 || day.usage.hasUsage {
                    values[date, default: 0] += amount
                } else if day.usage.hasUsage {
                    unknown.insert(date)
                }
            }
            incomplete = incomplete || snapshot.sourceReadPending == true || snapshot.sourceCoverage?.isPartial == true
                || recent.contains { $0.legacyCoverageIncomplete == true }
            rows.append(Agent(provider: provider, days: values, unavailable: unknown))
        }
        agents = rows
        weekUsage = week
        todayUsage = current
        partial = incomplete
        let slots = AnalysisChartData.filled([], over: start...end, calendar: calendar)
        points = slots.map { slot in
            var point = slot
            for agent in rows {
                guard let amount = agent.value(on: point.date), amount > 0 else { continue }
                let upper = point.value + amount
                point.segments.append(AgentSegment(provider: agent.provider, lower: point.value, upper: upper))
                point.value = upper
            }
            point.reported = point.value > 0 || rows.allSatisfy { $0.value(on: point.date) != nil }
            return point
        }
    }
}

enum OverviewScope: String {
    case all, t3, forecast
}

struct OverviewView: View {
    let snapshots: [UsageProvider: CodexUsageSnapshot]
    let measure: UsageMeasure
    let t3: T3Usage
    @Binding var scope: OverviewScope
    @State private var forecastsT3 = false
    let showAgent: (UsageProvider) -> Void
    let refresh: () -> Void

    var body: some View {
        VStack(spacing: AppSpacing.xxs) {
            Picker("Overview", selection: $scope) {
                Text("All activity").tag(OverviewScope.all)
                if t3.status != .disabled { Text("T3 Code").tag(OverviewScope.t3) }
                Text("Forecast").tag(OverviewScope.forecast)
            }
            .pickerStyle(.segmented).labelsHidden().controlSize(.regular)
            .padding(.horizontal, AppSpacing.md)
            if scope == .forecast {
                ForecastView(snapshots: snapshots, t3: t3, refresh: refresh, t3Only: $forecastsT3)
            } else {
                dashboard.id(scope)
            }
        }
        .onChange(of: scope) { previous, next in
            if next == .forecast { forecastsT3 = previous == .t3 && t3.status == .connected }
        }
    }

    @ViewBuilder private var dashboard: some View {
        let usage = OverviewUsage(snapshots: snapshots, measure: measure, t3: t3, t3Only: scope == .t3)
        if usage.agents.isEmpty {
            ContentUnavailableView {
                Label(scope == .t3 ? "No T3 Code activity" : "No activity in the last 7 days", systemImage: "chart.bar.xaxis")
            } description: {
                Text(scope == .t3 ? t3.status.detail : "Runway combines local activity from Codex, Claude Code and OpenCode. Check usage sources to see what’s available.")
            } actions: {
                Button("Refresh agents", action: refresh)
            }
        } else {
            OverviewDashboard(usage: usage, clientNote: clientNote, showAgent: showAgent)
        }
    }

    private var clientNote: String? {
        if scope == .t3 {
            return t3.directSessionCount == 0
                ? "Sessions linked to T3 Code are already counted under each agent."
                : "Includes completed T3 turns missing from agent logs. Those turns have no request count or price."
        }
        return t3.supplementedThisWeek
            ? "Includes completed T3 turns missing from agent logs. Their request counts and prices are unknown." : nil
    }
}

/// Selection lives below the aggregation boundary. Inspecting a day changes
/// the matching table column, while the two period totals stay in view.
private struct OverviewDashboard: View {
    let usage: OverviewUsage
    let clientNote: String?
    let showAgent: (UsageProvider) -> Void
    @State private var inspected: Date?
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate

    private var measure: UsageMeasure { usage.measure }
    private var day: Date { inspected ?? usage.today }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: AppSpacing.md) {
                    HStack(alignment: .top, spacing: AppSpacing.md) {
                        metric("Today", value: usage.todayValue, totals: usage.todayUsage)
                        metric("Last 7 days", value: usage.weekValue, totals: usage.weekUsage)
                    }
                    if usage.points.contains(where: { $0.value > 0 }) {
                        UsageChart(points: usage.points, measure: measure, scale: .daily,
                                   title: "Daily \(measure.title.lowercased()) by agent for the last seven days",
                                   onInspect: { inspected = $0 })
                            .frame(height: min(360, max(124, geometry.size.height - 300)))
                    } else {
                        Text(usage.weekValue == nil ? "No recorded \(measure.title.lowercased()) for this week." :
                            "No \(measure.title.lowercased()) in the last seven days.")
                            .foregroundStyle(.secondary)
                    }
                    Divider()
                    breakdown
                    if measure == .apiEquivalentCost {
                        note("Only priced usage is included. API estimates are separate from subscription charges.")
                    } else if measure == .sessions {
                        note("A chat active on more than one day counts once each day.")
                    } else if usage.agents.contains(where: { !$0.unavailable.isEmpty }) {
                        note("Some earlier records are missing request counts.")
                    }
                    if usage.partial { note("Some local history is still incomplete.") }
                    if let clientNote { note(clientNote) }
                }
                .padding(.horizontal, AppSpacing.md)
                .padding(.top, AppSpacing.sm)
                .padding(.bottom, AppSpacing.sm)
            }
        }
        .onChange(of: measure) { inspected = nil }
        .onChange(of: usage.today) { inspected = nil }
    }

    private func metric(_ title: String, value: Double?, totals: OverviewUsage.Totals) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: AppTypeScale.body, weight: .medium))
                .foregroundStyle(AppPalette.muted)
            Text(value.map { measure.format($0) } ?? "—")
                .font(.system(size: 34, weight: .semibold)).tracking(-1).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.6)
                .help(value.map { "\(measure.format($0, exact: true)) \(measure.title.lowercased())" } ?? "Not available")
                .accessibilityLabel(value.map { "\(measure.format($0, exact: true)) \(measure.title.lowercased())" } ?? "Not available")
            HStack(spacing: 5) {
                if measure != .tokens { Text("\(totals.tokens.compactTokenString) tokens") }
                if measure != .requests && measure != .apiEquivalentCost {
                    if measure != .tokens { Text("·") }
                    Text(totals.missingRequests && totals.requests == 0 ? "Requests unknown"
                         : "\(totals.requests.formatted())\(totals.missingRequests ? "+" : "") \(totals.requests == 1 ? "request" : "requests")")
                }
                if measure != .sessions {
                    Text("·")
                    Text("\(totals.sessions.formatted()) \(totals.sessions == 1 ? "session" : "sessions")")
                }
            }
            .lineLimit(1).minimumScaleFactor(0.83)
            .font(.system(size: AppTypeScale.caption)).foregroundStyle(AppPalette.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var breakdown: some View {
        VStack(spacing: 0) {
            HStack(spacing: AppSpacing.xs) {
                Text("Local usage").frame(maxWidth: .infinity, alignment: .leading)
                Text(day == usage.today ? "Today" : day.formatted(.dateTime.month(.abbreviated).day()))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                Text("7 days").frame(maxWidth: .infinity, alignment: .trailing)
                Color.clear.frame(width: 12, height: 1)
            }
            .foregroundStyle(AppPalette.muted)
            .font(.system(size: AppTypeScale.caption, weight: .medium))
            .padding(.bottom, AppSpacing.xxs)
            .accessibilityAddTraits(.isHeader)
            ForEach(usage.agents) { agent in
                Button { showAgent(agent.provider) } label: {
                    HStack(spacing: AppSpacing.xs) {
                        HStack(spacing: 7) {
                            if differentiate {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(agent.provider.chartColor)
                                    .overlay { AgentTexture(provider: agent.provider) }
                                    .frame(width: 13, height: 13)
                            } else {
                                Circle().fill(agent.provider.chartColor).frame(width: 9, height: 9)
                            }
                            Text(agent.provider.displayName).lineLimit(1).minimumScaleFactor(0.86)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        amount(agent.value(on: day), exact: inspected != nil)
                        amount(agent.total)
                        Image(systemName: "chevron.right")
                            .font(.system(size: AppTypeScale.micro, weight: .semibold))
                            .foregroundStyle(.secondary).frame(width: 12)
                    }
                    .font(.system(size: AppTypeScale.body, weight: .medium))
                    .frame(height: 38)
                    .contentShape(Rectangle())
                }
                .buttonStyle(SessionButtonStyle())
                .help("Open \(agent.provider.displayName) activity")
                .accessibilityLabel(agent.provider.displayName)
                .accessibilityValue("\(day.formatted(date: .abbreviated, time: .omitted)), \(exact(agent.value(on: day))), last seven days, \(exact(agent.total))")
                .accessibilityHint("Opens this agent’s activity.")
            }
        }
    }

    private func amount(_ value: Double?, exact showExact: Bool = false) -> some View {
        Text(value.map { measure.format($0, exact: showExact) } ?? "—")
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .help(exact(value))
    }

    private func exact(_ value: Double?) -> String {
        value.map { "\(measure.format($0, exact: true)) \(measure.title.lowercased())" } ?? "Not available"
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: AppTypeScale.caption)).foregroundStyle(AppPalette.muted)
            .fixedSize(horizontal: false, vertical: true)
    }
}
