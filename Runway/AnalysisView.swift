import SwiftUI

/// Resolve source, range and granularity once for the entire Trends page. In
/// particular, a missing account day is not evidence of zero usage.
struct UsageTrend {
    let summary: PeriodUsageSummary
    let points: [AnalysisChartPoint]
    let scale: UsagePlotScale
    let isAccount: Bool
    let pending: Bool
    let total: Double
    let costAvailable: Bool
    let hasMissingRequests: Bool
    let comparison: Double?

    var requestLabel: String {
        if !hasMissingRequests { return summary.requestCount.formatted() }
        return summary.requestCount == 0 ? "—" : "\(summary.requestCount.formatted())+"
    }

    func isAvailable(_ measure: UsageMeasure) -> Bool {
        switch measure {
        case .apiEquivalentCost: costAvailable
        case .requests: !hasMissingRequests || summary.requestCount > 0
        case .tokens, .sessions: true
        }
    }

    init(snapshot: CodexUsageSnapshot, selection: AnalysisSelection, calendar: Calendar = .current, now: Date = .now) {
        let custom = selection.usesCustomDates
        let period = selection.period
        let measure = selection.measure
        let local = custom
            ? snapshot.summary(from: selection.startDate, through: selection.endDate, calendar: calendar, now: now)
            : snapshot.summary(for: period, calendar: calendar, now: now)
        summary = local
        let account = custom ? nil : snapshot.accountDays(for: period, calendar: calendar, now: now)
        let lifetime = !custom && period == .lifetime
        let tokens = account.map { days in days.reduce(0) { $0 + $1.tokens } }
            ?? (lifetime ? snapshot.accountLifetimeTokens : nil)
        let usingAccount = measure == .tokens && tokens != nil
        isAccount = usingAccount
        pending = measure == .tokens && !custom && snapshot.accountUsageIsPending(for: period, calendar: calendar, now: now)
        let value = measure == .tokens ? Double(tokens ?? local.usage.total) : local.value(for: measure)
        total = value
        costAvailable = local.estimatedCostUSD > 0 || !local.usage.hasUsage
            || local.topModel?.availableCostEstimateUSD != nil

        hasMissingRequests = local.days.contains { $0.reportedValue(for: .requests) == nil }
            && !(lifetime && snapshot.turnCount != nil)

        let today = calendar.startOfDay(for: now)
        let start: Date
        let end = custom ? min(today, calendar.startOfDay(for: selection.endDate)) : today
        if custom {
            start = calendar.startOfDay(for: selection.startDate)
        } else {
            start = switch period {
            case .today: today
            case .sevenDays: calendar.date(byAdding: .day, value: -6, to: today) ?? today
            case .month: calendar.dateInterval(of: .month, for: today)?.start ?? today
            case .lifetime: (usingAccount ? account?.map(\.date).min() : local.days.first?.date) ?? today
            }
        }
        let span = calendar.dateComponents([.day], from: start, to: end).day ?? 0
        // Keep the plotted units meaningful even when the year field is edited
        // one digit at a time. Never allocate a bar for every day of a century.
        if span > 30 * 366 { scale = .yearly }
        else if span > 3 * 366 { scale = .monthly }
        else if lifetime || span >= 90 { scale = .weekly }
        else { scale = .daily }
        let buckets = usingAccount
            ? (account ?? []).map { AnalysisChartPoint(date: $0.date, value: Double($0.tokens)) }
            : local.days.map { day in
                let amount = day.reportedValue(for: measure)
                return AnalysisChartPoint(date: day.date, value: amount ?? 0, reported: amount != nil)
            }
        if buckets.isEmpty || start > end || (measure == .apiEquivalentCost && !costAvailable) {
            points = []
        } else {
            points = AnalysisChartData.filled(buckets, over: start...end, calendar: calendar,
                                               unit: scale.calendarUnit, missingIsZero: !usingAccount)
        }

        // A comparison must use the same measure, source and number of calendar days.
        let completeLocal = !local.hasPartialLegacyCoverage && snapshot.sourceReadPending != true
            && snapshot.sourceCoverage?.isPartial != true && buckets.allSatisfy(\.reported)
        if period == .sevenDays, !custom, !pending, usingAccount || completeLocal,
           let priorStart = calendar.date(byAdding: .day, value: -7, to: start),
           let priorEnd = calendar.date(byAdding: .day, value: -1, to: start) {
            let prior: Double?
            if usingAccount {
                let days = (snapshot.accountDays(for: .lifetime, calendar: calendar, now: now) ?? [])
                    .filter { $0.date >= priorStart && $0.date < start }
                let complete = Set(days.map { calendar.startOfDay(for: $0.date) }).count == 7
                    && points.allSatisfy(\.reported)
                prior = complete ? Double(days.reduce(0) { $0 + $1.tokens }) : nil
            } else {
                let previous = snapshot.summary(from: priorStart, through: priorEnd, calendar: calendar, now: now)
                let missing = previous.hasPartialLegacyCoverage || previous.days.contains { $0.reportedValue(for: measure) == nil }
                prior = missing ? nil : previous.value(for: measure)
            }
            comparison = prior.flatMap { $0 > 0 ? (value - $0) / $0 : nil }
        } else {
            comparison = nil
        }
    }
}

struct AnalysisView: View {
    var snapshot: CodexUsageSnapshot
    var health: SnapshotHealth
    @Binding var selection: AnalysisSelection

    private var periodBinding: Binding<UsagePeriod?> {
        Binding(get: { selection.usesCustomDates ? nil : selection.period }, set: {
            selection.usesCustomDates = $0 == nil
            if let period = $0 { selection.period = period }
        })
    }

    var body: some View {
        let trend = UsageTrend(snapshot: snapshot, selection: selection)
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: AppSpacing.md) {
                    periodControls
                    headline(trend)
                    if trend.points.count > 1, trend.points.contains(where: { $0.value > 0 }) {
                        UsageChart(points: trend.points, measure: selection.measure, scale: trend.scale,
                                   title: "\(selection.measure.title), \(selection.usesCustomDates ? "custom dates" : selection.period.title)")
                            .frame(height: min(340, max(134, geometry.size.height - 286)))
                    } else {
                        singlePeriod(trend)
                    }
                    Divider()
                    localSummary(trend)
                    details(trend.summary)
                }
                .padding(.top, AppSpacing.xs)
                .padding(.horizontal, AppSpacing.md)
                .padding(.bottom, AppSpacing.md)
            }
        }
    }

    private var periodControls: some View {
        VStack(spacing: AppSpacing.xs) {
            Picker("Period", selection: periodBinding) {
                ForEach(UsagePeriod.allCases) { period in
                    Text(period.title).tag(Optional(period))
                }
                Text("Custom").tag(nil as UsagePeriod?)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Period")
            if selection.usesCustomDates {
                HStack(spacing: AppSpacing.sm) {
                    DatePicker("From", selection: $selection.startDate, in: ...selection.endDate, displayedComponents: .date)
                    DatePicker("To", selection: $selection.endDate, in: selection.startDate...max(selection.startDate, Date()), displayedComponents: .date)
                }
                .datePickerStyle(.field)
                .font(.system(size: AppTypeScale.label))
            }
        }
    }

    private func headline(_ trend: UsageTrend) -> some View {
        let measure = selection.measure
        let available = trend.isAvailable(measure)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: AppSpacing.xs) {
                Text(available ? measure.format(trend.total) : "—")
                    .font(.system(size: 32, weight: .semibold)).tracking(-0.8).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.65)
                    .help(available ? measure.format(trend.total, exact: true) : "No readings available")
                    .accessibilityLabel(available ? measure.format(trend.total, exact: true) : "Unavailable")
                Picker("Measure", selection: $selection.measure) {
                    ForEach(UsageMeasure.allCases) { item in Text(item.title).tag(item) }
                }
                .labelsHidden().fixedSize()
                .pickerStyle(.menu)
                .accessibilityLabel("Measure")
                Spacer(minLength: 0)
                if let comparison = trend.comparison, available {
                    Text(comparison.formatted(.percent.sign(strategy: .always(includingZero: false)).precision(.fractionLength(0))))
                        .fontWeight(.medium).monospacedDigit()
                        .help("Change from the previous seven days")
                        .accessibilityLabel("\(comparison.formatted(.percent)) change from the previous seven days")
                }
            }
            HStack(spacing: AppSpacing.xs) {
                Text(trend.isAccount ? "Codex account" : "Local \(snapshot.provider.displayName) usage")
                Spacer(minLength: 0)
                if trend.comparison != nil, available { Text("vs. prior 7 days") }
            }
            .font(.system(size: AppTypeScale.caption, weight: .medium))
            .foregroundStyle(AppPalette.muted)
            if trend.pending {
                notice(trend.isAccount ? "Today’s account usage is pending" : "Account usage pending · Showing local sessions")
            }
            if trend.summary.hasPartialLegacyCoverage || snapshot.sourceCoverage?.isPartial == true || snapshot.sourceReadPending == true {
                notice("Some local history is incomplete")
            }
            if measure == .apiEquivalentCost && available {
                notice("Estimate at API rates for priced models. Subscription charges are separate.")
            } else if measure == .requests && trend.hasMissingRequests && available {
                notice("Some request counts are missing. Only reported requests are included.")
            } else if measure == .sessions && !selection.usesCustomDates && selection.period == .lifetime {
                notice("The total counts distinct sessions. The graph counts each chat once per active day.")
            }
        }
    }

    private func notice(_ text: String) -> some View {
        Label(text, systemImage: "info.circle")
            .font(.system(size: AppTypeScale.caption))
            .foregroundStyle(AppPalette.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func singlePeriod(_ trend: UsageTrend) -> some View {
        if trend.points.count == 1, let point = trend.points.first, point.value > 0 {
            let date = trend.scale.label(point)
            LabeledContent(date) {
                Text(selection.measure.format(point.value, exact: true)).monospacedDigit()
            }
            .font(.system(size: AppTypeScale.label, weight: .medium))
            .foregroundStyle(AppPalette.muted)
        } else if trend.isAccount && trend.points.isEmpty {
            notice("The account total is available without daily history.")
        } else if selection.measure == .apiEquivalentCost && !trend.costAvailable {
            notice("No API rate is available for the models used in this period.")
        } else if selection.measure == .requests && !trend.isAvailable(.requests) {
            notice("Request counts are unavailable for this period.")
        } else if trend.total > 0 {
            notice("There are no daily readings for this total.")
        } else {
            notice(snapshot.hasUsage ? "No \(selection.measure.title.lowercased()) recorded for this period." : health.detail)
        }
    }

    private func localSummary(_ trend: UsageTrend) -> some View {
        let summary = trend.summary
        return VStack(alignment: .leading, spacing: AppSpacing.sm) {
            if trend.isAccount {
                Text("Local activity")
                    .font(.system(size: AppTypeScale.body, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
            }
            HStack(alignment: .top, spacing: AppSpacing.sm) {
                if selection.measure != .tokens {
                    WorkspaceStat(title: "Tokens", value: summary.usage.total.compactTokenString)
                }
                if selection.measure != .sessions {
                    WorkspaceStat(title: "Sessions", value: summary.sessionCount.formatted())
                }
                if selection.measure != .requests {
                    WorkspaceStat(title: "Requests", value: trend.requestLabel)
                }
                if selection.measure != .apiEquivalentCost {
                    WorkspaceStat(title: "API estimate", value: trend.costAvailable ? UsageMeasure.apiEquivalentCost.format(summary.estimatedCostUSD) : "—")
                        .help("Local usage at recorded API rates. Subscription charges are separate.")
                }
            }
            if let model = summary.topModel, summary.usage.total > 0 {
                let share = Double(model.usage.total) / Double(summary.usage.total)
                dataRow("Top model", "\(ModelPricingCatalog.displayName(for: model.model)) · \(share.formatted(.percent.precision(.fractionLength(0))))")
            }
            if let saved = savings(summary) {
                dataRow("Headroom saved", "\(saved.compactTokenString) tokens")
            }
        }
    }

    private func savings(_ summary: PeriodUsageSummary) -> Int? {
        guard selection.usesCustomDates else { return snapshot.headroomTokensSaved(for: selection.period) }
        let values = summary.days.compactMap(\.headroomSaved)
        return values.isEmpty ? nil : values.reduce(0, +)
    }

    private func details(_ summary: PeriodUsageSummary) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.sm) {
            DisclosureGroup("Local token breakdown") {
                VStack(spacing: AppSpacing.xs) {
                    dataRow("Input", summary.usage.input.formatted())
                    dataRow("Cached input", summary.usage.cachedInput.formatted())
                    dataRow("Output", summary.usage.output.formatted())
                    dataRow("Reasoning output", summary.usage.reasoningOutput.formatted())
                    if let unpriced = snapshot.unpricedTokens, unpriced > 0 {
                        dataRow("Unpriced lifetime tokens", unpriced.formatted())
                    }
                }.padding(.top, AppSpacing.xs)
            }
            if let headroom = snapshot.headroom, headroom.isAvailable {
                DisclosureGroup("Headroom savings") {
                    VStack(spacing: AppSpacing.xs) {
                        dataRow("Today", headroom.todayTokensSaved.compactTokenString)
                        dataRow("7 days", headroom.last7DaysTokensSaved.compactTokenString)
                        dataRow(headroom.trackedPeriodLabel, headroom.lifetimeTokensSaved.compactTokenString)
                        dataRow("Requests compressed", headroom.lifetimeRequests.formatted())
                        dataRow("\(headroom.trackedPeriodLabel) API estimate avoided", headroom.costSavedUSD.compactCurrencyString)
                    }.padding(.top, AppSpacing.xs)
                }
            }
            if snapshot.hasUsage {
                DisclosureGroup("Streaks and records") {
                    VStack(spacing: AppSpacing.xs) {
                        dataRow("Current streak", "\(snapshot.currentStreak) days")
                        dataRow("Longest streak", "\(snapshot.longestStreak) days")
                        if let peak = snapshot.peakDay {
                            dataRow("Peak day", "\(peak.usage.total.compactTokenString) · \(peak.date.formatted(date: .abbreviated, time: .omitted))")
                        }
                    }.padding(.top, AppSpacing.xs)
                }
            }
            if let limits = snapshot.rateLimits, limits.showsFiveHour || limits.weekly != nil || !limits.history.isEmpty {
                DisclosureGroup("Allowance and history") {
                    VStack(alignment: .leading, spacing: AppSpacing.sm) {
                        if limits.showsFiveHour || limits.weekly != nil {
                            AllowanceSummary(limits: limits)
                            if limits.preferredWindow?.isCurrent() == true { dataRow("Pace", limits.pace.label) }
                            if let reset = limits.nearestReset, reset.isCurrent() { dataRow("Next reset", reset.resetText()) }
                        }
                        LimitHistoryChart(history: limits.history, showsFiveHour: limits.showsFiveHour)
                    }.padding(.top, AppSpacing.xs)
                }
            }
        }
        .font(.system(size: AppTypeScale.label, weight: .medium))
    }

    private func dataRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: AppSpacing.xs) {
            Text(title).foregroundStyle(AppPalette.muted)
            Spacer(minLength: 0)
            Text(value).monospacedDigit().textSelection(.enabled).multilineTextAlignment(.trailing)
        }
        .font(.system(size: AppTypeScale.label))
    }
}

enum AnalysisChartData {
    /// Use calendar boundaries so a daylight-saving change does not drop or duplicate a day.
    static func filled(_ points: [AnalysisChartPoint], over range: ClosedRange<Date>,
                       calendar: Calendar = .current, unit: Calendar.Component = .day,
                       missingIsZero: Bool = true) -> [AnalysisChartPoint] {
        func start(_ date: Date) -> Date {
            calendar.dateInterval(of: unit, for: date)?.start ?? calendar.startOfDay(for: date)
        }
        let grouped = Dictionary(grouping: points) { start($0.date) }
        var date = start(range.lowerBound)
        let last = start(range.upperBound)
        var result: [AnalysisChartPoint] = []
        while date <= last {
            guard let next = calendar.date(byAdding: unit, value: 1, to: date), next > date else { break }
            let readings = grouped[date] ?? []
            let amount = readings.lazy.filter(\.reported).reduce(0) { $0 + $1.value }
            // Distinguish empty local days from readings with a missing metric.
            let reported = readings.isEmpty ? missingIsZero : amount > 0 || readings.allSatisfy(\.reported)
            result.append(AnalysisChartPoint(date: date, value: amount, end: next, reported: reported))
            date = next
        }
        return result
    }
}

extension DailyUsage {
    func reportedValue(for measure: UsageMeasure) -> Double? {
        switch measure {
        case .tokens: Double(usage.total)
        case .apiEquivalentCost:
            if usage.hasUsage && (estimatedCostMicros ?? 0) == 0 { nil }
            else { Double(estimatedCostMicros ?? 0) / 1_000_000 }
        case .sessions: Double(sessions)
        case .requests:
            if usage.hasUsage && turns == nil { nil }
            else { Double(turns ?? 0) }
        }
    }
}

extension UsagePeriod {
    var title: String {
        switch self {
        case .today: "Today"
        case .sevenDays: "7 Days"
        case .month: "This Month"
        case .lifetime: "Lifetime"
        }
    }
}

extension UsageMeasure {
    var title: String {
        switch self {
        case .tokens: "Tokens"
        case .apiEquivalentCost: "API estimate"
        case .sessions: "Sessions"
        case .requests: "Requests"
        }
    }
}
