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
    @ObservedObject var selection: WorkbenchSelection
    let select: (Int) -> Void
    let selectTheme: (WorkbenchTheme) -> Void
    let selectIcon: (WorkbenchIcon) -> Void

    static let height: CGFloat = 57

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                ForEach(WorkbenchTab.allCases, id: \.self) { item in
                    tab(item)
                }
            }
            .padding(3)
            .background {
                Capsule().fill(WorkbenchPalette.surface)
                    .overlay { Capsule().strokeBorder(WorkbenchPalette.line) }
            }

            Spacer(minLength: 5)
            themeMenu
        }
        .padding(.horizontal, 14)
        .frame(height: Self.height)
        .background(WorkbenchPalette.canvas)
        .overlay(alignment: .bottom) { WorkbenchPalette.line.frame(height: 1).allowsHitTesting(false) }
    }

    private var themeMenu: some View {
        Menu {
            Picker("外观", selection: Binding(get: { theme.current }, set: selectTheme)) {
                ForEach(WorkbenchTheme.allCases, id: \.self) { value in
                    Text(value.title).tag(value)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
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
            HStack(spacing: 5) {
                Text("外观")
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(WorkbenchPalette.ink)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .padding(.horizontal, 6)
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
                    if active {
                        Capsule().fill(WorkbenchPalette.selectionTint)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("\(item.title)　⌘\(item.rawValue + 1)")
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}
