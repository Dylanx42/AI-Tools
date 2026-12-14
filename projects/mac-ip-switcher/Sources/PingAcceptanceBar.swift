import SwiftUI

struct PingAcceptanceBar: View {
    @ObservedObject var store: PingTopStore
    let available: CGFloat
    let checklist: () -> Void
    let handover: () -> Void
    let notify: (String) -> Void
    @StateObject private var feedback = CopyFeedbackState()
    @Binding var help: Bool

    var body: some View {
        let counts = store.filterCounts
        let digits = counts.values.reduce(0) { $0 + String($1).count }
        let width = available - CGFloat(max(0, digits - 10) * 8) - (store.baselineDate == nil ? 0 : 30)
        let roomy = width >= 910
        let small = width < 744
        HStack(spacing: roomy ? 5 : 2) {
            ForEach(PingResultFilter.allCases, id: \.self) { filter in
                let current = store.resultFilter == filter
                Button { store.resultFilter = filter } label: {
                    HStack(spacing: roomy ? 5 : 3) {
                        Text(title(filter))
                        Text(String(counts[filter, default: 0])).monospacedDigit()
                            .foregroundStyle(current ? WorkbenchPalette.accent : WorkbenchPalette.muted)
                    }
                    .font(.system(size: small ? 11.5 : 12.5, weight: current ? .semibold : .medium))
                    .padding(.horizontal, roomy ? 11 : small ? 5 : 7).frame(height: 29)
                    .foregroundStyle(current ? WorkbenchPalette.accent : WorkbenchPalette.ink)
                    .background(current ? WorkbenchPalette.selectionTint : .clear, in: Capsule())
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityAddTraits(current ? .isSelected : []).help(hint(filter))
            }
            Button { help.toggle() } label: {
                Image(systemName: "questionmark.circle").foregroundStyle(WorkbenchPalette.muted)
                    .frame(width: 24, height: 28).contentShape(Rectangle())
            }
            .accessibilityLabel("筛选口径说明").help("筛选口径说明")
            .popover(isPresented: $help) {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(PingResultFilter.allCases, id: \.self) { filter in
                        Text(title(filter)).fontWeight(.semibold)
                        Text(hint(filter)).foregroundStyle(WorkbenchPalette.muted).fixedSize(horizontal: false, vertical: true)
                    }
                }.font(DiagnosticTypography.body).lineLimit(nil).padding(16).frame(width: 330)
            }
            Spacer(minLength: 4)
            HStack(spacing: roomy ? 17 : small ? 8 : 11) {
                if store.baselineDate != nil {
                    Menu {
                        Button("重新标记起点") { store.markBaseline() }
                        Button("取消起点，按累计统计") { store.removeBaseline() }
                    } label: {
                        action("已标记", "flag.fill", icon: roomy, text: width >= 530)
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize()
                    .accessibilityLabel("重新标记或取消起点")
                } else {
                    Button { store.markBaseline() } label: {
                        action("标记起点", "flag", icon: roomy, text: width >= 530)
                    }.help("标记起点，保留已有累计数据")
                }
                Button(action: checklist) {
                    action("核对清单", "checklist", icon: roomy, text: width >= 530)
                }.help("核对清单")
                Button(action: handover) {
                    action("交接单", "doc.text", icon: roomy, text: width >= 530)
                }.help("交接单")
                Button(action: copyOnline) {
                    action(feedback.copied ? "已复制" : "复制连通 IP", feedback.copied ? "checkmark" : "doc.on.doc",
                           icon: roomy, text: width >= 530)
                }
                .help("复制连通 IP，按当前显示顺序去重")
                .disabled(!store.filteredAndSortedItems.contains { store.matches($0, filter: .online) })
            }
            .font(.system(size: small ? 11.5 : 12.5, weight: .medium))
        }
        .buttonStyle(.plain).lineLimit(1).frame(height: 42)
        .overlay(alignment: .bottom) { WorkbenchPalette.line.frame(height: 1) }
    }

    private func action(_ title: String, _ symbol: String, icon: Bool, text: Bool) -> some View {
        HStack(spacing: 4) {
            if icon || !text { Image(systemName: symbol) }
            if text { Text(title) }
        }.frame(height: 26).contentShape(Rectangle()).accessibilityLabel(title)
    }

    private func title(_ filter: PingResultFilter) -> String {
        filter == .clean && store.baselineDate != nil ? "区间零丢包" : filter.rawValue
    }

    private func hint(_ filter: PingResultFilter) -> String {
        switch filter {
        case .all: return "当前搜索和范围内的全部目标。"
        case .online: return "末次有应答且当前未暂停，允许有历史丢包。"
        case .clean: return "当前连通，统计期内至少采样一次且无丢包。已标记时从起点计算。"
        case .review: return "其余目标，包括未测、暂停、丢包、无响应或缺少区间基线的目标。"
        case .abnormal: return "累计或近期丢包达到异常条件、ICMP 无响应、解析或探测失败。"
        }
    }

    private func copyOnline() {
        let ips = PingHandoverSnapshot(store: store).onlineIPs
        guard !ips.isEmpty else { notify("当前结果中没有连通的 IPv4"); return }
        if DiagnosticExporterUI.copyText(ips.joined(separator: "\n")) { feedback.trigger() }
        else { notify("无法写入剪贴板") }
    }
}
