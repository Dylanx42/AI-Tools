import AppKit
import SwiftUI

enum WorkbenchTheme: String, CaseIterable {
    case warmPaper, liquidGlass, prism

    var title: String {
        switch self {
        case .warmPaper: "暖纸 · Claude 风格"
        case .liquidGlass: "液态玻璃"
        case .prism: "Prism 棱镜"
        }
    }
}

@MainActor
final class WorkbenchThemeSelection: ObservableObject {
    static let shared = WorkbenchThemeSelection()
    static let preferenceKey = "workbenchAppearanceTheme"
    @Published private(set) var current: WorkbenchTheme = .warmPaper

    func select(_ theme: WorkbenchTheme) {
        guard current != theme else { return }
        ThemePaletteState.shared.set(theme)
        current = theme
    }

    func restore(from defaults: UserDefaults) {
        select(defaults.string(forKey: Self.preferenceKey).flatMap(WorkbenchTheme.init(rawValue:)) ?? .warmPaper)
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
    private var theme: WorkbenchTheme = .warmPaper

    func get() -> WorkbenchTheme { lock.lock(); defer { lock.unlock() }; return theme }
    func set(_ value: WorkbenchTheme) { lock.lock(); defer { lock.unlock() }; theme = value }
}

enum ThemeColorRole: Int, CaseIterable {
    case paper, panel, sidebar, text, secondary, accent, onAccent, border, selection

    func color(for theme: WorkbenchTheme, appearance: NSAppearance) -> NSColor {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let palette: [UInt32]
        switch (theme, dark) {
        case (.warmPaper, false): palette = [0xFAF8F3, 0xFFFEFB, 0xF1EEE7, 0x2D2A24, 0x676259, 0x9E4A33, 0xFFFFFF, 0xDFDAD0, 0xF0E3D9]
        case (.warmPaper, true):  palette = [0x24231F, 0x2B2A26, 0x201F1C, 0xF0EEE7, 0xBCB7AC, 0xECA48A, 0x2B1B14, 0x48453F, 0x422F27]
        case (.liquidGlass, false): palette = [0xE7EFF9, 0xF6FAFF, 0xDFEAF7, 0x172A42, 0x4F6076, 0x245DA8, 0xFFFFFF, 0xB2C4DA, 0xD6E6FB]
        case (.liquidGlass, true):  palette = [0x172638, 0x22364B, 0x1A2A3E, 0xEFF7FF, 0xBCCEE0, 0xA4CDFF, 0x142942, 0x4F6984, 0x2B4666]
        case (.prism, false): palette = [0xF0EDF9, 0xFBFAFF, 0xE9E3F8, 0x27213B, 0x5C526F, 0x6546AC, 0xFFFFFF, 0xCEC3E5, 0xE6DAFF]
        case (.prism, true):  palette = [0x161322, 0x241E35, 0x1E192C, 0xF4EEFF, 0xCEC0E9, 0xCFB4FF, 0x27163F, 0x554870, 0x37284F]
        }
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

    var swiftUI: Color { swiftUI(for: ThemePaletteState.shared.get()) }

    func swiftUI(for theme: WorkbenchTheme) -> Color {
        return Color(nsColor: NSColor(name: NSColor.Name("toolbox.\(theme.rawValue).\(rawValue)")) {
            color(for: theme, appearance: $0)
        })
    }
}

private struct WorkbenchThemeKey: EnvironmentKey {
    static let defaultValue: WorkbenchTheme = .warmPaper
}

extension EnvironmentValues {
    var workbenchTheme: WorkbenchTheme {
        get { self[WorkbenchThemeKey.self] }
        set { self[WorkbenchThemeKey.self] = newValue }
    }
}

/// Keep glass on the control layer, never under scrolling data or status indicators.
enum WorkbenchGlass {
    static func isEnabled(theme: WorkbenchTheme, reduceTransparency: Bool) -> Bool {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) { return theme == .liquidGlass && !reduceTransparency }
        #endif
        return false
    }

    @ViewBuilder static func controls<Content: View>(
        enabled: Bool, @ViewBuilder _ content: () -> Content
    ) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), enabled {
            GlassEffectContainer(spacing: 8) { content() }
        } else {
            content()
        }
        #else
        content()
        #endif
    }
}

extension View {
    @ViewBuilder
    func workbenchGlassControl(enabled: Bool, tint: Color? = nil) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), enabled {
            if let tint {
                self.glassEffect(.regular.tint(tint).interactive(), in: .capsule)
            } else {
                self.glassEffect(.regular.interactive(), in: .capsule)
            }
        } else {
            self
        }
        #else
        self
        #endif
    }
}

/// Decorative only: never intercepts input or covers text and diagnostic evidence.
@MainActor
final class ThemeBackdrop: NSView {
    private let legacy = NSVisualEffectView()
    override init(frame: NSRect) {
        super.init(frame: frame)
        legacy.material = .underWindowBackground
        legacy.blendingMode = .behindWindow
        legacy.state = .active
        legacy.setAccessibilityElement(false)
        legacy.autoresizingMask = [.width, .height]
        addSubview(legacy)
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        legacy.frame = bounds
    }

    func apply(_ theme: WorkbenchTheme) {
        let solid = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        isHidden = theme != .liquidGlass || solid
    }
}

@MainActor
func refreshTheme(in view: NSView) {
    if let backdrop = view as? ThemeBackdrop { backdrop.apply(WorkbenchThemeSelection.shared.current) }
    if let label = view as? NSTextField, let color = label.textColor { label.textColor = color.copy() as? NSColor }
    view.needsDisplay = true
    for child in view.subviews { refreshTheme(in: child) }
}
