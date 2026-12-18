import SwiftUI

extension AllowanceForecast {
    var headline: String {
        switch outlook {
        case .waiting: "Learning your pace"
        case .stale: "Needs a fresh reading"
        case .inconsistent: "Waiting for consistent readings"
        case .expired: "Waiting for the new window"
        case .exhausted: "Allowance used up"
        case .steady: "No measurable change"
        case .throughReset(let remaining): "About \(remaining.compactPercentString) left at reset"
        case .beforeReset(let date): "May run out \(Self.time(date))"
        }
    }

    var detail: String {
        switch outlook {
        case .waiting:
            return "Needs 3 readings over 10 min." + budgetText
        case .stale:
            return "Last read \(Self.time(window.observedAt)). Refresh for an updated allowance."
        case .inconsistent:
            return "Recent readings disagree. Runway will check again as the agent updates."
        case .expired:
            return "The previous window ended \(Self.time(window.resetsAt))."
        case .exhausted:
            return "The latest reading shows no allowance left."
        case .steady:
            return "Usage stayed level for \(Int(span / 60)) min." + budgetText
        case .throughReset, .beforeReset:
            let rate = (pointsPerHour ?? 0).formatted(.number.precision(.fractionLength(0...1)))
            return "Pace over \(Int(span / 60)) min · \(rate) percentage points per hour"
        }
    }

    private var budgetText: String {
        guard let budget else { return "" }
        let value = budget.points < 0.1 ? "<0.1" : budget.points.formatted(.number.precision(.fractionLength(0...1)))
        return " Budget until reset ≈ \(value) points per \(budget.daily ? "day" : "hour")."
    }

    static func time(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }
}

/// Only invalidate the presentation when a reading ages out, its projected
/// exhaustion passes, or the provider resets. No polling or network traffic.
struct AllowanceClock<Content: View>: View {
    let limits: CodexRateLimits
    @ViewBuilder let content: ([AllowanceForecast]) -> Content

    var body: some View {
        let now = Date.now
        let changes = limits.forecasts(at: now).flatMap(\.deadlines).filter { $0 > now }.sorted()
        TimelineView(.explicit([now] + changes)) { context in
            content(limits.forecasts(at: max(context.date, .now)))
        }
    }
}

struct ForecastView: View {
    let snapshots: [UsageProvider: CodexUsageSnapshot]
    let t3: T3Usage
    let refresh: () -> Void
    @Binding var t3Only: Bool

    private var agents: [UsageProvider] {
        UsageProvider.allCases.filter { provider in
            if t3.days[provider]?.isEmpty == false { return true }
            guard let snapshot = snapshots[provider], snapshot.provider == provider else { return false }
            return snapshot.hasUsage || snapshot.rateLimits?.preferredWindow != nil
        }
    }

    var body: some View {
        if agents.isEmpty {
            ContentUnavailableView {
                Label("Waiting for usage", systemImage: "chart.line.uptrend.xyaxis")
            } description: {
                Text("Runway estimates tokens from local history and allowance from account readings.")
            } actions: {
                Button("Refresh agents", action: refresh)
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: AppSpacing.sm) {
                    allowance
                    Divider()
                    tokenForecast
                }
                .padding(.horizontal, AppSpacing.md)
                .padding(.vertical, AppSpacing.sm)
            }
        }
    }

    private var allowance: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            Text("Will it last until reset?")
                .font(.system(size: AppTypeScale.pageTitle, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            let reporting = agents.filter { snapshots[$0]?.rateLimits?.preferredWindow != nil }
            if reporting.isEmpty {
                note("No allowance readings yet. Codex needs a signed-in account. Claude Code can report limits through its optional status line.")
            } else {
                ForEach(reporting) { provider in
                    if let limits = snapshots[provider]?.rateLimits {
                        AllowanceClock(limits: limits) { forecasts in
                            ForEach(forecasts, id: \.window.windowMinutes) { forecast in
                                allowanceRow(forecast, provider: provider)
                            }
                        }
                    }
                }
                if agents.contains(.claude) && !reporting.contains(.claude) {
                    note("Claude Code has no allowance readings from its status line yet.")
                }
            }
        }
    }

    private func allowanceRow(_ forecast: AllowanceForecast, provider: UsageProvider) -> some View {
        let window = forecast.window
        let display = forecast.outlook != .inconsistent && forecast.outlook != .expired
        let isStale = forecast.outlook == .stale
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(provider.displayName).fontWeight(.semibold)
                Text(window.windowMinutes == 300 ? "· 5-hour" : "· Weekly")
                    .foregroundStyle(AppPalette.muted)
                Spacer(minLength: 4)
                if display {
                    Text("\(window.remainingPercent.compactPercentString) \(isStale ? "last read" : "left")")
                        .fontWeight(.medium).monospacedDigit()
                }
            }
            if display {
                FractionBar(fraction: window.remainingPercent / 100, tint: provider.chartColor)
                    .opacity(isStale ? 0.55 : 1)
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    outlook(forecast).fixedSize()
                    Spacer(minLength: 6)
                    reset(forecast).fixedSize()
                }
                VStack(alignment: .leading, spacing: 3) {
                    outlook(forecast)
                    reset(forecast)
                }
            }
            note(forecast.detail)
        }
        .padding(AppSpacing.sm)
        .appGlassPanel()
        .accessibilityElement(children: .combine)
    }

    private func outlook(_ forecast: AllowanceForecast) -> some View {
        HStack(spacing: 4) {
            if case .beforeReset = forecast.outlook {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    .accessibilityHidden(true)
            }
            Text(forecast.headline).fontWeight(.semibold)
        }
    }

    @ViewBuilder private func reset(_ forecast: AllowanceForecast) -> some View {
        if forecast.outlook != .expired && forecast.outlook != .inconsistent {
            Text("Resets \(AllowanceForecast.time(forecast.window.resetsAt))")
                .font(.system(size: AppTypeScale.label))
                .foregroundStyle(AppPalette.muted)
                .help(forecast.window.resetsAt.formatted(date: .complete, time: .shortened))
        }
    }

    private var tokenForecast: some View {
        let now = Date.now
        let filtered = t3Only && t3.status == .connected
        let sources = agents.filter { !filtered || t3.days[$0]?.isEmpty == false }
        let forecasts = sources.compactMap { provider -> (UsageProvider, WeeklyTokenForecast)? in
            let days = t3.activity(for: provider, native: snapshots[provider]?.activityDays ?? [], t3Only: filtered)
            guard let forecast = WeeklyTokenForecast(days: days, now: now) else { return nil }
            return (provider, forecast)
        }
        let peak = forecasts.flatMap { $0.1.weeks }.max() ?? 1
        return VStack(alignment: .leading, spacing: AppSpacing.sm) {
            HStack(alignment: .firstTextBaseline) {
                Text("Next 7 days")
                    .font(.system(size: AppTypeScale.pageTitle, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(Self.interval(now)).font(.system(size: AppTypeScale.label)).foregroundStyle(AppPalette.muted)
                    .lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 4)
                if t3.status == .connected {
                    Picker("Token forecast source", selection: $t3Only) {
                        Text("All activity").tag(false)
                        Text("T3 Code").tag(true)
                    }
                    .labelsHidden().pickerStyle(.menu).frame(width: 102)
                    .help("Filters token estimates. Allowances apply across all apps.")
                }
            }
            if sources.isEmpty { note("No T3 Code sessions in the past four weeks.") }
            if !forecasts.isEmpty {
                HStack(spacing: AppSpacing.xs) {
                    Text("Agent").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Past weeks").frame(width: 78)
                    Text("Est. tokens").frame(maxWidth: .infinity, alignment: .trailing)
                }
                .font(.system(size: AppTypeScale.label, weight: .medium))
                .foregroundStyle(AppPalette.muted)
                ForEach(forecasts, id: \.0) { provider, forecast in
                    tokenRow(provider, forecast: forecast, peak: peak)
                }
                note("Estimates use the median of 3–4 full weeks. Bars run from oldest to newest on the same scale.")
                if filtered {
                    note(t3.hasDirectHistory
                         ? "Includes completed T3 turns where agent logs are missing. Allowances cover all apps."
                         : "Only the token estimate is filtered. Allowances cover all apps.")
                }
                if (filtered && t3.incompleteHistory) || forecasts.contains(where: {
                    snapshots[$0.0]?.sourceCoverage?.isPartial == true || snapshots[$0.0]?.sourceReadPending == true
                }) {
                    note("Some local history is incomplete. These estimates may be low.")
                }
            }
            let learning = sources.filter { agent in !forecasts.contains(where: { $0.0 == agent }) }
            if !learning.isEmpty {
                note("\(learning.map(\.displayName).formatted(.list(type: .and))) · Needs at least three full weeks of recent activity history.")
            }
        }
    }

    private func tokenRow(_ provider: UsageProvider, forecast: WeeklyTokenForecast, peak: Int) -> some View {
        let values = forecast.weeks.map { "\($0.formatted())" }.joined(separator: ", ")
        return HStack(spacing: AppSpacing.xs) {
            Text(provider.displayName).fontWeight(.medium)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(alignment: .bottom, spacing: 5) {
                ForEach(forecast.weeks.indices, id: \.self) { i in
                    let total = forecast.weeks[i]
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(total > 0 ? provider.chartColor : AppPalette.chartTrack)
                        .frame(width: 13, height: max(2, 32 * CGFloat(total) / CGFloat(peak)))
                        .help("\(total.formatted()) tokens · \(forecast.weeks.count - i) weeks ago")
                }
            }
            .frame(width: 78, height: 32, alignment: .bottomTrailing)
            Text("≈\(forecast.expected.compactTokenString)")
                .font(.system(size: AppTypeScale.value, weight: .semibold))
                .lineLimit(1).minimumScaleFactor(0.7).monospacedDigit()
                .frame(maxWidth: .infinity, alignment: .trailing)
                .help("\(forecast.expected.formatted()) estimated tokens")
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(provider.displayName), estimated \(forecast.expected.formatted()) tokens next week. Previous weeks, \(values).")
    }

    private func note(_ value: String) -> some View {
        Text(value).font(.system(size: AppTypeScale.label)).foregroundStyle(AppPalette.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private static func interval(_ now: Date) -> String {
        let calendar = Calendar.current
        let first = calendar.date(byAdding: .day, value: 1, to: now) ?? now
        let last = calendar.date(byAdding: .day, value: 7, to: now) ?? now
        return (first..<last).formatted(.interval.month(.abbreviated).day())
    }
}
