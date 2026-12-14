import SwiftUI

struct PingListLayout {
    let width: CGFloat
    let interval: Bool
    let height: CGFloat
    var bar: Bool { width >= 766 }
    var jitter: Bool { !interval || width >= 724 }
    var columns: [PingSortColumn] { jitter ? [.last, .avg, .max, .stdDev] : [.last, .avg, .max] }
    var gap: CGFloat { min(28, max(12, width * 0.015)) }
    var inset: CGFloat { width > 800 ? 14 : 8 }
    var loss: CGFloat { bar ? min(152, width * 0.145) : 56 }
    var inside: CGFloat { interval ? min(94, max(60, width * 0.078)) : 0 }
    var extra: CGFloat {
        let n = CGFloat(columns.count)
        let gaps = (n + (interval ? 5 : 4)) * gap
        return width - 2 * inset - 40 - 120 - 90 - 50 * n - loss - inside - gaps
    }
    var target: CGFloat { max(0, 120 + extra * 0.31) }
    var status: CGFloat { max(0, 90 + extra * 0.13) }
    var metric: CGFloat { max(0, 50 + extra * 0.56 / CGFloat(columns.count)) }
    var rowHeight: CGFloat {
        let preferred: CGFloat = width >= 980 ? 43 : width >= 760 ? 38 : 35
        return height / max(1, (height / preferred).rounded())
    }

    static func lossWidth(_ percent: Double, track: CGFloat) -> CGFloat {
        guard percent > 0 else { return 0 }
        return min(track, max(2, track * percent / 100))
    }
}

private struct PingCheckStyle: ToggleStyle {
    @Environment(\.displayScale) var scale
    @Environment(\.workbenchTheme) private var theme

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            let box = RoundedRectangle(cornerRadius: 3.5, style: .continuous)
            ZStack {
                if configuration.isOn {
                    box.fill(ThemeColorRole.checked.swiftUI(for: theme))
                    Image(systemName: "checkmark").font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(ThemeColorRole.tick.swiftUI(for: theme))
                } else {
                    box.strokeBorder(ThemeColorRole.secondary.swiftUI(for: theme).opacity(0.78), lineWidth: 1 / max(1, scale))
                }
            }
            .frame(width: 14, height: 14)
            .frame(width: 20, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.automatic)
        }
    }
}

struct PingTopList: View {
    @ObservedObject var store: PingTopStore
    @Binding var selected: UUID?
    let transfer: (WorkbenchTab, String) -> Void
    @Binding var detail: HostMonitorItem?

    var body: some View {
        let rows = store.filteredAndSortedItems
        GeometryReader { geometry in
            let size = geometry.size
            let layout = PingListLayout(width: size.width, interval: store.baselineDate != nil, height: max(1, size.height - 34))
            VStack(spacing: 0) {
                columns(nil, layout)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(WorkbenchPalette.muted)
                    .frame(height: 34)
                    .background(ThemeColorRole.sidebar.swiftUI.opacity(0.88), in: RoundedRectangle(cornerRadius: 7))
                if rows.isEmpty {
                    VStack(spacing: 8) {
                        Text(store.scopeSource == .checked && store.checkedItems.isEmpty
                             ? "尚未勾选对比目标" : "没有符合条件的目标").foregroundStyle(WorkbenchPalette.muted)
                        Button("显示全部目标") { store.resetFilters() }.buttonStyle(.link)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(rows) { item in
                                columns(item, layout)
                                    .font(.system(size: layout.width >= 900 ? 13 : 12.5))
                                    .frame(height: layout.rowHeight)
                                    .background(selected == item.id ? WorkbenchPalette.selectionTint : .clear)
                                    .overlay(alignment: .bottom) {
                                        WorkbenchPalette.line.opacity(0.78).frame(height: 0.7)
                                    }
                                    .contentShape(Rectangle())
                                    .onTapGesture { selected = item.id }
                                    .accessibilityAddTraits(selected == item.id ? .isSelected : [])
                                    .contextMenu { rowMenu(item) }
                                    .id(item.id)
                            }
                        }
                    }
                    .background(WorkbenchPalette.surface.opacity(0.6))
                }
            }
            .monospacedDigit().lineLimit(1)
        }
        .sheet(item: $detail) { item in
            PingSampleDetails(store: store, id: item.id, transfer: transfer)
        }
    }

    @ViewBuilder
    private func columns(_ item: HostMonitorItem?, _ layout: PingListLayout) -> some View {
        HStack(spacing: layout.gap) {
            Group {
                if let item {
                    Toggle("勾选 \(item.targetInput) 对比延迟", isOn: Binding(
                        get: { item.selectedForChart }, set: { _ in store.toggleChartSelection(id: item.id) }
                    )).toggleStyle(PingCheckStyle()).help("勾选对比延迟")
                } else {
                    Image(systemName: "rectangle.split.2x1").help("勾选目标对比延迟").accessibilityLabel("对比")
                }
            }.frame(width: 20)
            Group {
                if let item {
                    Text(verbatim: item.targetInput)
                        .font(.system(size: layout.width > 900 ? 13.5 : 12.5, weight: .semibold, design: .monospaced))
                        .minimumScaleFactor(0.87).truncationMode(.middle)
                        .help([item.targetInput, item.resolvedIP != item.targetInput ? item.resolvedIP : nil,
                               item.resolveFailure ?? item.probeFailure].compactMap { $0 }.joined(separator: "\n"))
                } else { sort("目标 IP", .host) }
            }.frame(width: layout.target, alignment: .leading)
            Group {
                if let item {
                    HStack(spacing: 5) {
                        Circle().frame(width: 6, height: 6).accessibilityHidden(true)
                        Text(item.state.label).minimumScaleFactor(0.88)
                    }
                    .foregroundStyle(stateColor(item.state))
                    .help(item.resolveFailure ?? item.probeFailure ?? item.state.label)
                } else { sort("状态", .state) }
            }.frame(width: layout.status, alignment: .leading)
            ForEach(layout.columns, id: \.self) { column in
                Group {
                    if let item {
                        Text(pingRTT(column, item.stats)).minimumScaleFactor(0.8)
                    } else { sort(column == .max ? "峰值" : column.rawValue, column) }
                }.frame(width: layout.metric, alignment: .trailing)
            }
            Group {
                if let item { loss(item.stats, showBar: layout.bar) }
                else { sort("丢包率", .loss) }
            }.frame(width: layout.loss, alignment: .trailing)
            if layout.interval {
                Group {
                    if let item {
                        if let count = store.intervalCounts(for: item), count.sent > 0 {
                            Text("\(count.sent - count.received) 包").minimumScaleFactor(0.75)
                                .foregroundStyle(count.sent == count.received ? WorkbenchPalette.healthy : WorkbenchPalette.warning)
                        } else { Text("—").foregroundStyle(WorkbenchPalette.muted) }
                    } else { Text("区间丢包") }
                }.frame(width: layout.inside, alignment: .trailing)
            }
            Group {
                if let item {
                    Button { showDetails(item) } label: {
                        Image(systemName: "chevron.right").font(.system(size: 11, weight: .medium))
                            .foregroundStyle(WorkbenchPalette.muted).frame(width: 20, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityLabel("查看 \(item.targetInput) 采样详情").help("采样详情")
                } else { Color.clear.frame(height: 1) }
            }.frame(width: 20)
        }
        .padding(.horizontal, layout.inset)
    }

    private func sort(_ name: String, _ column: PingSortColumn) -> some View {
        let active = store.sortColumn == column
        return Button { store.sortByColumn(column) } label: {
            HStack(spacing: 2) {
                Text(name)
                if active {
                    Image(systemName: store.sortAscending ? "arrow.up" : "arrow.down")
                        .font(.system(size: 9, weight: .semibold))
                }
            }.frame(height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(active ? WorkbenchPalette.accent : WorkbenchPalette.muted)
        .accessibilityLabel("按\(name)排序").accessibilityValue(active ? (store.sortAscending ? "升序" : "降序") : "未选")
    }

    @ViewBuilder private func loss(_ stats: RollingPingStats, showBar: Bool) -> some View {
        if stats.sent == 0 {
            Text("—").foregroundStyle(WorkbenchPalette.muted)
        } else {
            let percent = stats.lossPercent
            let tint = percent >= 10 ? WorkbenchPalette.failure : WorkbenchPalette.warning
            HStack(spacing: 7) {
                if showBar {
                    GeometryReader { track in
                        Capsule().fill(WorkbenchPalette.line.opacity(0.76))
                        if percent > 0 {
                            Capsule().fill(tint)
                                .frame(width: PingListLayout.lossWidth(percent, track: track.size.width))
                        }
                    }.frame(height: 4).accessibilityHidden(true)
                }
                Text(percent > 0 && percent < 0.05 ? "<0.1%" : String(format: "%.1f%%", percent))
                    .foregroundStyle(percent > 0 ? tint : WorkbenchPalette.ink)
                    .frame(width: 54, alignment: .trailing)
            }.help("累计丢失 \(stats.sent - stats.received) / \(stats.sent) 包")
        }
    }

    private func stateColor(_ state: HostMonitorState) -> Color {
        switch state {
        case .alive: return WorkbenchPalette.healthy
        case .degraded: return WorkbenchPalette.warning
        case .unreachable, .resolveError, .probeError: return WorkbenchPalette.failure
        case .pending, .paused: return WorkbenchPalette.muted
        }
    }

    private func showDetails(_ item: HostMonitorItem) {
        selected = item.id
        detail = item
    }

    @ViewBuilder private func rowMenu(_ item: HostMonitorItem) -> some View {
        Button("采样详情…") { showDetails(item) }
        Button(item.isPaused ? "恢复此目标" : "暂停此目标") { store.togglePause(id: item.id) }
            .disabled(store.isPausedAll)
        Button("复制目标地址") { _ = DiagnosticExporterUI.copyText(item.resolvedIP ?? item.targetInput) }
        Divider()
        ForEach([WorkbenchTab.mtr, .nmap, .joint], id: \.self) { tab in
            Button("发送到\(tab.title)") { transfer(tab, item.targetInput) }
        }
        Divider()
        Button("移除目标", role: .destructive) { store.removeItem(id: item.id) }
    }
}

private func pingRTT(_ column: PingSortColumn, _ stats: RollingPingStats) -> String {
    let value: Double? = switch column {
    case .last: stats.lastMs
    case .min: stats.minMs
    case .avg: stats.avgMs
    case .max: stats.maxMs
    case .stdDev: stats.stdDevMs
    default: nil
    }
    return value.map { String(format: "%.2f", $0) } ?? "—"
}

private struct PingSampleDetails: View {
    @ObservedObject var store: PingTopStore
    let id: UUID
    let transfer: (WorkbenchTab, String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("采样详情").font(.headline)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let item = store.items.first(where: { $0.id == id }) {
                Text(item.targetInput).font(DiagnosticTypography.mono.weight(.semibold))
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                if let ip = item.resolvedIP, ip != item.targetInput {
                    Text(ip).font(DiagnosticTypography.mono).textSelection(.enabled)
                }
                if let failure = item.resolveFailure ?? item.probeFailure {
                    Text(failure).foregroundStyle(WorkbenchPalette.failure)
                }
                Text("\(item.state.label)   ·   累计收到 \(item.stats.received) / \(item.stats.sent) 包")
                if store.baselineDate != nil {
                    if let counts = store.intervalCounts(for: item), counts.sent > 0 {
                        Text("起点后收到 \(counts.received) / \(counts.sent) 包")
                    } else { Text("暂无有效区间样本") }
                }
                if !item.stats.samples.isEmpty {
                    PingSparklineView(samples: Array(item.stats.samples.suffix(40))).frame(height: 50)
                        .accessibilityLabel("最近最多 40 次应答走势")
                }
                Grid(alignment: .leading, horizontalSpacing: 16) {
                    ForEach([PingSortColumn.last, .min, .avg, .max, .stdDev], id: \.self) { column in
                        GridRow {
                            Text(column.rawValue)
                            Text(pingRTT(column, item.stats) + " ms").font(DiagnosticTypography.mono)
                        }
                    }
                }
                HStack {
                    ForEach([WorkbenchTab.mtr, .nmap, .joint], id: \.self) { tab in
                        Button("发送到\(tab.title)") { dismiss(); transfer(tab, item.targetInput) }
                    }
                }
            }
        }
        .monospacedDigit().foregroundStyle(WorkbenchPalette.ink).padding(20).frame(width: 440)
        .background(WorkbenchPalette.canvas)
    }
}
