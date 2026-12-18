import AppKit
import SwiftUI

/// Runway's single source for type, spacing, radius and surfaces.
/// Views use these tokens instead of literals so every screen reads as one app.
enum AppTypeScale {
    static let micro: CGFloat = 10
    static let caption: CGFloat = 11
    static let label: CGFloat = 12
    static let body: CGFloat = 13
    static let sectionTitle: CGFloat = 14
    static let pageTitle: CGFloat = 18
    static let value: CGFloat = 22
    static let display: CGFloat = 30
}

enum AppSpacing {
    static let xxs: CGFloat = 4
    static let xs: CGFloat = 8
    static let sm: CGFloat = 12
    static let md: CGFloat = 16
    static let lg: CGFloat = 24
    static let xl: CGFloat = 32
}

enum AppRadius {
    /// Bars, chips and small marks.
    static let small: CGFloat = 8
    /// Buttons, fields and rows.
    static let control: CGFloat = 10
    /// Cards and grouped panels.
    static let card: CGFloat = 14
    /// Window-level glass: navigation rail and workspace.
    static let panel: CGFloat = 22
}

enum AppSection: String, CaseIterable, Identifiable {
    case overview
    case analysis
    case history
    case sessions
    case models
    case widgets
    case settings

    var id: Self { self }

    var title: String {
        switch self {
        case .overview: "Overview"
        case .analysis: "Activity"
        case .history: "Trends"
        case .sessions: "Sessions"
        case .models: "Models"
        case .widgets: "Widgets"
        case .settings: "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .overview: "house"
        case .analysis: "waveform.path.ecg"
        case .history: "chart.bar.xaxis"
        case .sessions: "bubble.left.and.bubble.right"
        case .models: "cpu"
        case .widgets: "square.grid.2x2"
        case .settings: "gearshape"
        }
    }
}

struct AnalysisSelection: Equatable {
    var period: UsagePeriod = .today
    var measure: UsageMeasure = .tokens
    var usesCustomDates = false
    var startDate: Date = Calendar.current.date(byAdding: .day, value: -6, to: .now) ?? .now
    var endDate: Date = .now
}

struct InspectorSection<Content: View>: View {
    var title: String
    var subtitle: String? = nil
    var subtitleInline = false
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            if subtitleInline {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: AppSpacing.xs) {
                        Text(title)
                            .font(.system(size: AppTypeScale.sectionTitle, weight: .semibold))
                        if let subtitle {
                            Text(subtitle)
                                .font(.system(size: AppTypeScale.caption))
                                .foregroundStyle(AppPalette.muted)
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    labels
                }
            } else {
                labels
            }
            content
        }
        .padding(AppSpacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .appGlassPanel(cornerRadius: AppRadius.card)
    }

    private var labels: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: AppTypeScale.sectionTitle, weight: .semibold))
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: AppTypeScale.caption))
                    .foregroundStyle(AppPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct WorkspaceStat: View {
    var title: String
    var value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: AppTypeScale.caption, weight: .medium))
                .foregroundStyle(AppPalette.muted)
            Text(value)
                .font(.system(size: 17, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.8)
                .help(value)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

struct FractionBar: View {
    var fraction: Double
    var tint: Color
    var body: some View {
        GeometryReader { geometry in
            Capsule().fill(AppPalette.chartTrack)
                .overlay(alignment: .leading) {
                    Capsule().fill(tint)
                        .frame(width: geometry.size.width * CGFloat(min(1, max(0, fraction))))
                }
        }
        .frame(height: 5)
        .accessibilityHidden(true)
    }
}


@MainActor
enum AppPalette {
    static var windowTint: Color {
        RunwayApp.sharedSettingsModel.settings.appTheme.windowTint
    }
    static var divider: Color {
        RunwayApp.sharedSettingsModel.settings.appTheme.panelBorder
    }
    static let text = Color.primary
    static var muted: Color {
        Color.primary.opacity(0.82)
    }
    static var gradientLeading: Color {
        RunwayApp.sharedSettingsModel.settings.appTheme.gradientLeading
    }
    static var panelTint: Color {
        RunwayApp.sharedSettingsModel.settings.appTheme.panelTint
    }
    static var panelBorder: Color {
        RunwayApp.sharedSettingsModel.settings.appTheme.panelBorder
    }
    static var accent: Color {
        RunwayApp.sharedSettingsModel.settings.appTheme.accent
    }

    static var chartAccent: Color {
        RunwayApp.sharedSettingsModel.settings.appTheme.chartAccent
    }

    static var chartTrack: Color { text.opacity(0.12) }
    static let positive = Color(red: 0.28, green: 0.84, blue: 0.52)
}

extension AppTheme {
    var colorScheme: ColorScheme { self == .runway ? .light : .dark }

    var label: String {
        switch self {
        case .crimson: "Summer"
        case .classicRed: "Classic Red"
        case .graphite: "Graphite"
        case .rain: "Vancouver Rain"
        case .autumn: "Autumn"
        case .runway: "Runway Glass"
        }
    }

    var accent: Color {
        switch self {
        case .crimson: Color(red: 0.12, green: 0.78, blue: 0.76)
        case .classicRed: Color(red: 0.98, green: 0.16, blue: 0.21)
        case .graphite: Color(red: 0.42, green: 0.67, blue: 1)
        case .rain: Color(red: 0.48, green: 0.76, blue: 0.91)
        case .autumn: Color(red: 0.96, green: 0.64, blue: 0.35)
        case .runway: Color(red: 0.73, green: 0.29, blue: 0.055)
        }
    }

    /// Thin marks need more luminance than a filled control, especially on
    /// translucent dark themes. Multiseries colors keep their identity across themes.
    var chartAccent: Color {
        switch self {
        case .classicRed: Color(red: 1, green: 0.46, blue: 0.48)
        case .graphite: Color(red: 0.48, green: 0.73, blue: 1)
        case .crimson: Color(red: 0.22, green: 0.84, blue: 0.80)
        case .autumn: Color(red: 1, green: 0.70, blue: 0.39)
        case .runway, .rain: accent
        }
    }

    func agentColor(_ provider: UsageProvider) -> Color {
        let light = self == .runway
        switch provider {
        case .codex:
            return light ? Color(red: 0.025, green: 0.40, blue: 0.47)
                         : Color(red: 0.40, green: 0.80, blue: 0.94)
        case .claude:
            return light ? Color(red: 0.70, green: 0.28, blue: 0.04)
                         : Color(red: 1, green: 0.67, blue: 0.40)
        case .opencode:
            return light ? Color(red: 0.45, green: 0.26, blue: 0.65)
                         : Color(red: 0.79, green: 0.70, blue: 1)
        }
    }

    var windowTint: Color {
        switch self {
        case .crimson: Color(red: 0.015, green: 0.12, blue: 0.15).opacity(0.72)
        case .classicRed: Color(red: 0.035, green: 0.033, blue: 0.038).opacity(0.82)
        case .graphite: Color(red: 0.035, green: 0.045, blue: 0.07).opacity(0.76)
        case .rain: Color(red: 0.035, green: 0.09, blue: 0.16).opacity(0.74)
        case .autumn: Color(red: 0.13, green: 0.075, blue: 0.055).opacity(0.7)
        case .runway: Color(red: 1, green: 0.98, blue: 0.945).opacity(0.82)
        }
    }

    var panelTint: Color {
        switch self {
        case .crimson: Color(red: 0.02, green: 0.21, blue: 0.24).opacity(0.26)
        case .classicRed: Color(red: 0.11, green: 0.105, blue: 0.115).opacity(0.34)
        case .graphite: Color(red: 0.075, green: 0.095, blue: 0.14).opacity(0.3)
        case .rain, .autumn: accent.opacity(0.055)
        case .runway: Color(red: 1, green: 0.97, blue: 0.91).opacity(0.22)
        }
    }

    var panelBorder: Color {
        switch self {
        case .crimson: accent.opacity(0.2)
        case .classicRed: Color.white.opacity(0.1)
        case .graphite: accent.opacity(0.16)
        case .rain, .autumn: Color.white.opacity(0.15)
        case .runway: Color(red: 0.45, green: 0.31, blue: 0.21).opacity(0.16)
        }
    }

    var muted: Color {
        .secondary
    }

    var gradientLeading: Color {
        switch self {
        case .crimson: Color(red: 1, green: 0.68, blue: 0.27)
        case .classicRed: Color(red: 1, green: 0.36, blue: 0.28)
        case .graphite: Color(red: 0.3, green: 0.42, blue: 0.64)
        case .rain: Color(red: 0.26, green: 0.43, blue: 0.51)
        case .autumn: Color(red: 0.63, green: 0.30, blue: 0.15)
        case .runway: Color(red: 0.57, green: 0.36, blue: 0.76)
        }
    }
}

struct WindowBackdrop: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var light = false

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = .active
        view.isEmphasized = !light
        if light { view.appearance = NSAppearance(named: .aqua) }
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
        nsView.isEmphasized = !light
    }
}

extension View {
    @ViewBuilder
    func appGlassPanel(cornerRadius: CGFloat = AppRadius.card) -> some View {
        background(AppPalette.panelTint, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(AppPalette.panelBorder, lineWidth: 1)
            }
    }
}
