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

    func makeBody(configuration: Configuration) -> some View {
        let background = neutral ? WorkbenchPalette.ink : WorkbenchPalette.accent
        let foreground = neutral ? WorkbenchPalette.canvas : Color(nsColor: WorkbenchPalette.onTerracotta)
        return configuration.label
            .font(DiagnosticTypography.body.weight(.semibold))
            .foregroundStyle(isEnabled ? foreground : WorkbenchPalette.muted)
            .padding(.horizontal, 12)
            .frame(minHeight: height)
            .background(isEnabled ? background : WorkbenchPalette.line.opacity(0.45),
                        in: RoundedRectangle(cornerRadius: 7))
            .contentShape(RoundedRectangle(cornerRadius: 7))
            .opacity(configuration.isPressed ? 0.84 : 1)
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
