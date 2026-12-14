import SwiftUI

enum DiagnosticTypography {
    static let bodySize: CGFloat = 13
    static let title = Font.system(size: 20, weight: .bold)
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
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(DiagnosticTypography.body.weight(.semibold))
            .foregroundStyle(ThemeColorRole.onAccent.swiftUI)
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(WorkbenchPalette.accent, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .opacity(!isEnabled ? 0.5 : configuration.isPressed ? 0.8 : 1)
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
        if percent >= 10 { return WorkbenchPalette.failure }
        if percent > 0 { return WorkbenchPalette.warning }
        return WorkbenchPalette.ink
    }
}
