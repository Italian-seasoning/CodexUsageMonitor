import Charts
import AppKit
import SwiftUI

struct AllowanceSummary: View {
    var limits: CodexRateLimits

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text("Remaining allowance")
                    .font(.system(size: AppTypeScale.body, weight: .semibold))
                Spacer(minLength: 4)
                if let date = limits.preferredWindow?.observedAt {
                    let style: Date.FormatStyle.DateStyle = Calendar.current.isDateInToday(date) ? .omitted : .abbreviated
                    Text("Read \(date.formatted(date: style, time: .shortened))")
                        .font(.system(size: AppTypeScale.caption))
                        .monospacedDigit().foregroundStyle(.secondary)
                        .help(date.formatted(date: .abbreviated, time: .shortened))
                }
            }
            AllowanceClock(limits: limits) { forecasts in
                HStack(alignment: .top, spacing: AppSpacing.lg) {
                    ForEach(forecasts, id: \.window.windowMinutes) { forecast in
                        meter(forecast)
                    }
                }
            }
        }
        .padding(AppSpacing.sm)
        .appGlassPanel()
    }

    private func meter(_ forecast: AllowanceForecast) -> some View {
        let window = forecast.window
        let title = window.windowMinutes == 300 ? "5-hour" : "Weekly"
        let current = window.isCurrent() && forecast.outlook != .inconsistent
        let remaining = window.remainingPercent
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(title).foregroundStyle(AppPalette.muted)
                Spacer(minLength: 0)
                Text(current ? remaining.compactPercentString : "—")
                    .font(.system(size: 17, weight: .semibold))
                    .monospacedDigit()
            }
            FractionBar(fraction: current ? remaining / 100 : 0, tint: AppPalette.chartAccent)
            if current {
                let reset = window.resetsAt.formatted(.dateTime.weekday(.abbreviated).hour().minute())
                Text("Resets \(reset)")
                    .help(window.resetsAt.formatted(date: .complete, time: .shortened))
                if forecast.outlook != .stale, let rate = limits.consumptionPer15Minutes(for: window) {
                    Text("≈\(rate.formatted(.number.precision(.fractionLength(1)))) pts / 15 min")
                        .help("Estimated percentage points consumed per 15 minutes")
                }
                switch forecast.outlook {
                case .beforeReset, .throughReset, .exhausted:
                    Text(forecast.headline).fontWeight(.semibold)
                        .foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                        .help(forecast.detail)
                default:
                    EmptyView()
                }
            } else {
                Text("Awaiting refresh")
            }
        }
        .font(.system(size: AppTypeScale.caption))
        .foregroundStyle(AppPalette.muted)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// Claude can report both windows at the same timestamp. Keep each series
/// independent and drop invalid samples before plotting remaining percentages.
struct AllowanceHistory {
    let short: [AnalysisChartPoint]
    let weekly: [AnalysisChartPoint]
    let readings: [AnalysisChartPoint]

    init(_ history: [RateLimitHistoryPoint], showsFiveHour: Bool) {
        func series(_ key: KeyPath<RateLimitHistoryPoint, Double?>) -> [AnalysisChartPoint] {
            var readings: [Date: Double] = [:]
            for point in history {
                guard let value = point[keyPath: key], (0...100).contains(value) else { continue }
                readings[point.date] = 100 - value
            }
            return readings.map { AnalysisChartPoint(date: $0.key, value: $0.value) }.sorted { $0.date < $1.date }
        }
        short = showsFiveHour ? series(\.fiveHourUsedPercent) : []
        weekly = series(\.weeklyUsedPercent)
        let times = Set((short + weekly).map(\.date))
        readings = times.sorted().map { AnalysisChartPoint(date: $0, value: 0) }
    }
}

struct LimitHistoryChart: View {
    let history: [RateLimitHistoryPoint]
    var showsFiveHour = true
    @State private var selection = PlotInspection()

    var body: some View {
        let series = AllowanceHistory(history, showsFiveHour: showsFiveHour)
        let readings = series.readings
        let inspection = selection.index.flatMap { readings.indices.contains($0) ? readings[$0].date : nil }
        if let first = readings.first?.date, let last = readings.last?.date, first < last {
            VStack(alignment: .leading, spacing: AppSpacing.xs) {
                HStack(spacing: AppSpacing.md) {
                    if !series.short.isEmpty { key("5-hour", points: series.short, inspection: inspection, dashed: false) }
                    if !series.weekly.isEmpty { key("Weekly", points: series.weekly, inspection: inspection, dashed: !series.short.isEmpty) }
                }
                Chart {
                    marks("5-hour", points: series.short, inspection: inspection, dashed: false)
                    marks("Weekly", points: series.weekly, inspection: inspection, dashed: !series.short.isEmpty)
                    if let inspection {
                        RuleMark(x: .value("Reading", inspection))
                            .foregroundStyle(.primary.opacity(0.45)).accessibilityHidden(true)
                    }
                }
                .chartYScale(domain: 0...100)
                .chartXScale(domain: first...last)
                .chartYAxis {
                    AxisMarks(values: [0.0, 50.0, 100.0]) { tick in
                        AxisGridLine().foregroundStyle(.primary.opacity(0.2))
                        if let percent = tick.as(Double.self) {
                            AxisValueLabel { Text("\(Int(percent))%") }
                                .foregroundStyle(AppPalette.muted)
                        }
                    }
                }
                .chartXAxis(.hidden)
                .chartOverlay { proxy in
                    GeometryReader { geometry in
                        if let frame = proxy.plotFrame.map({ geometry[$0] }) {
                            PlotInput(proxy: proxy, frame: frame, points: readings, inspection: $selection)
                        }
                    }
                }
                .accessibilityLabel("Remaining allowance over time")
                .accessibilityAdjustableAction { direction in
                    selection.move(direction == .increment ? 1 : -1, count: readings.count)
                }
                .frame(height: 105)
                HStack {
                    if let inspection {
                        Text(inspection.formatted(date: .abbreviated, time: .shortened))
                    } else {
                        Text(first.formatted(date: .abbreviated, time: .shortened))
                        Spacer()
                        Text(last.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                .font(.system(size: AppTypeScale.caption)).foregroundStyle(AppPalette.muted)
            }
        } else {
            Text(readings.isEmpty ? "No allowance history yet." : "History will appear after another reading.")
                .font(.system(size: AppTypeScale.caption)).foregroundStyle(.secondary)
        }
    }

    private func style(_ dashed: Bool) -> StrokeStyle {
        StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round, dash: dashed ? [5, 4] : [])
    }

    private func key(_ title: String, points: [AnalysisChartPoint], inspection: Date?, dashed: Bool) -> some View {
        let value = inspection.map { date in points.first { $0.date == date }?.value } ?? points.last?.value
        return HStack(spacing: 5) {
            Path { path in
                path.move(to: .init(x: 1, y: 3))
                path.addLine(to: .init(x: 23, y: 3))
            }
            .stroke(dashed ? Color.primary : AppPalette.chartAccent, style: style(dashed))
            .frame(width: 24, height: 6).accessibilityHidden(true)
            Text(title)
            Text(value?.compactPercentString ?? "—").monospacedDigit()
        }
        .font(.system(size: AppTypeScale.label))
        .accessibilityElement(children: .combine)
    }

    @ChartContentBuilder
    private func marks(_ title: String, points: [AnalysisChartPoint], inspection: Date?, dashed: Bool) -> some ChartContent {
        ForEach(points) { point in
            LineMark(x: .value("Time", point.date), y: .value("Remaining", point.value),
                     series: .value("Window", title))
                .foregroundStyle(dashed ? Color.primary : AppPalette.chartAccent)
                .lineStyle(style(dashed))
                .accessibilityLabel("\(title) · \(point.date.formatted(date: .abbreviated, time: .shortened))")
                .accessibilityValue("\(point.value.compactPercentString) remaining")
            if points.count == 1 || point.date == inspection {
                PointMark(x: .value("Time", point.date), y: .value("Remaining", point.value))
                    .foregroundStyle(dashed ? Color.primary : AppPalette.chartAccent)
                    .accessibilityHidden(true)
            }
        }
    }
}

struct LimitPreferencesView: View {
    var showsMonitoring = true
    var showsNotifications = true
    @EnvironmentObject private var settingsModel: CodexUsageSettingsModel
    @State private var phoneTopicURL: String?
    @State private var phoneTestStatus: String?

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            if showsMonitoring {
            Text("Codex updates while ChatGPT, Codex or T3 Code is open. Claude Code and OpenCode update as they write.")
                .font(.system(size: AppTypeScale.micro))
                .foregroundStyle(.secondary)

            LabeledContent("Menu bar") {
                Picker("Menu bar", selection: $settingsModel.settings.menuBarDisplayMode) {
                    ForEach(MenuBarDisplayMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .labelsHidden()
                .frame(width: 150)
            }
            if settingsModel.settings.menuBarDisplayMode == .hidden {
                Text("Reopen Runway to show the menu bar item again.")
                    .font(.system(size: AppTypeScale.micro))
                    .foregroundStyle(.secondary)
            }

            LabeledContent("Show app in") {
                Picker("Show app in", selection: $settingsModel.settings.appPresence) {
                    ForEach(AppPresenceMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .labelsHidden()
                .frame(width: 150)
                .onChange(of: settingsModel.settings.appPresence) { _, value in
                    AppPresenceMode.apply(value)
                }
            }

            }
            if showsNotifications {
            DisclosureGroup("Notifications") {
                VStack(alignment: .leading, spacing: AppSpacing.xs) {
            Toggle("Desktop reset and limit alerts", isOn: $settingsModel.settings.notificationsEnabled)
                .onChange(of: settingsModel.settings.notificationsEnabled) { _, enabled in
                    guard enabled else {
                        LimitNotificationManager.cancelScheduledResets()
                        return
                    }
                    Task {
                        if !(await LimitNotificationManager.requestAuthorization()) {
                            settingsModel.settings.notificationsEnabled = false
                        }
                    }
                }

            if settingsModel.settings.notificationsEnabled {
                LabeledContent("Warning") {
                    Picker("Warning", selection: $settingsModel.settings.warningThreshold) {
                        ForEach([60, 70, 80], id: \.self) { Text("\($0)%").tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 76)
                }
                LabeledContent("Critical") {
                    Picker("Critical", selection: $settingsModel.settings.criticalThreshold) {
                        ForEach([85, 90, 95], id: \.self) { Text("\($0)%").tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 76)
                }
            }

            Divider()
            if CodexUsageSnapshotStore.load()?.rateLimits?.showsFiveHour == true {
            Toggle("iPhone 5-hour reset alerts", isOn: $settingsModel.settings.phoneNotificationsEnabled)
                .onChange(of: settingsModel.settings.phoneNotificationsEnabled) { _, enabled in
                    if enabled {
                        phoneTopicURL = PhoneResetNotificationManager.ensureTopic().map { "https://ntfy.sh/\($0)" }
                    } else {
                        Task { await PhoneResetNotificationManager.cancelScheduled() }
                    }
                }

            if settingsModel.settings.phoneNotificationsEnabled {
                Text("Automatic reset alerts require Runway to be open alongside ChatGPT, Codex or T3 Code. Install ntfy on your iPhone, then subscribe to this private topic. The topic is stored in Keychain.")
                    .font(.system(size: AppTypeScale.micro))
                    .foregroundStyle(.secondary)
                if let phoneTopicURL {
                    Text(phoneTopicURL)
                        .font(.system(size: AppTypeScale.micro, design: .monospaced))
                        .textSelection(.enabled)
                    HStack {
                        Button("Copy topic URL") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(phoneTopicURL, forType: .string)
                        }
                        Button("Send phone test") {
                            phoneTestStatus = "Sending…"
                            Task {
                                phoneTestStatus = await PhoneResetNotificationManager.sendTest()
                                    ? "Sent"
                                    : "Could not send"
                            }
                        }
                        if let phoneTestStatus {
                            Text(phoneTestStatus)
                                .font(.system(size: AppTypeScale.micro))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.link)
                } else {
                    Button("Unlock saved phone topic") {
                        phoneTopicURL = PhoneResetNotificationManager.unlockTopicURL()
                        if phoneTopicURL == nil { phoneTestStatus = "Topic could not be unlocked." }
                    }
                    .buttonStyle(.link)
                    Text(phoneTestStatus ?? "The saved topic stays locked until you choose to unlock it.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            }
                }.padding(.top, AppSpacing.xs)
            }
            }
        }
        .onAppear {
            if settingsModel.settings.phoneNotificationsEnabled {
                phoneTopicURL = PhoneResetNotificationManager.topicURL
            }
        }
    }
}
