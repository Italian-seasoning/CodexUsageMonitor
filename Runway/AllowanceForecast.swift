import Foundation

/// A conditional projection of a single provider-reported allowance. No token
/// conversion, hourly chart buckets or observations from other resets enter it.
struct AllowanceForecast: Equatable {
    enum Outlook: Equatable {
        case waiting
        case stale
        case inconsistent
        case expired
        case exhausted
        case steady
        case throughReset(remaining: Double)
        case beforeReset(at: Date)
    }

    static let freshness: TimeInterval = 5 * 60
    static let minimumSpan: TimeInterval = 10 * 60
    private static let horizon: TimeInterval = 30 * 60

    let window: RateLimitWindow
    private(set) var outlook: Outlook = .waiting
    private(set) var observations = 0
    private(set) var span: TimeInterval = 0
    private(set) var pointsPerHour: Double?

    /// Break-even pace is useful even before the provider's rounded counter
    /// has moved. It's calculated at the last reading, never extrapolated from
    /// tokens, and it's suppressed once that reading goes stale.
    var budget: (points: Double, daily: Bool)? {
        switch outlook {
        case .steady, .waiting, .beforeReset, .throughReset: break
        default: return nil
        }
        let duration = window.resetsAt.timeIntervalSince(window.observedAt)
        guard duration >= 3600 else { return nil }
        let daily = duration >= 86_400
        return (window.remainingPercent * (daily ? 86_400 : 3600) / duration, daily)
    }

    init(window: RateLimitWindow, samples: [RateLimitWindow], now: Date) {
        self.window = window
        guard now.timeIntervalSince1970.isFinite, window.resetsAt.timeIntervalSince1970.isFinite,
              [300, 10_080].contains(window.windowMinutes),
              window.observedAt <= now, (0...100).contains(window.usedPercent),
              window.resetsAt > window.observedAt,
              window.resetsAt.timeIntervalSince(window.observedAt) <= Double(window.windowMinutes * 60) + 60
        else { outlook = .inconsistent; return }
        guard window.resetsAt > now else { outlook = .expired; return }
        guard now.timeIntervalSince(window.observedAt) < Self.freshness else { outlook = .stale; return }
        if window.usedPercent == 100 { outlook = .exhausted; return }

        let start = max(window.observedAt.addingTimeInterval(-Self.horizon),
                        window.resetsAt.addingTimeInterval(-Double(window.windowMinutes * 60) - 60))
        var readings: [Date: Double] = [:]
        for sample in samples + [window] where sample.windowMinutes == window.windowMinutes
                && sample.resetsAt == window.resetsAt && sample.observedAt >= start {
            guard sample.observedAt <= window.observedAt, (0...100).contains(sample.usedPercent),
                  readings[sample.observedAt].map({ $0 == sample.usedPercent }) ?? true
            else { outlook = .inconsistent; return }
            readings[sample.observedAt] = sample.usedPercent
        }

        // Walk backwards only through continuous activity. A long lunch or
        // overnight gap must neither dilute nor inflate the new session's rate.
        var earliest = window.observedAt
        var firstUsed = window.usedPercent
        var minutes = Set<Double>()
        for (date, used) in readings.sorted(by: { $0.key > $1.key }) {
            if earliest.timeIntervalSince(date) > Self.minimumSpan { break }
            guard used <= firstUsed else { outlook = .inconsistent; return }
            minutes.insert(floor(date.timeIntervalSince1970 / 60))
            earliest = date
            firstUsed = used
        }
        observations = minutes.count
        span = window.observedAt.timeIntervalSince(earliest)
        guard observations >= 3, span >= Self.minimumSpan else { return }

        // Use net movement over the whole span. A rounded percentage jumping
        // by one point in one minute is a poor estimate of a sustained rate.
        let rate = (window.usedPercent - firstUsed) / span
        guard rate > 0 else { outlook = .steady; return }
        pointsPerHour = rate * 3600
        let untilReset = window.resetsAt.timeIntervalSince(window.observedAt)
        let left = window.remainingPercent - rate * untilReset
        if left >= 0 {
            outlook = .throughReset(remaining: left)
        } else {
            let date = window.observedAt.addingTimeInterval(window.remainingPercent / rate)
            // The estimate has passed without a new observation. Never claim
            // that an account is empty based solely on a projection.
            outlook = date > now ? .beforeReset(at: date) : .stale
        }
    }

    /// Recompute at boundaries even when no source is writing. These times
    /// drive presentation only and never initiate a provider read.
    var deadlines: [Date] {
        var dates = [window.resetsAt, window.observedAt.addingTimeInterval(Self.freshness)]
        if case .beforeReset(let date) = outlook { dates.append(date) }
        return dates.filter { $0.timeIntervalSince1970.isFinite }
    }
}

extension CodexRateLimits {
    func forecasts(at now: Date) -> [AllowanceForecast] {
        [showsFiveHour ? fiveHour : nil, weekly].compactMap { $0 }.map {
            AllowanceForecast(window: $0, samples: consumptionSamples ?? [], now: now)
        }
    }
}

/// Predict the next seven days from non-overlapping, completed local weeks.
/// A full week contains each weekday once. The median resists a single burst.
/// No history is inferred before the first recorded day of activity.
struct WeeklyTokenForecast: Equatable {
    let weeks: [Int]
    var expected: Int {
        let sorted = weeks.sorted()
        let middle = sorted.count / 2
        if sorted.count % 2 == 1 { return sorted[middle] }
        return sorted[middle - 1] + (sorted[middle] - sorted[middle - 1]) / 2
    }

    init?(days: [DailyUsage], now: Date, calendar: Calendar = .current) {
        let today = calendar.startOfDay(for: now)
        guard let earliest = days.filter({ $0.usage.total > 0 }).map(\.date).min() else { return nil }
        var totals: [Int] = []
        for offset in 1...4 {
            guard let start = calendar.date(byAdding: .day, value: -7 * offset, to: today),
                  let end = calendar.date(byAdding: .day, value: 7, to: start),
                  calendar.startOfDay(for: earliest) <= start else { break }
            var count = 0
            for day in days where day.date >= start && day.date < end {
                let (sum, overflow) = count.addingReportingOverflow(day.usage.total)
                guard day.usage.total >= 0, day.legacyCoverageIncomplete != true, !overflow else { return nil }
                count = sum
            }
            totals.append(count)
        }
        guard totals.count >= 3, totals.contains(where: { $0 > 0 }) else { return nil }
        weeks = totals.reversed()
    }
}
