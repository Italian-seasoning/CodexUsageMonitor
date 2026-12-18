import AppKit
import SwiftUI

// Stored theme identifiers stay stable across the workspace and WidgetKit.
extension WidgetTheme {
    var usesLightSurface: Bool { self == .runway || self == .frostedWhite }

    var surface: Color {
        switch self {
        case .runway: Color(red: 0.985, green: 0.965, blue: 0.925)
        case .rain: Color(red: 0.095, green: 0.11, blue: 0.09)
        case .crimson: Color(red: 0.15, green: 0.095, blue: 0.13)
        case .classicRed: Color(red: 0.065, green: 0.061, blue: 0.062)
        case .autumn: Color(red: 0.16, green: 0.10, blue: 0.075)
        case .darkGlass: Color(white: 0.105)
        case .frostedWhite: Color(red: 0.99, green: 0.98, blue: 0.95)
        case .monochrome: Color(white: 0.08)
        }
    }

    var ink: Color {
        switch self {
        case .runway: Color(red: 0.64, green: 0.225, blue: 0.085)
        case .rain: Color(red: 0.72, green: 0.86, blue: 0.61)
        case .crimson: Color(red: 1, green: 0.65, blue: 0.76)
        case .classicRed: Color(red: 1, green: 0.34, blue: 0.34)
        case .autumn: Color(red: 1, green: 0.715, blue: 0.44)
        case .darkGlass: Color(red: 0.85, green: 0.79, blue: 0.99)
        case .frostedWhite: Color(red: 0.31, green: 0.27, blue: 0.25)
        case .monochrome: .white
        }
    }
}

struct WidgetStylePalette {
    var primary: Color
    var secondary: Color
    var accent: Color
    var track: Color
    var separator: Color
    var highlight: Color
}

struct CodexWidgetStyledContainer<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    var style: CodexWidgetStyle
    var theme: WidgetTheme
    var monochrome: Bool
    var paintsBackground = false
    @ViewBuilder var content: Content

    var body: some View {
        ZStack {
            if paintsBackground {
                CodexWidgetStyleBackground(style: style, theme: theme, monochrome: monochrome)
            }
            if style == .signalGrid {
                WidgetGridTexture(color: palette.separator)
            }
            content
                .padding(14)
        }
        .foregroundStyle(palette.primary)
    }

    var palette: WidgetStylePalette {
        WidgetStylePalette.make(
            style: style,
            theme: theme,
            monochrome: monochrome,
            colorScheme: colorScheme
        )
    }
}

struct CodexWidgetStyleBackground: View {
    @Environment(\.colorScheme) private var colorScheme
    var style: CodexWidgetStyle
    var theme: WidgetTheme
    var monochrome: Bool

    var body: some View {
        let palette = WidgetStylePalette.make(
            style: style,
            theme: theme,
            monochrome: monochrome,
            colorScheme: colorScheme
        )

        let light = theme.usesLightSurface
        let base = theme.surface
        switch style {
        case .precisionInstrument:
            base.overlay {
                LinearGradient(colors: [palette.accent.opacity(monochrome ? 0 : 0.075), .clear,
                                        .black.opacity(light ? 0.04 : 0.26)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        case .nativeGlass:
            base.overlay {
                LinearGradient(colors: [palette.accent.opacity(monochrome ? 0 : 0.095),
                                        Color.white.opacity(light ? 0.18 : 0.025), .clear],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        case .signalGrid:
            base
        }
    }
}

struct CodexWidgetCustomImageBackground: View {
    var image: NSImage
    var light = false

    var body: some View {
        GeometryReader { geometry in
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: geometry.size.width, height: geometry.size.height)
                .overlay(light ? Color(red: 1, green: 0.97, blue: 0.91).opacity(0.88) : Color.black.opacity(0.38))
                .clipped()
        }
    }
}

extension WidgetStylePalette {
    static func make(
        style: CodexWidgetStyle,
        theme: WidgetTheme,
        monochrome: Bool,
        colorScheme: ColorScheme
    ) -> Self {
        let light = theme.usesLightSurface
        let primary = light ? Color(white: 0.105) : Color(white: 0.975)
        let accent = monochrome || theme == .monochrome ? primary : theme.ink
        return WidgetStylePalette(
            primary: primary,
            secondary: primary.opacity(light ? 0.74 : 0.76),
            accent: accent,
            track: primary.opacity(light ? 0.12 : 0.16),
            separator: primary.opacity(light ? 0.1 : 0.11),
            highlight: theme == .runway && !monochrome ? Color(red: 0.22, green: 0.385, blue: 0.255) : accent
        )
    }
}

private struct WidgetGridTexture: View {
    var color: Color

    var body: some View {
        GeometryReader { geometry in
            Path { path in
                stride(from: 0.0, through: geometry.size.width, by: 18).forEach { x in
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: geometry.size.height))
                }
                stride(from: 0.0, through: geometry.size.height, by: 18).forEach { y in
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: geometry.size.width, y: y))
                }
            }
            .stroke(color.opacity(0.45), lineWidth: 0.5)
        }
        .accessibilityHidden(true)
    }
}
