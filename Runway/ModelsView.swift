import SwiftUI

/// Aggregate once for the list. The amount, rank and denominator all use the
/// same field, including a reported cost when one is available.
struct ModelComparison {
    enum Metric: String, CaseIterable, Identifiable {
        case tokens = "Tokens"
        case cost = "API estimate"
        var id: Self { self }
        func amount(_ model: ModelUsage) -> Double? {
            self == .tokens ? Double(model.usage.total) : model.availableCostEstimateUSD
        }
    }

    let models: [ModelUsage]
    let unpriced: Int
    let total: Double
    let metric: Metric

    init(snapshot: CodexUsageSnapshot, period: UsagePeriod, metric: Metric,
         calendar: Calendar = .current, now: Date = .now) {
        self.metric = metric
        let dates = Set(snapshot.summary(for: period, calendar: calendar, now: now).days.map {
            calendar.startOfDay(for: $0.date)
        })
        var grouped: [String: ModelUsage] = [:]
        for day in snapshot.dailyModelUsage where day.date <= now && dates.contains(calendar.startOfDay(for: day.date)) {
            for model in day.models {
                guard var item = grouped[model.id] else { grouped[model.id] = model; continue }
                item.usage.add(model.usage)
                item.turns += model.turns
                item.estimatedCostUSD += model.estimatedCostUSD
                if let first = item.reportedCostUSD, let next = model.reportedCostUSD {
                    item.reportedCostUSD = first + next
                } else {
                    item.reportedCostUSD = nil
                }
                grouped[model.id] = item
            }
        }
        let all = period == .lifetime && snapshot.dailyModelUsage.isEmpty
            ? snapshot.modelUsage ?? [] : Array(grouped.values)
        unpriced = all.filter { $0.availableCostEstimateUSD == nil }.count
        models = all.filter { metric.amount($0) != nil }.sorted { left, right in
            let lhs = metric.amount(left) ?? 0
            let rhs = metric.amount(right) ?? 0
            return lhs == rhs ? left.id < right.id : lhs > rhs
        }
        total = models.compactMap(metric.amount).reduce(0, +)
    }

    func share(_ model: ModelUsage) -> Double {
        total > 0 ? (metric.amount(model) ?? 0) / total : 0
    }

    func formatted(_ value: Double, exact: Bool = false) -> String {
        let measure: UsageMeasure = metric == .tokens ? .tokens : .apiEquivalentCost
        return measure.format(value, exact: exact)
    }
}

struct ModelsView: View {
    var snapshot: CodexUsageSnapshot
    var health: SnapshotHealth
    @State private var period = UsagePeriod.sevenDays
    @State private var metric = ModelComparison.Metric.tokens

    var body: some View {
        let comparison = ModelComparison(snapshot: snapshot, period: period, metric: metric)
        ScrollView {
            VStack(alignment: .leading, spacing: AppSpacing.md) {
                Picker("Period", selection: $period) {
                    ForEach(UsagePeriod.allCases) { period in
                        Text(period.title).tag(period)
                    }
                }
                .pickerStyle(.segmented).labelsHidden()
                .accessibilityLabel("Period")

                HStack(alignment: .firstTextBaseline, spacing: AppSpacing.xs) {
                    Text(comparison.models.isEmpty ? "—" : comparison.formatted(comparison.total))
                        .font(.system(size: 32, weight: .semibold))
                        .tracking(-0.8).monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
                        .help(comparison.formatted(comparison.total, exact: true))
                    Spacer(minLength: 0)
                    Picker("Compare by", selection: $metric) {
                        ForEach(ModelComparison.Metric.allCases) { option in
                            Text(option.rawValue).tag(option)
                        }
                    }
                    .pickerStyle(.segmented).fixedSize().labelsHidden()
                    .accessibilityLabel("Compare by")
                }
                if comparison.models.isEmpty {
                    ContentUnavailableView(
                        metric == .tokens ? "No attributed models" : "No priced models",
                        systemImage: "cpu",
                        description: Text(snapshot.hasUsage ? "Try another period or compare local token counts." : health.detail)
                    )
                    .frame(maxWidth: .infinity)
                } else {
                    Text(metric == .tokens ? "Local tokens by model" : "API-equivalent estimate by model")
                        .font(.system(size: AppTypeScale.label, weight: .medium))
                        .foregroundStyle(AppPalette.muted)
                    VStack(spacing: AppSpacing.md) {
                        ForEach(comparison.models) { model in
                            modelRow(model, in: comparison)
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("\(metric.rawValue) share for \(period.title)")
                }
                if comparison.unpriced > 0 {
                    Text("Models without a recorded rate are excluded from API estimates.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                pricingNotes
            }
            .padding(.top, AppSpacing.xs)
            .padding(.horizontal, AppSpacing.md)
            .padding(.bottom, AppSpacing.md)
        }
    }

    private func modelRow(_ model: ModelUsage, in comparison: ModelComparison) -> some View {
        let name = ModelPricingCatalog.displayName(for: model.model)
        let fraction = comparison.share(model)
        let percent = fraction > 0 && fraction < 0.01 ? "<1%" : fraction.formatted(.percent.precision(.fractionLength(0)))
        let amount = metric.amount(model) ?? 0
        let secondary = metric == .tokens
            ? model.availableCostEstimateUSD.map { UsageMeasure.apiEquivalentCost.format($0) + " API est." } ?? "Unpriced"
            : "\(model.usage.total.compactTokenString) tokens"
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: AppSpacing.xs) {
                Text(name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(name)
                Spacer(minLength: 0)
                Text(comparison.formatted(amount)).monospacedDigit().fontWeight(.semibold)
                    .fixedSize().help(comparison.formatted(amount, exact: true))
                Text(percent).monospacedDigit().foregroundStyle(AppPalette.muted)
                    .frame(width: 44, alignment: .trailing)
            }
            FractionBar(fraction: fraction, tint: AppPalette.chartAccent)
            Text("\(model.turns.formatted()) \(model.turns == 1 ? "request" : "requests") · \(secondary)")
                .font(.system(size: AppTypeScale.caption)).monospacedDigit()
                .foregroundStyle(AppPalette.muted)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(name)
        .accessibilityValue("\(comparison.formatted(amount, exact: true)) \(metric.rawValue.lowercased()), \(percent) of total, \(model.turns) requests, \(secondary)")
    }

    private var pricingNotes: some View {
        DisclosureGroup("About API estimates") {
            VStack(alignment: .leading, spacing: AppSpacing.xs) {
                Text("Runway uses local model usage and recorded rates. Your subscription bill can differ.")
                if snapshot.provider == .codex {
                    Text("Reserve activity is attributed to the recorded model. Remaining allowance is shown in Activity.")
                    Link("OpenAI pricing", destination: URL(string: ModelPricingCatalog.sourceURL)!)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, AppSpacing.xs)
        }
        .font(.system(size: AppTypeScale.label, weight: .medium))
    }
}
