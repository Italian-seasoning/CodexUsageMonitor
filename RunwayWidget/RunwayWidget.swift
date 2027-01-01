import AppKit
import SwiftUI
import WidgetKit

struct CodexUsageEntry: TimelineEntry {
    var date: Date
    var snapshot: CodexUsageSnapshot
    var configuration: WidgetDisplayConfiguration
}

struct CodexUsageProvider: TimelineProvider {
    func placeholder(in context: Context) -> CodexUsageEntry {
        entry(at: .now, family: context.family)
    }

    func getSnapshot(in context: Context, completion: @escaping (CodexUsageEntry) -> Void) {
        WidgetDataBridge.refreshWidgetCache()
        completion(entry(at: .now, family: context.family))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CodexUsageEntry>) -> Void) {
        WidgetDataBridge.refreshWidgetCache()
        let now = Date.now
        // Recover when a reload was coalesced or missed while the Mac slept.
        completion(Timeline(entries: [entry(at: now, family: context.family)],
                            policy: .after(now.addingTimeInterval(15 * 60))))
    }

    private func entry(at date: Date, family: WidgetFamily) -> CodexUsageEntry {
        let configuration = DesktopWidgetConfigurationsStore.load()
            .configuration(for: family.desktopWidgetSize)
            .normalized()
        return CodexUsageEntry(
            date: date,
            snapshot: CodexUsageSnapshotStore.load(provider: configuration.provider) ?? .empty(for: configuration.provider),
            configuration: configuration
        )
    }
}

struct CodexUsageWidgetView: View {
    @Environment(\.widgetFamily) private var widgetFamily

    var entry: CodexUsageEntry

    var body: some View {
        let customBackground = entry.configuration.backgroundMode == .customImage
            ? NSImage(contentsOf: WidgetBackgroundImageStore.url(for: widgetFamily.desktopWidgetSize))
            : nil

        CodexWidgetFamilyView(
            snapshot: entry.snapshot,
            configuration: entry.configuration,
            size: widgetFamily.cardSize,
            monochrome: entry.configuration.theme == .monochrome,
            now: entry.date
        )
        .containerBackground(for: .widget) {
            if let customBackground {
                CodexWidgetCustomImageBackground(image: customBackground, light: entry.configuration.theme.usesLightSurface)
            } else {
                CodexWidgetStyleBackground(
                    style: entry.configuration.style,
                    theme: entry.configuration.theme,
                    monochrome: entry.configuration.theme == .monochrome
                )
            }
        }
        .id(entry.date)
    }
}

struct RunwayWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: CodexWidgetKind.primary, provider: CodexUsageProvider()) { entry in
            CodexUsageWidgetView(entry: entry)
        }
        .configurationDisplayName(Bundle.main.bundleIdentifier?.contains(".debug.") == true ? "Runway (Debug)" : "Runway")
        .description("Configure each widget size in the Runway app.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

@main
struct RunwayWidgets: WidgetBundle {
    var body: some Widget {
        RunwayWidget()
    }
}

private extension WidgetFamily {
    var desktopWidgetSize: CodexUsageWidgetSize {
        switch self {
        case .systemSmall: .small
        case .systemLarge: .large
        default: .medium
        }
    }

    var cardSize: CodexUsageCardSize {
        switch self {
        case .systemSmall: .small
        case .systemLarge: .large
        default: .medium
        }
    }
}
