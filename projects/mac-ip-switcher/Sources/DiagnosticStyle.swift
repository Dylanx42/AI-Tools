import SwiftUI

enum DiagnosticTypography {
    static let bodySize: CGFloat = 13
    static let title = Font.system(size: 22, weight: .medium, design: .serif)
    static let section = Font.system(size: 14, weight: .semibold)
    static let body = Font.system(size: bodySize)
    static let label = Font.system(size: bodySize, weight: .medium)
    static let detail = Font.system(size: 12)
    static let mono = Font.system(size: bodySize, design: .monospaced)
    static let monoDetail = Font.system(size: 12, design: .monospaced)
}

struct DiagnosticPageTitle: View {
    let tab: WorkbenchTab

    var body: some View {
        Text(tab.title)
            .font(DiagnosticTypography.title)
            .foregroundStyle(WorkbenchPalette.ink)
            .fixedSize()
            .accessibilityAddTraits(.isHeader)
    }
}

struct DiagnosticPrimaryButtonStyle: ButtonStyle {
    var neutral = false
    var height: CGFloat = 30
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.workbenchTheme) private var theme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func makeBody(configuration: Configuration) -> some View {
        let background = (neutral ? ThemeColorRole.text : .accent).swiftUI(for: theme)
        let foreground = (neutral ? ThemeColorRole.paper : .onAccent).swiftUI(for: theme)
        let glass = isEnabled && WorkbenchGlass.isEnabled(theme: theme, reduceTransparency: reduceTransparency)
        return configuration.label
            .font(DiagnosticTypography.body.weight(.semibold))
            .foregroundStyle(glass ? ThemeColorRole.text.swiftUI(for: theme)
                             : isEnabled ? foreground : ThemeColorRole.secondary.swiftUI(for: theme))
            .padding(.horizontal, 12)
            .frame(minHeight: height)
            .background {
                if !glass {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(isEnabled ? background : ThemeColorRole.border.swiftUI(for: theme).opacity(0.45))
                }
            }
            .contentShape(Capsule())
            .workbenchGlassControl(enabled: glass, tint: ThemeColorRole.accent.swiftUI(for: theme).opacity(0.25))
            .opacity(!glass && configuration.isPressed ? 0.84 : 1)
            .fixedSize()
    }
}

struct DiagnosticLossText: View {
    let percent: Double?

    var body: some View {
        let value = percent.map { String(format: "%.1f%%", $0) }
        Text(value ?? "—")
            .monospacedDigit()
            .foregroundStyle(tint)
            .accessibilityLabel(value.map { "丢包率 \($0)" } ?? "丢包率暂无采样")
    }

    private var tint: Color {
        guard let percent else { return WorkbenchPalette.muted }
        if percent >= 10 { return .red }
        if percent > 0 { return .orange }
        return WorkbenchPalette.ink
    }
}
