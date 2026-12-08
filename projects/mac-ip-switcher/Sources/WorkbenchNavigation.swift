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
    @ObservedObject var selection: WorkbenchSelection
    let select: (Int) -> Void

    static let height: CGFloat = 47

    var body: some View {
        HStack(spacing: 5) {
            tab(.network, icon: "network")
            WorkbenchPalette.line.frame(width: 1, height: 19).padding(.horizontal, 5)
            ForEach(WorkbenchTab.diagnostics, id: \.self) { item in
                tab(item)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(height: Self.height)
        .background(WorkbenchPalette.canvas)
        .overlay(alignment: .bottom) { WorkbenchPalette.line.frame(height: 1).allowsHitTesting(false) }
    }

    private func tab(_ item: WorkbenchTab, icon: String? = nil) -> some View {
        let active = selection.index == item.rawValue
        return Button {
            select(item.rawValue)
        } label: {
            HStack(spacing: 6) {
                if let icon {
                    Image(systemName: icon).accessibilityHidden(true)
                }
                Text(item.title).fixedSize()
            }
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(active ? WorkbenchPalette.accent : WorkbenchPalette.muted)
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background {
                if active {
                    RoundedRectangle(cornerRadius: 7).fill(WorkbenchPalette.selectionTint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(item.title)　⌘\(item.rawValue + 1)")
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}
