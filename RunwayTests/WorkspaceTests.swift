import AppKit
import SwiftUI
import Testing
@testable import Runway

@Suite("Floating navigation")
struct NavigationTests {
    @Test("Home takes ⌘0 without moving the six existing destinations")
    func shortcuts() {
        #expect(AppSection.allCases == [.overview, .analysis, .history, .sessions, .models, .widgets, .settings])
        #expect(SidebarGesture.hoverDelay > .zero)
    }

    @Test("The glow stays near the glass edge, follows the floating control and clears on exit")
    func glow() {
        let glow = CursorLight()
        let edge = WorkspaceLayout.edge
        glow.follow(CGPoint(x: edge + 90, y: 320), open: false)
        #expect(glow.strength == 0)
        glow.follow(CGPoint(x: edge + 28, y: 310), open: false)
        #expect(glow.position == CGPoint(x: edge, y: 310))
        #expect(glow.strength > 0 && glow.strength < 1)
        glow.follow(CGPoint(x: 39, y: 214), open: true)
        #expect(glow.position == CGPoint(x: 39, y: 214))
        #expect(glow.strength == 1)
        glow.follow(nil, open: false)
        #expect(glow.strength == 0)
    }

    @Test("Agent colors keep the same meaning when the dark theme changes")
    func colors() {
        for theme in AppTheme.allCases {
            let colors = UsageProvider.allCases.map { theme.agentColor($0) }
            #expect(Set(colors).count == UsageProvider.allCases.count)
            if theme.colorScheme == .dark {
                #expect(colors == UsageProvider.allCases.map { AppTheme.rain.agentColor($0) })
            }
        }
    }

    @Test("The glass stretches from the left, separates and never moves the page")
    func liquidOutline() {
        for size in [WorkspaceLayout.minimum, WorkspaceLayout.initial, CGSize(width: 860, height: 720)] {
            let rect = CGRect(origin: .zero, size: size)
            let page = WorkspaceLayout.page(in: rect)
            let rail = WorkspaceLayout.rail(in: size)
            let anchor = rect.midY
            let closed = WorkspaceOutline(progress: 0, anchor: anchor).path(in: rect)
            let pulled = WorkspaceOutline(progress: WorkspaceOutline.pullLimit, anchor: anchor).path(in: rect)
            let open = WorkspaceOutline(progress: 1, anchor: anchor)
            let gap = CGPoint(x: page.minX - WorkspaceLayout.gap / 2, y: anchor)
            #expect(open.drop(in: rect) == rail)
            #expect(!closed.contains(gap))
            #expect(pulled.contains(gap))
            #expect(!open.path(in: rect).contains(gap))
            #expect(open.path(in: rect).contains(CGPoint(x: rail.midX, y: anchor)))
            for progress in stride(from: 0.0, through: 1.0, by: 0.05) {
                for y in [CGFloat(0), anchor, size.height] {
                    let outline = WorkspaceOutline(progress: progress, anchor: y)
                    let path = outline.path(in: rect)
                    #expect(path.contains(CGPoint(x: page.minX + 1, y: anchor)))
                    #expect(path.contains(CGPoint(x: page.maxX - 1, y: anchor)))
                    #expect(!path.contains(CGPoint(x: rect.maxX - 1, y: anchor)))
                    #expect(path.boundingRect.minY >= page.minY - 0.01)
                    #expect(path.boundingRect.maxY <= page.maxY + 0.01)
                    #expect(path.boundingRect.minX >= WorkspaceLayout.inset)
                }
            }
        }
    }

    @Test("The gap, divider and outer padding never select a nearby destination")
    func hoverTargets() {
        for h: CGFloat in [460, 500, 720] {
            let rail = WorkspaceLayout.rail(in: CGSize(width: 448, height: h))
            var y = rail.minY + 8
            for item in AppSection.allCases {
                if item == .widgets {
                    #expect(WorkspaceLayout.section(at: CGPoint(x: rail.midX, y: y + 6), height: h) == nil)
                    y += 12
                }
                for x in [rail.minX + 1, rail.midX, rail.maxX - 1] {
                    for delta in [CGFloat(0.5), WorkspaceLayout.row / 2, WorkspaceLayout.row - 0.5] {
                        #expect(WorkspaceLayout.section(at: CGPoint(x: x, y: y + delta), height: h) == item)
                    }
                }
                y += WorkspaceLayout.row
            }
            #expect(WorkspaceLayout.section(at: CGPoint(x: rail.midX, y: rail.minY + 2), height: h) == nil)
            #expect(WorkspaceLayout.section(at: CGPoint(x: rail.maxX + 2, y: h / 2), height: h) == nil)
        }
    }

    @Test("Entering from the desktop does nothing, pulling out snaps once, returning dismisses")
    func pointerGesture() {
        var gesture = SidebarGesture()
        func move(_ x: CGFloat, _ height: CGFloat = 250, open: Bool = false) -> SidebarGesture.Action? {
            gesture.pointer(CGPoint(x: x, y: height), height: 500, open: open)
        }
        #expect(move(12) == nil)
        #expect(move(80) == nil)
        #expect(move(68) == .pull(WorkspaceOutline.pullLimit / 2, y: 250))
        #expect(move(95) == .cancel)
        #expect(move(70) == .pull(10 / SidebarGesture.pointerTravel * WorkspaceOutline.pullLimit, y: 250))
        #expect(move(60, 320) == .cancel)
        #expect(move(190) == nil)
        #expect(move(54) == .reveal(y: 250))
        #expect(move(40) == nil)
        gesture.reset(open: true)
        #expect(move(40, open: true) == .highlight(.sessions))
        #expect(move(42, open: true) == nil)
        #expect(move(75, open: true) == .highlight(nil))
        #expect(move(130, open: true) == .dismiss)
        gesture.reset(open: true)
        #expect(move(220, open: true) == nil)
    }

    @MainActor
    @Test("The menu mark renders alone or beside a stable two-line status")
    func menuMark() {
        let mark = CodexMenuBarLabel.statusImage(lines: [], fractions: [], mode: .icon)
        #expect(mark.isTemplate)
        #expect(mark.size == NSSize(width: 18, height: 18))
        #expect(mark.tiffRepresentation != nil)
        for mode in [MenuBarDisplayMode.percentage, .meter, .reset] {
            let image = CodexMenuBarLabel.statusImage(lines: ["5H 100%", "W 0%"], fractions: [1, 0], mode: mode)
            #expect(image.isTemplate)
            #expect(image.size.width > mark.size.width)
            #expect(image.tiffRepresentation != nil)
            let empty = CodexMenuBarLabel.statusImage(lines: ["5H —", "W —"], fractions: [nil, nil], mode: mode)
            #expect(image.size == empty.size)
        }
    }

    @Test("Agent swipes lock vertical intent and advance once per contact")
    func agentSwipe() {
        var swipe = AgentSwipe()
        #expect(swipe.advance(x: 80, y: 0) == nil)
        swipe.begin()
        #expect(swipe.advance(x: 1, y: 10) == nil)
        #expect(swipe.advance(x: -90, y: 0) == nil)
        swipe.begin()
        #expect(swipe.advance(x: -30, y: 1) == nil)
        #expect(swipe.advance(x: -25, y: 2) == 1)
        #expect(swipe.advance(x: -100, y: 0) == nil)
        swipe.begin()
        #expect(swipe.advance(x: 60, y: 0) == -1)
    }

    @Test("Trackpad gestures must start horizontally near the edge, can reverse and cancel")
    func swipeGesture() {
        var gesture = SidebarGesture()
        let edge = CGPoint(x: WorkspaceLayout.edge, y: 240)
        gesture.beginSwipe(at: CGPoint(x: 180, y: 240), height: 500, open: false)
        #expect(gesture.swipe(outward: 80, vertical: 0) == nil)
        gesture.beginSwipe(at: edge, height: 500, open: false)
        #expect(gesture.swipe(outward: 1, vertical: 18) == .cancel)
        #expect(gesture.swipe(outward: 60, vertical: 0) == nil)
        gesture.beginSwipe(at: edge, height: 500, open: false)
        let half = SidebarGesture.swipeTravel / 2
        #expect(gesture.swipe(outward: half, vertical: 0) == .pull(WorkspaceOutline.pullLimit / 2, y: 240))
        #expect(gesture.swipe(outward: -half / 2, vertical: 0) == .pull(WorkspaceOutline.pullLimit / 4, y: 240))
        #expect(gesture.endSwipe() == .cancel)
        #expect(!gesture.pulling)
        gesture.beginSwipe(at: edge, height: 500, open: false)
        #expect(gesture.swipe(outward: half * 2, vertical: 1) == .reveal(y: 240))
        #expect(gesture.swipe(outward: 50, vertical: 0) == nil)
        #expect(gesture.endSwipe() == nil)
    }
}

@Suite("Usage dashboard")
struct DashboardTests {
    @Test("Every Trends preset exits Custom without resetting the date fields")
    func customDateExit() {
        var selection = AnalysisSelection()
        let start = selection.startDate
        for period in UsagePeriod.allCases {
            selection.selectedPeriod = .custom
            #expect(selection.usesCustomDates)
            selection.selectedPeriod = .preset(period)
            #expect(!selection.usesCustomDates)
            #expect(selection.period == period)
            #expect(selection.startDate == start)
        }
    }

    @Test("Comparison lines are unstacked and exclude missing prices")
    func dailyAgentLines() {
        let today = Calendar.current.startOfDay(for: .now)
        var codex = CodexUsageSnapshot.empty
        var claude = CodexUsageSnapshot.empty(for: .claude)
        let tokens = TokenUsage(input: 10, cachedInput: 0, output: 0, reasoningOutput: 0, total: 10)
        let day = DailyUsage(date: today, usage: tokens, sessions: 1, estimatedCostMicros: 2_000_000)
        codex.activityDays = [day]
        claude.activityDays = [day, DailyUsage(date: today.addingTimeInterval(-3600), usage: tokens, sessions: 1)]
        let usage = OverviewUsage(snapshots: [.codex: codex, .claude: claude], measure: .apiEquivalentCost, range: .month)
        let filtered = OverviewUsage(snapshots: [.codex: codex, .claude: claude], measure: .apiEquivalentCost, agent: .claude)
        #expect(filtered.agents.map(\.provider) == [.claude])
        #expect(filtered.todayValue == 2)
        #expect(usage.points.count == 30)
        #expect(usage.todayValue == 4)
        #expect(usage.lineSamples.filter { $0.point.date == today }.map(\.value) == [2, 2])
        #expect(usage.lineSamples.count == 59)
        #expect(usage.lineSamples.last?.run == 1)
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Vancouver")!
        calendar.firstWeekday = 1
        return calendar
    }

    private var now: Date {
        calendar.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 12))!
    }

    private func date(_ offset: Int) -> Date {
        calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now))!
    }

    private func tokens(_ count: Int) -> TokenUsage {
        TokenUsage(input: count, cachedInput: 0, output: 0, reasoningOutput: 0, total: count)
    }

    private func day(_ offset: Int, _ count: Int, sessions: Int = 1, requests: Int? = 1,
                     cost: Int? = nil) -> DailyUsage {
        DailyUsage(date: date(offset), usage: tokens(count), sessions: sessions, turns: requests,
                   estimatedCostMicros: cost)
    }

    @Test("Overview totals local usage once per agent and includes exactly seven calendar days across DST")
    func overviewTotals() throws {
        var codex = CodexUsageSnapshot.empty
        codex.activityDays = [day(-7, 900), day(-6, 12), day(-2, 20), day(0, 60), day(1, 800)]
        codex.accountLifetimeTokens = 90_000
        codex.accountUsageDays = [AccountUsageDay(date: date(0), tokens: 90_000)]
        codex.today = tokens(999)
        var claude = CodexUsageSnapshot.empty(for: .claude)
        claude.activityDays = [day(0, 5), day(-4, 15)]
        var openCode = CodexUsageSnapshot.empty(for: .opencode)
        openCode.activityDays = [day(0, 10)]
        let overview = OverviewUsage(snapshots: [.opencode: openCode, .codex: codex, .claude: claude],
                                     measure: .tokens, calendar: calendar, now: now)
        #expect(overview.agents.map(\.provider) == [.codex, .claude, .opencode])
        #expect(overview.todayValue == 75)
        #expect(overview.periodValue == 122)
        #expect(overview.todayUsage.requests == 3)
        #expect(overview.periodUsage.sessions == 6)
        #expect(overview.points.map(\.date) == (-6...0).map(date))
        #expect(overview.points.map(\.value) == [12, 0, 15, 0, 20, 0, 75])
        #expect(overview.points.last?.segments.map(\.lower) == [0, 60, 65])
        #expect(overview.points.last?.segments.map(\.upper) == [60, 65, 75])
        let transition = overview.points[4]
        let nextMidnight = try #require(transition.end)
        #expect(nextMidnight == date(-1))
        #expect(nextMidnight.timeIntervalSince(transition.date) == TimeInterval(23 * 3600))
        #expect(overview.agents[1].value(on: date(-4)) == 15)
        #expect(overview.agents[1].value(on: date(-6)) == 0)
    }

    @Test("The same graph and table can switch units without counting mismatched snapshots")
    func overviewMeasures() {
        var local = CodexUsageSnapshot.empty
        local.activityDays = [day(-1, 90, sessions: 3, requests: 15, cost: 250_000),
                              day(0, 100, sessions: 2, requests: 10, cost: 87_500)]
        func value(_ measure: UsageMeasure) -> OverviewUsage {
            OverviewUsage(snapshots: [.codex: local, .claude: local], measure: measure, calendar: calendar, now: now)
        }
        #expect(value(.sessions).periodValue == 5)
        #expect(value(.requests).todayValue == 10)
        #expect(value(.requests).periodValue == 25)
        #expect(value(.apiEquivalentCost).todayValue == 0.0875)
        #expect(value(.apiEquivalentCost).periodValue == 0.3375)
        #expect(value(.tokens).agents.count == 1)
        #expect(value(.tokens).agents.first?.total == value(.tokens).periodValue)
    }

    @Test("Unpriced days and missing request counts remain unknown, not free or zero")
    func unknownValues() {
        var local = CodexUsageSnapshot.empty
        local.activityDays = [day(-1, 0, sessions: 0, requests: 0, cost: 0), day(0, 10, requests: nil)]
        for measure in [UsageMeasure.apiEquivalentCost, .requests] {
            let overview = OverviewUsage(snapshots: [.codex: local], measure: measure, calendar: calendar, now: now)
            #expect(overview.periodValue == nil)
            #expect(overview.todayValue == nil)
            #expect(overview.points.last?.reported == false)
            #expect(overview.agents.first?.total == nil)
            let trend = UsageTrend(snapshot: local, selection: AnalysisSelection(period: .sevenDays, measure: measure),
                                   calendar: calendar, now: now)
            #expect(!trend.isAvailable(measure))
            #expect(trend.requestLabel == "—")
        }
        local.activityDays = [day(-7, 50)]
        let old = OverviewUsage(snapshots: [.codex: local], measure: .tokens, calendar: calendar, now: now)
        #expect(old.agents.isEmpty)
    }

    @Test("Incomplete daily metrics leave a gap and never produce a week-over-week change")
    func partialDays() {
        var data = CodexUsageSnapshot.empty
        data.activityDays = [day(-8, 20, requests: 2, cost: 300_000), day(-3, 30, requests: nil),
                             day(0, 45, requests: 3, cost: 500_000)]
        for measure in [UsageMeasure.apiEquivalentCost, .requests] {
            let selection = AnalysisSelection(period: .sevenDays, measure: measure)
            let trend = UsageTrend(snapshot: data, selection: selection, calendar: calendar, now: now)
            let overview = OverviewUsage(snapshots: [.codex: data], measure: measure, calendar: calendar, now: now)
            #expect(trend.isAvailable(measure))
            #expect(trend.points.count == 7)
            #expect(trend.points[3].reported == false)
            #expect(trend.points[4].reported)
            #expect(trend.total == overview.periodValue)
            #expect(trend.requestLabel == "3+")
            #expect(trend.comparison == nil)
            var previous = data
            previous.activityDays = [day(-9, 5, requests: nil), day(-8, 10, requests: 1, cost: 100_000),
                                     day(0, 45, requests: 3, cost: 500_000)]
            let earlierGap = UsageTrend(snapshot: previous, selection: selection, calendar: calendar, now: now)
            #expect(earlierGap.comparison == nil)
        }
    }

    @Test("The account line distinguishes absent days from confirmed zero and withholds partial comparisons")
    func sparseAccount() {
        var data = CodexUsageSnapshot.empty
        data.activityDays = [day(0, 10)]
        data.accountUsageDays = [AccountUsageDay(date: date(-1), tokens: 0),
                                 AccountUsageDay(date: date(-3), tokens: 50)]
        data.accountLifetimeTokens = 50
        let trend = UsageTrend(snapshot: data, selection: AnalysisSelection(period: .sevenDays),
                               calendar: calendar, now: now)
        #expect(trend.isAccount)
        #expect(trend.pending)
        #expect(trend.total == 50)
        #expect(trend.points.count == 7)
        #expect(trend.points[5].value == 0)
        #expect(trend.points[5].reported)
        #expect(!trend.points[6].reported)
        #expect(trend.comparison == nil)
    }

    @Test("Trends never attach a local chart to an account lifetime total without daily readings")
    func lifetimeAccount() {
        var data = CodexUsageSnapshot.empty
        data.accountLifetimeTokens = 123_400
        data.activityDays = [day(-20, 90)]
        let trend = UsageTrend(snapshot: data, selection: AnalysisSelection(period: .lifetime),
                               calendar: calendar, now: now)
        #expect(trend.total == 123_400)
        #expect(trend.isAccount)
        #expect(trend.points.isEmpty)
    }

    @Test("The seven-day change uses two full matching sources and the selected unit")
    func comparisonSources() {
        var data = CodexUsageSnapshot.empty
        data.accountUsageDays = (-13...0).map { AccountUsageDay(date: date($0), tokens: $0 < -6 ? 10 : 25) }
        data.accountLifetimeTokens = 245
        data.activityDays = [day(-8, 80, requests: 20), day(0, 100, requests: 10)]
        let account = UsageTrend(snapshot: data, selection: AnalysisSelection(period: .sevenDays), calendar: calendar, now: now)
        let requests = UsageTrend(snapshot: data, selection: AnalysisSelection(period: .sevenDays, measure: .requests),
                                  calendar: calendar, now: now)
        #expect(account.isAccount)
        #expect(account.comparison == 1.5)
        #expect(!requests.isAccount)
        #expect(requests.comparison == -0.5)
        data.accountUsageDays?.removeFirst()
        data.accountLifetimeTokens = 235
        let missing = UsageTrend(snapshot: data, selection: AnalysisSelection(period: .sevenDays),
                                 calendar: calendar, now: now)
        #expect(missing.comparison == nil)
    }

    @Test("Custom dates are inclusive, weekly for long spans, and do not relabel an old snapshot")
    func customTrend() {
        var data = CodexUsageSnapshot.empty
        data.generatedAt = date(-10)
        data.activityDays = [day(-95, 10), day(-94, 20), day(-2, 30), day(-1, 40)]
        data.accountLifetimeTokens = 12_000
        let selection = AnalysisSelection(period: .today, usesCustomDates: true, startDate: date(-94), endDate: date(-2))
        let trend = UsageTrend(snapshot: data, selection: selection, calendar: calendar, now: now)
        #expect(!trend.isAccount)
        #expect(trend.total == 50)
        #expect(trend.scale == .weekly)
        #expect(trend.points.reduce(0) { $0 + $1.value } == 50)
        let today = UsageTrend(snapshot: data, selection: AnalysisSelection(period: .today), calendar: calendar, now: now)
        #expect(today.total == 0)
    }

    @Test("Long custom ranges preserve every amount without allocating a bar per day")
    func longCalendarRange() {
        var data = CodexUsageSnapshot.empty
        data.activityDays = [day(-1_300, 90), day(-2, 5), day(0, 5)]
        for (distance, expected) in [(1_500, UsagePlotScale.monthly), (15_000, .yearly)] {
            let selection = AnalysisSelection(usesCustomDates: true, startDate: date(-distance), endDate: now)
            let range = UsageTrend(snapshot: data, selection: selection, calendar: calendar, now: now)
            #expect(range.scale == expected)
            #expect(range.points.count < 60)
            #expect(range.points.reduce(0) { $0 + $1.value } == 100)
        }
    }

    @Test("Model ranking uses the selected unit, merges days and excludes unavailable rates")
    func modelComparison() {
        var data = CodexUsageSnapshot.empty
        data.activityDays = [day(-1, 50), day(0, 80)]
        let unknown = ModelUsage(model: "unknown-model", usage: tokens(70), turns: 2, estimatedCostUSD: 0)
        let a = ModelUsage(model: "small", usage: tokens(25), turns: 2, estimatedCostUSD: 1)
        let b = ModelUsage(model: "large", usage: tokens(10), turns: 1, estimatedCostUSD: 3)
        data.dailyModelUsage = [DailyModelUsage(date: date(-1), models: [a]),
                                DailyModelUsage(date: date(0), models: [unknown, a, b])]
        let usage = ModelComparison(snapshot: data, period: .sevenDays, metric: .tokens, calendar: calendar, now: now)
        let estimates = ModelComparison(snapshot: data, period: .sevenDays, metric: .cost, calendar: calendar, now: now)
        #expect(usage.models.map(\.model) == ["unknown-model", "small", "large"])
        #expect(usage.models[1].turns == 4)
        #expect(usage.total == 130)
        #expect(estimates.models.map(\.model) == ["large", "small"])
        #expect(estimates.unpriced == 1)
        #expect(estimates.total == 5)
        #expect(estimates.share(b) == 0.6)
    }
}

@Suite("Chart inspection and session deltas")
struct ChartInteractionTests {
    private func point(_ t: Int, _ value: Int) -> CodexTokenPoint {
        CodexTokenPoint(date: Date(timeIntervalSince1970: Double(t)), totalTokens: value)
    }

    @Test("Cumulative readings are ordered, unique and monotone, and changes conserve the full total")
    func readingSeries() {
        let input = [point(10, 40), point(3, 20), point(5, 19), point(3, 5), point(1, 10)]
        let series = SessionSeries(history: input, requests: input.count)
        #expect(!series.truncated)
        #expect(series.totals.map(\.value) == [10, 20, 20, 40])
        #expect(series.changes.allSatisfy { $0.value >= 0 })
        #expect(series.changes.reduce(0) { $0 + $1.value } == 40)
        #expect(series.changes.last?.end == series.totals.last?.date)
    }

    @Test("Truncated history excludes the opening balance instead of drawing an initial spike")
    func truncated() {
        let count = CodexTokenPoint.historyLimit
        let history = (0..<count).map { point($0, 250_000 + $0 * 20) }
        let series = SessionSeries(history: history, requests: count + 30)
        #expect(series.truncated)
        #expect(series.changes.count == 32)
        #expect(series.changes.reduce(0) { $0 + $1.value } == Double(count - 1) * 20)
        #expect(series.changes.allSatisfy { $0.value <= 80 })
        #expect(!SessionSeries(history: history, requests: count).truncated)
    }

    @Test("No data and one timestamp do not fabricate intervals")
    func single() {
        #expect(SessionSeries(history: [], requests: 0).changes.isEmpty)
        let series = SessionSeries(history: [point(1, 5), point(1, 40)], requests: 2)
        #expect(series.totals.map(\.value) == [40])
        #expect(series.changes.isEmpty)
    }

    @Test("Hover selects the nearest reading or the bar's interval and arrow keys clamp at both ends")
    func inspect() {
        let input = [point(0, 10), point(100, 12), point(105, 19)]
        let series = SessionSeries(history: input, requests: 3)
        #expect(AnalysisChartData.index(at: point(45, 0).date, in: series.totals) == 0)
        #expect(AnalysisChartData.index(at: point(51, 0).date, in: series.totals) == 1)
        #expect(AnalysisChartData.index(at: point(34, 0).date, in: series.changes) == 0)
        #expect(AnalysisChartData.index(at: point(35, 0).date, in: series.changes) == 1)
        #expect(AnalysisChartData.index(at: point(105, 0).date, in: series.changes) == 2)
        #expect(AnalysisChartData.index(at: .now, in: []) == nil)
        #expect(AnalysisChartData.nextIndex(nil, by: 1, count: 0) == nil)
        #expect(AnalysisChartData.nextIndex(nil, by: -1, count: 3) == 2)
        #expect(AnalysisChartData.nextIndex(nil, by: 1, count: 3) == 0)
        #expect(AnalysisChartData.nextIndex(0, by: -1, count: 3) == 0)
        #expect(AnalysisChartData.nextIndex(2, by: 1, count: 3) == 2)
    }

    @Test("Temporary hover preserves pinned dates through live updates and clears a removed selection")
    func pinning() {
        let first = SessionSeries(history: [point(0, 1), point(10, 2), point(20, 4)], requests: 3).totals
        let refreshed = SessionSeries(history: [point(10, 3), point(20, 4), point(30, 6)], requests: 3).totals
        var selection = PlotInspection()
        selection.select(1)
        selection.hover = 2
        #expect(selection.index == 2)
        selection.update(from: first, to: refreshed)
        #expect(selection.index == 1)
        selection.hover = nil
        #expect(selection.index == 0)
        selection.move(1, count: refreshed.count)
        #expect(selection.index == 1)
        selection.select(1)
        #expect(selection.index == nil)
        selection.select(0)
        selection.update(from: first, to: refreshed)
        #expect(selection.index == nil)
    }

    @Test("Bar paint and texture share a centered interval regardless of day length")
    func barInterval() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        for duration in [0.5, 82_800.0, 90_000.0] {
            let point = AnalysisChartPoint(date: date, value: 100, end: date.addingTimeInterval(duration))
            for dense in [true, false] {
                let interval = try #require(point.barInterval(whenDense: dense))
                #expect(interval.contains(point.center))
                #expect(interval.lowerBound > date)
                #expect(interval.upperBound < date.addingTimeInterval(duration))
            }
        }
    }

    @Test("Small averages and sub-cent estimates remain visible")
    func smallValues() {
        #expect(UsageMeasure.sessions.average(1.0 / 7.0) != "0")
        #expect(UsageMeasure.apiEquivalentCost.format(0.003) == "<$0.01")
        #expect(UsageMeasure.apiEquivalentCost.format(0.003, exact: true) != UsageMeasure.apiEquivalentCost.format(0, exact: true))
    }
}

@Suite("Allowance history")
struct AllowanceChartTests {
    @Test("Separate observations at the same time stay in their own series with percent remaining")
    func duplicateReadings() {
        let date = Date(timeIntervalSince1970: 1_720_000_000)
        let rows = [
            RateLimitHistoryPoint(date: date, fiveHourUsedPercent: 22, weeklyUsedPercent: nil),
            RateLimitHistoryPoint(date: date, fiveHourUsedPercent: nil, weeklyUsedPercent: 76),
            RateLimitHistoryPoint(date: date, fiveHourUsedPercent: 23.5, weeklyUsedPercent: nil),
            RateLimitHistoryPoint(date: date.addingTimeInterval(-60), fiveHourUsedPercent: 10, weeklyUsedPercent: 72),
            RateLimitHistoryPoint(date: date.addingTimeInterval(60), fiveHourUsedPercent: -3, weeklyUsedPercent: .infinity)
        ]
        let history = AllowanceHistory(rows, showsFiveHour: true)
        #expect(history.short.map(\.value) == [90, 76.5])
        #expect(history.weekly.map(\.value) == [28, 24])
        #expect(history.readings.map(\.date) == [date.addingTimeInterval(-60), date])
        let pro = AllowanceHistory(rows, showsFiveHour: false)
        #expect(pro.short.isEmpty)
        #expect(pro.weekly == history.weekly)
    }
}

@Test("Plot input converts window coordinates and forwards click, keyboard and exit actions")
@MainActor
func chartResponder() throws {
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 480),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.contentView = nil; window.close() }
    let plot = PlotPointer.PlotView(frame: CGRect(x: 50, y: 120, width: 360, height: 160))
    window.contentView = NSView(frame: window.frame)
    window.contentView?.addSubview(plot)
    var hovered: CGFloat?
    var selected: CGFloat?
    var steps: [Int] = []
    var cleared = false
    plot.actions = PlotPointer(inspect: { hovered = $0 }, select: { selected = $0 },
                               step: { steps.append($0) }, clear: { cleared = true })
    func pointer(_ type: NSEvent.EventType) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: .init(x: 144, y: 160), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
    }
    plot.mouseMoved(with: try pointer(.mouseMoved))
    #expect(hovered == 94)
    plot.mouseDown(with: try pointer(.leftMouseDown))
    #expect(selected == 94)
    let exit = try #require(NSEvent.enterExitEvent(with: .mouseExited, location: .zero, modifierFlags: [],
        timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 2, trackingNumber: 0, userData: nil))
    plot.mouseExited(with: exit)
    #expect(hovered == nil)
    for (code, character) in [(UInt16(123), "\u{f702}"), (124, "\u{f703}"), (53, "\u{1b}")] {
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
        plot.keyDown(with: key)
    }
    #expect(steps == [-1, 1])
    #expect(cleared)
}
