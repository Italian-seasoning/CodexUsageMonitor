import AppKit
import Charts
import SwiftUI

struct AgentReading: Identifiable {
    let provider: UsageProvider
    let point: AnalysisChartPoint
    let value: Double
    let run: Int
    var series: String { "\(provider.rawValue)-\(run)" }
    var id: String { "\(series)-\(point.date.timeIntervalSinceReferenceDate)" }
}

struct AgentSegment: Identifiable, Equatable {
    let provider: UsageProvider
    let lower: Double
    let upper: Double
    var id: UsageProvider { provider }
}

/// A timestamp is a reading. A start and end describe a bar's entire hit area.
struct AnalysisChartPoint: Identifiable, Equatable {
    var date: Date
    var value: Double
    var end: Date? = nil
    var reported = true
    var segments: [AgentSegment] = []

    var id: Date { date }
    var center: Date { date.addingTimeInterval((end?.timeIntervalSince(date) ?? 0) / 2) }

    func barInterval(whenDense dense: Bool) -> ClosedRange<Date>? {
        guard let end, end > date else { return nil }
        let gap = end.timeIntervalSince(date) * (dense ? 0.12 : 0.19)
        return date.addingTimeInterval(gap)...end.addingTimeInterval(-gap)
    }
}

enum SessionChartMode: String, CaseIterable, Identifiable {
    case total = "Running total"
    case changes = "Tokens added"

    var id: Self { self }
    var symbol: String { self == .total ? "chart.xyaxis.line" : "chart.bar.fill" }
}

struct SessionSeries {
    let totals: [AnalysisChartPoint]
    let changes: [AnalysisChartPoint]
    let truncated: Bool

    init(history: [CodexTokenPoint], requests: Int) {
        let readings = Dictionary(history.map { ($0.date, $0.totalTokens) }, uniquingKeysWith: max)
            .sorted { $0.key < $1.key }
        var running = 0
        totals = readings.map { date, value in
            running = max(running, value)
            return AnalysisChartPoint(date: date, value: Double(running))
        }

        // Readers retain the latest 120 cumulative observations. Earlier usage
        // contributes to the total, but cannot be assigned to the first interval.
        truncated = requests > history.count && history.count >= CodexTokenPoint.historyLimit
        guard let first = totals.first, let last = totals.last, first.date < last.date else {
            changes = []
            return
        }
        let count = min(32, totals.count)
        let step = last.date.timeIntervalSince(first.date) / Double(count)
        var bars = (0..<count).map { i in
            AnalysisChartPoint(date: first.date.addingTimeInterval(Double(i) * step), value: 0,
                               end: first.date.addingTimeInterval(Double(i + 1) * step))
        }
        var previous = truncated ? first.value : 0
        for point in totals {
            let index = min(count - 1, Int(point.date.timeIntervalSince(first.date) / step))
            bars[index].value += point.value - previous
            previous = point.value
        }
        changes = bars
    }
}

enum UsagePlotScale: Equatable {
    case session(SessionChartMode)
    case daily
    case weekly
    case monthly
    case yearly

    var averageLabel: String {
        switch self {
        case .daily: "Daily average"
        case .weekly: "Weekly average"
        case .monthly: "Monthly average"
        case .yearly: "Yearly average"
        case .session: "Average"
        }
    }

    var calendarUnit: Calendar.Component {
        switch self {
        case .daily, .session: .day
        case .weekly: .weekOfYear
        case .monthly: .month
        case .yearly: .year
        }
    }

    func label(_ point: AnalysisChartPoint) -> String {
        switch self {
        case .session:
            let time = point.date.formatted(date: .omitted, time: .standard)
            if let end = point.end {
                return "\(time) – \(end.formatted(date: .omitted, time: .standard))"
            }
            return time
        case .daily: return point.date.formatted(date: .abbreviated, time: .omitted)
        case .monthly: return point.date.formatted(.dateTime.month(.wide).year())
        case .yearly: return point.date.formatted(.dateTime.year())
        case .weekly: return "Week of \(point.date.formatted(date: .abbreviated, time: .omitted))"
        }
    }

    func tickFormat(span: TimeInterval) -> Date.FormatStyle {
        switch self {
        case .session where span < 180: .dateTime.hour().minute().second()
        case .session where span < 86_400: .dateTime.hour().minute()
        case .session where span < 259_200: .dateTime.month(.abbreviated).day().hour()
        case .session: .dateTime.month(.abbreviated).day()
        case .daily where span <= 7.1 * 86_400: .dateTime.weekday(.abbreviated)
        case .weekly where span > 365 * 86_400, .monthly: .dateTime.month(.abbreviated).year(.twoDigits)
        case .yearly: .dateTime.year()
        default: .dateTime.month(.abbreviated).day()
        }
    }
}

extension UsageMeasure {
    func format(_ value: Double, exact: Bool = false) -> String {
        guard value.isFinite, value >= 0 else { return "—" }
        if value >= Double(Int.max) { return value.formatted(.number.precision(.fractionLength(0))) }
        if self == .apiEquivalentCost {
            if value > 0, value < 0.01 {
                return exact ? value.formatted(.currency(code: "USD").precision(.fractionLength(2...6))) : "<$0.01"
            }
            if exact { return value.formatted(.currency(code: "USD")) }
            return value == 0 ? "$0" : value.compactCurrencyString
        }
        if exact { return value.formatted(.number.precision(.fractionLength(0))) }
        return self == .tokens ? Int(value.rounded()).compactTokenString : Int(value.rounded()).formatted()
    }

    func average(_ value: Double) -> String {
        if self == .apiEquivalentCost || value >= 1000 { return format(value) }
        if value > 0 && value < 0.1 { return "<0.1" }
        return value.formatted(.number.precision(.fractionLength(0...1)))
    }
}

extension AnalysisChartData {
    /// Bars select their complete interval, including the gap between marks.
    /// A line selects the nearest recorded timestamp, never an interpolated value.
    static func index(at date: Date, in points: [AnalysisChartPoint]) -> Int? {
        guard let last = points.last else { return nil }
        if last.end != nil {
            return points.lastIndex { $0.date <= date } ?? 0
        }
        return points.indices.min {
            abs(points[$0].date.timeIntervalSince(date)) < abs(points[$1].date.timeIntervalSince(date))
        }
    }

    static func nextIndex(_ current: Int?, by offset: Int, count: Int) -> Int? {
        guard count > 0 else { return nil }
        guard let current else { return offset < 0 ? count - 1 : 0 }
        return min(count - 1, max(0, current + offset))
    }
}

/// A click pins one reading. Moving temporarily previews another one without
/// losing the pin. Keep its timestamp when a live refresh adds a new sample.
struct PlotInspection: Equatable {
    var hover: Int?
    var pinned: Int?
    var index: Int? { hover ?? pinned }

    mutating func select(_ target: Int?) {
        pinned = pinned == target ? nil : target
        hover = nil
    }

    mutating func move(_ offset: Int, count: Int) {
        pinned = AnalysisChartData.nextIndex(index, by: offset, count: count)
        hover = nil
    }

    mutating func update(from old: [AnalysisChartPoint], to new: [AnalysisChartPoint]) {
        func remap(_ index: Int?) -> Int? {
            guard let index, old.indices.contains(index) else { return nil }
            return new.firstIndex { $0.date == old[index].date && $0.end == old[index].end }
        }
        hover = remap(hover)
        pinned = remap(pinned)
    }
}

struct PlotInput: View {
    let proxy: ChartProxy
    let frame: CGRect
    let points: [AnalysisChartPoint]
    @Binding var inspection: PlotInspection

    var body: some View {
        PlotPointer { x in
            let next = x.flatMap(index)
            if inspection.hover != next { inspection.hover = next }
        } select: { x in
            inspection.select(index(x))
        } step: { offset in
            inspection.move(offset, count: points.count)
        } clear: {
            inspection = PlotInspection()
        }
        .frame(width: frame.width, height: frame.height)
        .position(x: frame.midX, y: frame.midY)
        .accessibilityHidden(true)
        .onChange(of: points) { old, new in inspection.update(from: old, to: new) }
    }

    private func index(_ x: CGFloat) -> Int? {
        guard let date: Date = proxy.value(atX: x) else { return nil }
        return AnalysisChartData.index(at: date, in: points)
    }
}

/// All inspection state stays here. Scrubbing doesn't recalculate the account
/// summary, relayout the chart, or replace the period total with a single value.
struct UsageChart: View {
    let points: [AnalysisChartPoint]
    let measure: UsageMeasure
    let scale: UsagePlotScale
    var title: String
    var truncated = false
    var comparison: [AgentReading]? = nil
    var onInspect: ((Date?) -> Void)? = nil
    @State private var inspection = PlotInspection()
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate

    private var selected: AnalysisChartPoint? {
        guard let index = inspection.index, points.indices.contains(index) else { return nil }
        return points[index]
    }

    private var line: Bool {
        if comparison != nil || scale == .session(.total) { return true }
        return points.count > 40 && points.allSatisfy(\.reported)
    }

    private var domain: ClosedRange<Date> {
        let first = points.first?.date ?? .now
        let end = (line ? points.last?.center : points.last?.end) ?? first
        return (line ? points.first?.center ?? first : first)...max(first.addingTimeInterval(0.001), end)
    }

    private func ticks(width: CGFloat) -> [Date] {
        let span = domain.upperBound.timeIntervalSince(domain.lowerBound)
        if case .session = scale {
            if span < 1 { return [domain.lowerBound] }
            if span < 2 || (width < 305 && span >= 86_400) { return [domain.lowerBound, domain.upperBound] }
            return [domain.lowerBound, domain.lowerBound.addingTimeInterval(span / 2), domain.upperBound]
        }
        let showEveryDay = scale == .daily && points.count <= 7
        let count = min(points.count, showEveryDay ? 7 : width >= 400 ? 5 : 4)
        guard count > 1 else { return [] }
        let step = Double(points.count - 1) / Double(count - 1)
        return (0..<count).map { points[Int((Double($0) * step).rounded())].center }
    }

    var body: some View {
        let isLine = line
        let highlight = selected
        let accent = AppPalette.chartAccent
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            Chart {
                if let comparison {
                    ForEach(comparison) { reading in
                        agentMarks(reading, selected: highlight?.date == reading.point.date)
                    }
                }
                ForEach(points) { point in
                    if comparison == nil && point.reported {
                        if isLine {
                            lineMarks(point, accent: accent)
                        } else if let interval = point.barInterval(whenDense: points.count > 7) {
                            if point.segments.isEmpty {
                                bar(point, interval: interval, accent: accent, highlight: highlight)
                            } else {
                                stackedBar(point, interval: interval, highlight: highlight)
                            }
                        }
                    }
                }
                if let highlight {
                    RuleMark(x: .value("Selected time", highlight.center))
                        .foregroundStyle(Color.primary.opacity(0.35))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                        .accessibilityHidden(true)
                }
                if isLine, comparison == nil, let point = highlight ?? points.last {
                    PointMark(x: .value("Time", point.center), y: .value(measure.title, point.value))
                        .foregroundStyle(accent)
                        .symbolSize(42)
                        .accessibilityHidden(true)
                }
            }
            .chartXScale(domain: domain, range: .plotDimension(startPadding: isLine ? 4 : 0, endPadding: isLine ? 4 : 0))
            .chartYScale(domain: .automatic(includesZero: true))
            .chartXAxis(.hidden)
            .chartYAxis { yAxis }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    if let frame = proxy.plotFrame.map({ geometry[$0] }) {
                        timeLabels(proxy: proxy, plot: frame)
                        if differentiate && !isLine {
                            textures(proxy: proxy, plot: frame)
                        }
                        PlotInput(proxy: proxy, frame: frame, points: points, inspection: $inspection)
                    }
                }
            }
            .padding(.bottom, 21)
            .accessibilityLabel(title)
            .accessibilityValue(highlight.map { "\(scale.label($0)), \(description($0))" } ?? "")
            .accessibilityHint("Use the left and right arrow keys to inspect values.")
            .accessibilityAdjustableAction { direction in
                inspection.move(direction == .increment ? 1 : -1, count: points.count)
            }

            readout
                .font(.system(size: AppTypeScale.label, weight: .medium))
                .foregroundStyle(AppPalette.muted)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .frame(height: 16)
                .accessibilityElement(children: .combine)
        }
        .onChange(of: selected?.date) { _, date in onInspect?(date) }
        .onChange(of: scale) { inspection = PlotInspection() }
        .onChange(of: measure) { inspection = PlotInspection() }
    }

    private var readout: some View {
        HStack(spacing: AppSpacing.xs) {
            if let selected {
                Text(scale.label(selected))
                Spacer(minLength: 0)
                Text(description(selected))
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
            } else if case .session(let mode) = scale, let first = points.first, let last = points.last {
                Text(mode.rawValue + (truncated ? " · Recent readings" : ""))
                    .help(truncated ? "The total includes activity before the displayed interval." : title)
                Spacer(minLength: 0)
                if mode == .total {
                    let length = last.date.timeIntervalSince(first.date)
                    let span = Duration.seconds(length).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
                    Text("\(first.date.formatted(.dateTime.month(.abbreviated).day())) · \(span)")
                } else {
                    Text("Peak +\(measure.format(points.map(\.value).max() ?? 0))")
                }
            } else {
                let reported = points.filter(\.reported)
                let average = reported.reduce(0) { $0 + $1.value } / Double(max(1, reported.count))
                let label = reported.count == points.count ? scale.averageLabel : "Reported average"
                Text("\(label)  \(measure.average(average))")
                Spacer(minLength: 0)
                if let peak = reported.max(by: { $0.value < $1.value }) {
                    let date = scale == .yearly || scale == .monthly ? scale.label(peak)
                        : peak.date.formatted(.dateTime.month(.abbreviated).day())
                    let peakLabel = comparison == nil ? "Peak" : "Combined peak"
                    Text("\(peakLabel)  \(measure.format(peak.value)) · \(date)")
                }
            }
        }
    }

    @ChartContentBuilder
    private func agentMarks(_ reading: AgentReading, selected: Bool) -> some ChartContent {
        let color = reading.provider.chartColor
        let date = reading.point.center
        let dash: [CGFloat] = !differentiate || reading.provider == .codex ? []
            : reading.provider == .claude ? [6, 3] : [2, 3]
        AreaMark(x: .value("Day", date), y: .value(measure.title, reading.value),
                 series: .value("Agent", reading.series), stacking: .unstacked)
            .interpolationMethod(.monotone)
            .foregroundStyle(LinearGradient(colors: [color.opacity(0.22), color.opacity(0.04)],
                                            startPoint: .top, endPoint: .bottom))
            .accessibilityHidden(true)
        LineMark(x: .value("Day", date), y: .value(measure.title, reading.value),
                 series: .value("Agent", reading.series))
            .interpolationMethod(.monotone)
            .foregroundStyle(color)
            .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round, dash: dash))
            .accessibilityLabel("\(reading.provider.displayName), \(scale.label(reading.point))")
            .accessibilityValue(measure.format(reading.value, exact: true))
        if selected || reading.value > 0 {
            PointMark(x: .value("Day", date), y: .value(measure.title, reading.value))
                .foregroundStyle(color).symbolSize(selected ? 40 : 9)
                .accessibilityHidden(true)
        }
    }

    @ChartContentBuilder
    private func lineMarks(_ point: AnalysisChartPoint, accent: Color) -> some ChartContent {
        AreaMark(x: .value("Time", point.center), y: .value(measure.title, point.value))
            .interpolationMethod(.monotone)
            .foregroundStyle(LinearGradient(colors: [accent.opacity(0.24), accent.opacity(0.015)],
                                            startPoint: .top, endPoint: .bottom))
            .accessibilityHidden(true)
        LineMark(x: .value("Time", point.center), y: .value(measure.title, point.value))
            .interpolationMethod(.monotone)
            .foregroundStyle(accent)
            .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            .accessibilityLabel(scale.label(point))
            .accessibilityValue(description(point))
    }

    private func bar(_ point: AnalysisChartPoint, interval: ClosedRange<Date>, accent: Color,
                     highlight: AnalysisChartPoint?) -> some ChartContent {
        let muted = highlight != nil && highlight?.id != point.id
        let opacity = muted ? (contrast == .increased ? 0.78 : 0.48) : 1.0
        let radius: CGFloat = points.count > 12 ? 2 : 4
        return RectangleMark(xStart: .value("Start", interval.lowerBound),
                             xEnd: .value("End", interval.upperBound),
                             yStart: .value("Baseline", 0.0), yEnd: .value(measure.title, point.value))
            .foregroundStyle(accent.opacity(opacity))
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: radius, topTrailingRadius: radius))
            .accessibilityLabel(scale.label(point))
            .accessibilityValue(description(point))
    }

    @ChartContentBuilder
    private func stackedBar(_ point: AnalysisChartPoint, interval: ClosedRange<Date>,
                            highlight: AnalysisChartPoint?) -> some ChartContent {
        let muted = highlight != nil && highlight?.id != point.id
        let opacity = muted ? (contrast == .increased ? 0.78 : 0.5) : 1.0
        ForEach(point.segments) { segment in
            let radius: CGFloat = segment.upper == point.value ? 4 : 0
            RectangleMark(xStart: .value("Start", interval.lowerBound),
                          xEnd: .value("End", interval.upperBound),
                          yStart: .value("Base", segment.lower), yEnd: .value(measure.title, segment.upper))
                .foregroundStyle(segment.provider.chartColor.opacity(opacity))
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: radius, topTrailingRadius: radius))
                .accessibilityLabel("\(scale.label(point)), \(segment.provider.displayName)")
                .accessibilityValue("\(measure.format(segment.upper - segment.lower, exact: true)) \(measure.title.lowercased())")
        }
    }

    private func textures(proxy: ChartProxy, plot: CGRect) -> some View {
        ForEach(points) { point in
            if !point.segments.isEmpty, let interval = point.barInterval(whenDense: points.count > 7),
               let left = proxy.position(forX: interval.lowerBound), let right = proxy.position(forX: interval.upperBound) {
                ForEach(point.segments) { segment in
                    if segment.provider != .codex, let top = proxy.position(forY: segment.upper),
                       let bottom = proxy.position(forY: segment.lower) {
                        AgentTexture(provider: segment.provider)
                            .frame(width: abs(right - left), height: abs(bottom - top))
                            .position(x: plot.minX + (left + right) / 2, y: plot.minY + (top + bottom) / 2)
                    }
                }
            }
        }
    }

    private func description(_ point: AnalysisChartPoint) -> String {
        guard point.reported else { return "Not reported" }
        let value = measure.format(point.value, exact: true)
        if measure == .apiEquivalentCost { return "\(value) API estimate" }
        return "\(value) \(measure.title.lowercased())"
    }

    /// Swift Charts can lead-align date labels relative to an interval, which
    /// puts adjacent labels over the wrong bar. Use each mark's plot coordinate.
    private func timeLabels(proxy: ChartProxy, plot: CGRect) -> some View {
        let span = domain.upperBound.timeIntervalSince(domain.lowerBound)
        let format = scale.tickFormat(span: span)
        let dates = ticks(width: plot.width)
        let cell = plot.width / CGFloat(max(1, dates.count))
        return ForEach(dates, id: \.self) { date in
            if let x = proxy.position(forX: date) {
                let display = [.weekly, .monthly, .yearly].contains(scale) ? (points.first { $0.center == date }?.date ?? date) : date
                let left = x < cell * 0.42
                let right = x > plot.width - cell * 0.42
                let today = scale == .daily && Calendar.current.isDateInToday(display)
                Text(display.formatted(format))
                    .font(.system(size: AppTypeScale.label, weight: today ? .semibold : .regular))
                    .foregroundStyle(today ? Color.primary : AppPalette.muted)
                    .lineLimit(1).minimumScaleFactor(0.78)
                    .frame(width: max(0, cell - 2), alignment: left ? .leading : right ? .trailing : .center)
                    .position(x: plot.minX + (left ? cell / 2 : right ? plot.width - cell / 2 : x),
                              y: plot.maxY + 13)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private func axisLabel(_ value: Double) -> String {
        if measure == .apiEquivalentCost && value < 1_000 {
            return value.formatted(.currency(code: "USD").precision(.fractionLength(0...6)))
        }
        return measure.format(value)
    }

    private var yAxis: some AxisContent {
        AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) { tick in
            if let value = tick.as(Double.self), measure == .apiEquivalentCost || value.rounded() == value {
                AxisGridLine(stroke: StrokeStyle(lineWidth: contrast == .increased ? 1 : 0.75))
                    .foregroundStyle(Color.primary.opacity(contrast == .increased ? 0.38 : 0.19))
                AxisValueLabel {
                    Text(axisLabel(value)).monospacedDigit()
                }
                .font(.system(size: AppTypeScale.label))
                .foregroundStyle(AppPalette.muted)
            }
        }
    }
}

/// A single AppKit responder keeps pointer tracking and arrow-key navigation
/// attached to the plot inside a SwiftUI scroll view. Scrolling still bubbles up.
struct PlotPointer: NSViewRepresentable {
    let inspect: (CGFloat?) -> Void
    let select: (CGFloat) -> Void
    let step: (Int) -> Void
    let clear: () -> Void

    func makeNSView(context: Context) -> PlotView {
        let view = PlotView()
        view.focusRingType = .exterior
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ view: PlotView, context: Context) { view.actions = self }

    final class PlotView: NSView {
        var actions: PlotPointer?
        private var tracking: NSTrackingArea?
        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var focusRingMaskBounds: NSRect { bounds }
        override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill() }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect,
                                                            .mouseEnteredAndExited, .mouseMoved], owner: self)
            addTrackingArea(area)
            tracking = area
        }

        override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
        override func mouseMoved(with event: NSEvent) {
            actions?.inspect(convert(event.locationInWindow, from: nil).x)
        }
        override func mouseExited(with event: NSEvent) { actions?.inspect(nil) }
        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            actions?.select(convert(event.locationInWindow, from: nil).x)
        }

        override func keyDown(with event: NSEvent) {
            guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
                super.keyDown(with: event)
                return
            }
            switch event.keyCode {
            case 123: actions?.step(-1)
            case 124: actions?.step(1)
            case 53: actions?.clear()
            default: super.keyDown(with: event)
            }
        }

        override func resignFirstResponder() -> Bool {
            actions?.clear()
            return super.resignFirstResponder()
        }
    }
}
