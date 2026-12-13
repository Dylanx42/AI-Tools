import SwiftUI

enum WorkbenchTab: Int, CaseIterable {
    case network, pingTop, mtr, nmap, joint

    static var diagnostics: [Self] { [.pingTop, .mtr, .nmap, .joint] }

    var title: String {
        switch self {
        case .network: "网络配置"
        case .pingTop: "批量 Ping"
        case .mtr: "路径追踪"
        case .nmap: "端口检测"
        case .joint: "综合诊断"
        }
    }
}

@MainActor final class WorkbenchSelection: ObservableObject {
    @Published var index = 0
}

struct WorkbenchNavigation: View {
    @ObservedObject private var theme = WorkbenchThemeSelection.shared
    @ObservedObject private var icon = WorkbenchIconSelection.shared
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ObservedObject var selection: WorkbenchSelection
    let select: (Int) -> Void
    let selectTheme: (WorkbenchTheme) -> Void
    let selectIcon: (WorkbenchIcon) -> Void

    static let height: CGFloat = 57

    private var glass: Bool {
        WorkbenchGlass.isEnabled(theme: theme.current, reduceTransparency: reduceTransparency)
    }

    var body: some View {
        WorkbenchGlass.controls(enabled: glass) {
            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    ForEach(WorkbenchTab.allCases, id: \.self) { item in
                        tab(item)
                    }
                }
                .padding(3)
                .background {
                    if !glass {
                        Capsule().fill(WorkbenchPalette.surface)
                            .overlay { Capsule().strokeBorder(WorkbenchPalette.line) }
                    }
                }

                Spacer(minLength: 5)
                themeMenu
            }
        }
        .padding(.horizontal, 14)
        .frame(height: Self.height)
        .background {
            switch theme.current {
            case .warmPaper:
                WorkbenchPalette.canvas
            case .liquidGlass:
                if reduceTransparency { WorkbenchPalette.canvas }
                else if glass { WorkbenchPalette.canvas.opacity(0.26) }
                else {
                    Rectangle().fill(.regularMaterial)
                        .overlay { WorkbenchPalette.canvas.opacity(0.62) }
                }
            case .prism:
                LinearGradient(colors: [WorkbenchPalette.selectionTint, WorkbenchPalette.surface, WorkbenchPalette.canvas],
                               startPoint: .leading, endPoint: .trailing)
            }
        }
        .overlay(alignment: .bottom) { WorkbenchPalette.line.frame(height: 1).allowsHitTesting(false) }
    }

    private var themeMenu: some View {
        Menu {
            ForEach(WorkbenchTheme.allCases, id: \.self) { value in
                Button { selectTheme(value) } label: {
                    if theme.current == value { Label(value.title, systemImage: "checkmark") }
                    else { Text(value.title) }
                }
            }
            Divider()
            Menu("应用图标") {
                Picker("应用图标", selection: Binding(get: { icon.current }, set: selectIcon)) {
                    ForEach(WorkbenchIcon.allCases, id: \.self) { value in
                        Label {
                            Text(value.title)
                        } icon: {
                            Image(nsImage: value.previewImage()).renderingMode(.original)
                        }
                        .tag(value)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        } label: {
            Label {
                Text("主题")
            } icon: {
                Image(nsImage: icon.current.previewImage()).renderingMode(.original)
            }
            .font(.system(size: 12, weight: .semibold))
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 6)
        .workbenchGlassControl(enabled: glass)
        .accessibilityLabel("外观主题与应用图标")
    }

    private func tab(_ item: WorkbenchTab) -> some View {
        let active = selection.index == item.rawValue
        let icon = switch item {
        case .network: "network"
        case .pingTop: "waveform.path"
        case .mtr: "point.topleft.down.to.point.bottomright.curvepath"
        case .nmap: "rectangle.connected.to.line.below"
        case .joint: "list.bullet.clipboard"
        }
        return Button {
            select(item.rawValue)
        } label: {
            Label(item.title, systemImage: icon)
                .font(.system(size: 13, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? WorkbenchPalette.ink : WorkbenchPalette.muted)
                .fixedSize()
                .padding(.horizontal, 11)
                .frame(height: 34)
                .background {
                    if active && !glass {
                        Capsule().fill(WorkbenchPalette.selectionTint)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .workbenchGlassControl(enabled: glass && active, tint: WorkbenchPalette.selectionTint.opacity(0.65))
        .help("\(item.title)　⌘\(item.rawValue + 1)")
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}
