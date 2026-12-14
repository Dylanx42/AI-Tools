import AppKit
import SwiftUI

enum WorkbenchTheme: String, CaseIterable {
    case system, light, dark

    var title: String {
        switch self {
        case .system: "跟随系统"
        case .light: "暖纸浅色"
        case .dark: "暖纸深色"
        }
    }

    fileprivate var appearanceName: NSAppearance.Name? {
        switch self {
        case .system: nil
        case .light: .aqua
        case .dark: .darkAqua
        }
    }
}

@MainActor
final class WorkbenchThemeSelection: ObservableObject {
    static let shared = WorkbenchThemeSelection()
    static let preferenceKey = "workbenchAppearanceTheme"
    @Published private(set) var current: WorkbenchTheme = .system

    func select(_ theme: WorkbenchTheme) {
        ThemePaletteState.shared.set(theme)
        if let app = NSApp, app.appearance?.name != theme.appearanceName {
            app.appearance = theme.appearanceName.flatMap { NSAppearance(named: $0) }
        }
        if current != theme { current = theme }
    }

    func restore(from defaults: UserDefaults) {
        select(defaults.string(forKey: Self.preferenceKey).flatMap(WorkbenchTheme.init(rawValue:)) ?? .system)
    }

    func save(_ theme: WorkbenchTheme, to defaults: UserDefaults) {
        defaults.set(theme.rawValue, forKey: Self.preferenceKey)
        select(theme)
    }
}

/// AppKit can resolve dynamic NSColors outside of SwiftUI's main-actor update.
final class ThemePaletteState: @unchecked Sendable {
    static let shared = ThemePaletteState()
    private let lock = NSLock()
    private var theme: WorkbenchTheme = .system

    func get() -> WorkbenchTheme {
        lock.lock()
        defer { lock.unlock() }
        return theme
    }

    func set(_ value: WorkbenchTheme) {
        lock.lock()
        defer { lock.unlock() }
        theme = value
    }
}

enum ThemeColorRole: Int, CaseIterable {
    case paper, panel, sidebar, text, secondary, accent, onAccent, border, selection

    case healthy, warning, failure, signal, reference, checked, tick

    private static let light: [UInt32] = [
        0xFAF8F3, 0xFFFEFB, 0xF1EEE7, 0x2D2A24, 0x676259, 0x9E4A33, 0xFFFFFF, 0xDFDAD0, 0xF0E3D9,
        0x207858, 0xB4590C, 0xBB392B, 0xD0582C, 0x8394AB, 0x9E4A33, 0xFFFFFF
    ]
    private static let dark: [UInt32] = [
        0x24231F, 0x2B2A26, 0x201F1C, 0xF0EEE7, 0xBCB7AC, 0xECA48A, 0x2B1B14, 0x48453F, 0x422F27,
        0x65D5AC, 0xF6B35F, 0xFF8174, 0xFF9161, 0xA1B2C8, 0xB45A40, 0xFFFFFF
    ]

    func color(for theme: WorkbenchTheme, appearance: NSAppearance) -> NSColor {
        let appearanceName = theme.appearanceName ?? appearance.bestMatch(from: [.darkAqua, .aqua])
        let palette = appearanceName == .darkAqua ? Self.dark : Self.light
        let hex = palette[rawValue]
        return NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
                       green: CGFloat((hex >> 8) & 255) / 255,
                       blue: CGFloat(hex & 255) / 255, alpha: 1)
    }

    var adaptive: NSColor {
        NSColor(name: nil) { appearance in
            color(for: ThemePaletteState.shared.get(), appearance: appearance)
        }
    }

    var swiftUI: Color { Color(nsColor: adaptive) }

    func swiftUI(for theme: WorkbenchTheme) -> Color {
        Color(nsColor: NSColor(name: NSColor.Name("toolbox.\(theme.rawValue).\(rawValue)")) {
            color(for: theme, appearance: $0)
        })
    }
}

private struct WorkbenchThemeKey: EnvironmentKey {
    static let defaultValue: WorkbenchTheme = .system
}

extension EnvironmentValues {
    var workbenchTheme: WorkbenchTheme {
        get { self[WorkbenchThemeKey.self] }
        set { self[WorkbenchThemeKey.self] = newValue }
    }
}

@MainActor
func refreshTheme(in view: NSView) {
    if let label = view as? NSTextField, let color = label.textColor { label.textColor = color.copy() as? NSColor }
    view.needsDisplay = true
    for child in view.subviews { refreshTheme(in: child) }
}
