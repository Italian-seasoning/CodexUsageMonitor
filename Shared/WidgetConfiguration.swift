import Darwin
import Foundation
import OSLog

enum CodexWidgetKind {
    static let primary = "CodexUsageWidget"
    static let all: Set<String> = [primary]
}

enum WidgetDataBridge {
    static let homeDirectoryURL = getpwuid(getuid())
        .map { URL(fileURLWithPath: String(cString: $0.pointee.pw_dir), isDirectory: true) }
        ?? FileManager.default.homeDirectoryForCurrentUser

    static var currentDirectoryURL: URL {
        migratingLegacyDirectory(at: dataDirectoryURL(
            bundleIdentifier: Bundle.main.bundleIdentifier,
            homeDirectory: homeDirectoryURL
        ))
    }

    /// The main app's data folder, seen from either process. The widget's sandbox
    /// has a read-only exception for it, so the widget can read fresh data even
    /// when copying into the widget container is blocked by macOS.
    static var appDirectoryURL: URL {
        let identifier = Bundle.main.bundleIdentifier.map {
            $0.hasSuffix(".widget3") ? String($0.dropLast(".widget3".count)) : $0
        }
        return dataDirectoryURL(bundleIdentifier: identifier, homeDirectory: homeDirectoryURL)
    }

    static func dataDirectoryURL(bundleIdentifier: String?, homeDirectory: URL) -> URL {
        if let bundleIdentifier, bundleIdentifier.hasSuffix(".widget3") {
            return homeDirectory
                .appendingPathComponent("Library/Containers/\(bundleIdentifier)/Data", isDirectory: true)
                .appendingPathComponent("Library/Application Support/Runway", isDirectory: true)
        }
        return homeDirectory
            .appendingPathComponent(
                bundleIdentifier?.hasSuffix(".debug") == true
                    ? "Library/Application Support/Runway-Debug"
                    : "Library/Application Support/Runway",
                isDirectory: true
            )
    }

    static func migratingLegacyDirectory(at destination: URL) -> URL {
        let legacyName = destination.lastPathComponent.replacingOccurrences(of: "Runway", with: "CodexUsageMonitor")
        let legacy = destination.deletingLastPathComponent().appendingPathComponent(legacyName, isDirectory: true)
        let fileManager = FileManager.default
        guard legacy != destination, fileManager.fileExists(atPath: legacy.path) else { return destination }
        do {
            // Existing Runway data takes precedence; keep older data recoverable.
            if !fileManager.fileExists(atPath: destination.path) {
                try fileManager.moveItem(at: legacy, to: destination)
            }
            if !fileManager.fileExists(atPath: legacy.path) {
                try fileManager.createSymbolicLink(atPath: legacy.path, withDestinationPath: destination.lastPathComponent)
            }
            return destination
        } catch {
            return fileManager.fileExists(atPath: destination.path) ? destination : legacy
        }
    }

    private static let sharedFiles = ["snapshot.json", "claude-snapshot.json", "opencode-snapshot.json",
                                      "desktop-widgets.json", "widget-appearance.json"]

    static func hasReadableData(in directory: URL) -> Bool {
        sharedFiles.contains { FileManager.default.isReadableFile(atPath: directory.appendingPathComponent($0).path) }
    }

    // Only the extension writes its container. The app publishes atomic files
    // in its own support directory and asks WidgetKit for a new timeline.
    static func refreshWidgetCache() {
        if !sync(from: appDirectoryURL, to: currentDirectoryURL) {
            Logger(subsystem: "com.codexusage.CodexUsageMonitor", category: "WidgetRefresh")
                .error("Could not update widget cache. Using available snapshots.")
        }
    }

    @discardableResult
    static func sync(from currentDirectoryURL: URL, to extensionDirectoryURL: URL) -> Bool {
        guard currentDirectoryURL != extensionDirectoryURL else { return true }

        do {
            let fileManager = FileManager.default
            let files = try fileManager.contentsOfDirectory(atPath: currentDirectoryURL.path)
            guard sharedFiles.contains(where: files.contains) else { return false }
            try fileManager.createDirectory(at: extensionDirectoryURL, withIntermediateDirectories: true)

            for name in sharedFiles where files.contains(name) {
                let source = currentDirectoryURL.appendingPathComponent(name)
                try syncFile(from: source, to: extensionDirectoryURL.appendingPathComponent(name))
            }

            let sourceBackgrounds = currentDirectoryURL.appendingPathComponent("widget-backgrounds", isDirectory: true)
            let destinationBackgrounds = extensionDirectoryURL.appendingPathComponent("widget-backgrounds", isDirectory: true)
            let images = files.contains("widget-backgrounds")
                ? try fileManager.contentsOfDirectory(atPath: sourceBackgrounds.path) : []
            for size in CodexUsageWidgetSize.allCases {
                let filename = "\(size.rawValue).jpg"
                let source = sourceBackgrounds.appendingPathComponent(filename)
                let destination = destinationBackgrounds.appendingPathComponent(filename)
                guard images.contains(filename) else {
                    if fileManager.fileExists(atPath: destination.path) {
                        try fileManager.removeItem(at: destination)
                    }
                    continue
                }
                try fileManager.createDirectory(at: destinationBackgrounds, withIntermediateDirectories: true)
                try syncFile(from: source, to: destination)
            }
            return true
        } catch {
            return false
        }
    }

    private static func syncFile(from source: URL, to destination: URL) throws {
        // Most refreshes only change the snapshot. Do not rewrite images/settings.
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        if (try? Data(contentsOf: destination, options: .mappedIfSafe)) == data { return }
        try data.write(to: destination, options: .atomic)
    }

}

enum CodexWidgetFamily: String, Codable, CaseIterable, Identifiable, Sendable {
    case limits
    case usagePulse
    case costLens
    case modelMix
    case headroomImpact
    case sessionLive
    case dashboard

    var id: Self { self }
}

enum CodexWidgetStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case precisionInstrument
    case nativeGlass
    case signalGrid

    var id: Self { self }
}

enum DashboardArrangement: String, Codable, CaseIterable, Identifiable, Sendable {
    case balanced
    case limitsFirst
    case activityFirst

    var id: Self { self }
}

enum WidgetPresetMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case rain
    case autumn
    case christmas
    case summer
    case classicRed
    case darkGlass
    case frosted
    case signal
    case saved
    case custom

    var id: Self { self }

    func presentation(
        savedPreset: SavedWidgetPreset? = nil,
        customStyle: CodexWidgetStyle = .precisionInstrument,
        customTheme: WidgetTheme = .crimson
    ) -> (style: CodexWidgetStyle, theme: WidgetTheme) {
        switch self {
        case .rain: (.nativeGlass, .rain)
        case .autumn: (.nativeGlass, .autumn)
        case .christmas: (.nativeGlass, .christmas)
        case .summer: (.precisionInstrument, .crimson)
        case .classicRed: (.precisionInstrument, .classicRed)
        case .darkGlass: (.nativeGlass, .darkGlass)
        case .frosted: (.nativeGlass, .frostedWhite)
        case .signal: (.signalGrid, .darkGlass)
        case .saved: (savedPreset?.style ?? .precisionInstrument, savedPreset?.theme ?? .crimson)
        case .custom: (customStyle, customTheme)
        }
    }
}

struct SavedWidgetPreset: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var name: String
    var style: CodexWidgetStyle
    var theme: WidgetTheme
}

enum SavedWidgetPresetStore {
    static let url = WidgetDataBridge.currentDirectoryURL
        .appendingPathComponent("widget-presets.json")

    static func load() -> [SavedWidgetPreset] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([SavedWidgetPreset].self, from: data)) ?? []
    }

    @discardableResult
    static func save(_ presets: [SavedWidgetPreset]) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try JSONEncoder().encode(presets).write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

enum WidgetBackgroundMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case styled
    case customImage

    var id: Self { self }
}

struct WidgetDisplayConfiguration: Codable, Equatable, Sendable {
    var family: CodexWidgetFamily
    var style: CodexWidgetStyle
    var theme: WidgetTheme
    var period: UsagePeriod
    var dashboardArrangement: DashboardArrangement
    var background: WidgetBackgroundMode? = nil
    /// nil means Codex, so configurations saved before Claude and OpenCode support still decode.
    var source: UsageProvider? = nil

    var provider: UsageProvider {
        get { source ?? .codex }
        set { source = newValue == .codex ? nil : newValue }
    }

    var backgroundMode: WidgetBackgroundMode {
        get { background ?? .styled }
        set { background = newValue == .styled ? nil : newValue }
    }

    func normalized() -> Self {
        var result = self
        if family != .dashboard {
            result.dashboardArrangement = .balanced
        }
        return result
    }

    func applying(_ appearance: WidgetAppearanceSelection?) -> Self {
        guard let appearance else { return self }
        var result = self
        result.style = appearance.style
        result.theme = appearance.theme
        return result
    }
}

struct DesktopWidgetConfigurations: Codable, Equatable, Sendable {
    var small: WidgetDisplayConfiguration
    var medium: WidgetDisplayConfiguration
    var large: WidgetDisplayConfiguration

    static func defaults(appearance: WidgetAppearanceSelection? = nil) -> Self {
        let style = appearance?.style ?? .precisionInstrument
        let theme = appearance?.theme ?? .crimson
        return Self(
            small: .init(
                family: .limits,
                style: style,
                theme: theme,
                period: .today,
                dashboardArrangement: .balanced
            ),
            medium: .init(
                family: .usagePulse,
                style: style,
                theme: theme,
                period: .sevenDays,
                dashboardArrangement: .balanced
            ),
            large: .init(
                family: .dashboard,
                style: style,
                theme: theme,
                period: .sevenDays,
                dashboardArrangement: .balanced
            )
        )
    }

    func configuration(for size: CodexUsageWidgetSize) -> WidgetDisplayConfiguration {
        switch size {
        case .small: small
        case .medium: medium
        case .large: large
        }
    }

    mutating func set(_ configuration: WidgetDisplayConfiguration, for size: CodexUsageWidgetSize) {
        switch size {
        case .small: small = configuration.normalized()
        case .medium: medium = configuration.normalized()
        case .large: large = configuration.normalized()
        }
    }
}

enum DesktopWidgetConfigurationsStore {
    private static let logger = Logger(
        subsystem: "com.codexusage.CodexUsageMonitor",
        category: "WidgetConfiguration"
    )

    static let url = WidgetDataBridge.currentDirectoryURL
        .appendingPathComponent("desktop-widgets.json")

    static func load() -> DesktopWidgetConfigurations {
        let appURL = WidgetDataBridge.appDirectoryURL.appendingPathComponent(url.lastPathComponent)
        let candidates = appURL == url ? [url] : [appURL, url]
        guard let configurations = candidates.lazy.compactMap({ candidate -> DesktopWidgetConfigurations? in
            guard let data = try? Data(contentsOf: candidate) else { return nil }
            return try? JSONDecoder().decode(DesktopWidgetConfigurations.self, from: data)
        }).first
        else {
            logger.error("Could not load desktop widget configuration")
            return .defaults(appearance: WidgetAppearanceSelectionStore.load())
        }
        logger.notice(
            "Loaded medium widget: \(configurations.medium.family.rawValue, privacy: .public), \(configurations.medium.style.rawValue, privacy: .public), \(configurations.medium.theme.rawValue, privacy: .public), \(configurations.medium.backgroundMode.rawValue, privacy: .public)"
        )
        return configurations
    }

    @discardableResult
    static func save(_ configurations: DesktopWidgetConfigurations) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try JSONEncoder().encode(configurations).write(to: url, options: .atomic)
            return load() == configurations
        } catch {
            return false
        }
    }
}

enum WidgetBackgroundImageStore {
    static let directoryURL = DesktopWidgetConfigurationsStore.url
        .deletingLastPathComponent()
        .appendingPathComponent("widget-backgrounds", isDirectory: true)

    static func url(for size: CodexUsageWidgetSize) -> URL {
        directoryURL.appendingPathComponent("\(size.rawValue).jpg")
    }
}

struct WidgetAppearanceSelection: Codable, Equatable, Sendable {
    var style: CodexWidgetStyle
    var theme: WidgetTheme
}

enum WidgetAppearanceSelectionStore {
    static let url = WidgetDataBridge.currentDirectoryURL
        .appendingPathComponent("widget-appearance.json")

    static func load() -> WidgetAppearanceSelection? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WidgetAppearanceSelection.self, from: data)
    }

    @discardableResult
    static func save(_ selection: WidgetAppearanceSelection?) -> Bool {
        do {
            if let selection {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(selection).write(to: url, options: .atomic)
            } else if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            return load() == selection
        } catch {
            return false
        }
    }
}
