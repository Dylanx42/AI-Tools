import SwiftUI

struct PingHealthSummary {
    let totalCount: Int
    let aliveCount: Int
    let totalSent: Int
    let lossPercent: Double?
    let averageRTT: Double?

    @MainActor
    init(store: PingTopStore) {
        let items = store.scopedItems
        var alive = 0
        var sent = 0
        var received = 0
        var totalRTT = 0.0
        for item in items {
            if item.state == .alive { alive += 1 }
            sent += item.stats.sent
            received += item.stats.received
            totalRTT += (item.stats.avgMs ?? 0) * Double(item.stats.received)
        }
        totalCount = items.count
        aliveCount = alive
        totalSent = sent
        lossPercent = sent == 0 ? nil : Double(sent - received) * 100 / Double(sent)
        averageRTT = received == 0 ? nil : totalRTT / Double(received)
    }
}

struct PingHealth: View {
    @ObservedObject var store: PingTopStore
    let compact: Bool
    let roomy: Bool
    var tight = false

    var body: some View {
        let summary = PingHealthSummary(store: store)
        let loss = summary.lossPercent.map { String(format: "%.2f", $0) }
        let mean = summary.averageRTT.map { String(format: "%.2f", $0) }
        let statusTint = summary.aliveCount > 0 ? WorkbenchPalette.healthy : WorkbenchPalette.muted
        Group {
            if compact {
                let lossText = loss.map { $0 + "%" } ?? "—"
                let meanText = mean.map { $0 + " ms" } ?? "—"
                HStack(spacing: 7) {
                    Circle().fill(statusTint).frame(width: 6, height: 6).accessibilityHidden(true)
                    Text("正常 \(summary.aliveCount)/\(summary.totalCount) 台  ·  丢包 \(lossText)  ·  平均 \(meanText)")
                        .minimumScaleFactor(0.85)
                    Spacer(minLength: 0)
                    Text("累计发送 \(summary.totalSent) 包").foregroundStyle(WorkbenchPalette.muted).fixedSize()
                }
                .font(DiagnosticTypography.detail.weight(.medium))
                .frame(height: 32)
            } else {
                HStack(spacing: 0) {
                    stat("正常目标", String(summary.aliveCount), "/ \(summary.totalCount) 台", statusTint: statusTint)
                    rule
                    stat("累计发送", String(summary.totalSent), "包")
                    rule
                    stat("综合丢包率", loss ?? "—", loss == nil ? nil : "%")
                    rule
                    stat("平均延迟", mean ?? "—", mean == nil ? nil : "ms")
                }
                .frame(height: tight ? 49 : roomy ? 86 : 70)
            }
        }
        .lineLimit(1).monospacedDigit()
        .help("统计「全部」对应的当前搜索和圈选范围。使用累计采样，平均延迟按收到的应答包数加权。")
    }

    private var rule: some View {
        WorkbenchPalette.line.frame(width: 1, height: tight ? 32 : roomy ? 54 : 46)
    }

    private func stat(_ title: String, _ number: String, _ unit: String?, statusTint: Color? = nil) -> some View {
        VStack(alignment: .leading, spacing: tight ? 1 : roomy ? 7 : 4) {
            HStack(spacing: 6) {
                if let statusTint {
                    Circle().fill(statusTint).frame(width: 7, height: 7).accessibilityHidden(true)
                }
                Text(title)
            }
            .font(.system(size: roomy ? 13 : 12)).foregroundStyle(WorkbenchPalette.muted)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(number).font(.system(size: tight ? 19 : roomy ? 32 : 26, weight: .semibold)).minimumScaleFactor(0.55)
                if let unit {
                    Text(unit).font(.system(size: roomy ? 14 : 12)).fixedSize().foregroundStyle(WorkbenchPalette.muted)
                }
            }
        }
        .padding(.leading, statusTint != nil ? 2 : roomy ? 32 : 18)
        .padding(.trailing, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct PingPlotScale {
    let peak: Double
    let left: CGFloat

    init(maximum: Double) {
        let value = (maximum.isFinite && maximum > 0) ? maximum : 1
        // Align four grid intervals without jumping to the next power of two.
        let decade = pow(10.0, floor(log10(value)))
        let step = value >= 4 * decade ? decade * 0.4 : decade * 0.1
        let peak = ceil(value / step) * step
        self.peak = peak
        let length = (0...4).map { Self.label(peak * Double($0) / 4, maximum: peak).count }.max() ?? 0
        left = max(38, 14 + CGFloat(length) * 7)
    }

    func label(_ value: Double) -> String { Self.label(value, maximum: peak) }

    private static func label(_ value: Double, maximum: Double) -> String {
        let decimals = max(0, min(6, 3 - Int(floor(log10(maximum)))))
        var text = String(format: "%.*f", decimals, value)
        if decimals > 0 {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        return text
    }
}

struct PingTopChartPanel: View {
    @ObservedObject var store: PingTopStore
    @Binding var metric: PingOverviewMetric
    @Binding var focusedHostID: UUID?
    let inspectedTargetID: UUID?
    let short: Bool
    let locate: (UUID) -> Void

    var body: some View {
        let count = store.scopedItems.count
        let bulk = count > 12
        let mode = store.chartMode
        let checked = store.scopedItems.lazy.filter(\.selectedForChart).prefix(9).count
        let options: [PingChartMode] = bulk ? [.distribution, .trend, .comparison] : [.trend, .comparison]
        VStack(spacing: short ? 4 : 10) {
            HStack(spacing: 8) {
                Text(subtitle(mode, count: count, checked: checked))
                    .font(.system(size: short ? 12 : 13, weight: .semibold))
                    .lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 0)
                HStack(spacing: 2) {
                    ForEach(options, id: \.self) { option in
                        let active = option == mode
                        Button { store.chartMode = option } label: {
                            Text(label(option, bulk: bulk, checked: checked))
                                .font(.system(size: 12, weight: active ? .semibold : .regular))
                                .foregroundStyle(active ? WorkbenchPalette.accent : WorkbenchPalette.muted)
                                .padding(.horizontal, short ? 7 : 10).frame(height: short ? 21 : 24)
                                .background(active ? WorkbenchPalette.surface : .clear, in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
                .fixedSize().padding(3).background(ThemeColorRole.sidebar.swiftUI, in: RoundedRectangle(cornerRadius: 8))
            }
            switch mode {
            case .distribution:
                PingDistributionView(data: PingChartDistribution(items: store.scopedItems), select: store.selectSubnet)
            case .trend:
                PingTopChart(hosts: store.chartItems, focusedHostID: $focusedHostID)
            case .comparison:
                PingTopOverview(store: store, metric: $metric, focused: inspectedTargetID, locate: locate)
            }
        }
        .padding(.horizontal, short ? 10 : 16).padding(.vertical, short ? 6 : 12)
        .background(WorkbenchPalette.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(WorkbenchPalette.line).allowsHitTesting(false) }
    }

    private func label(_ mode: PingChartMode, bulk: Bool, checked: Int) -> String {
        switch mode {
        case .distribution: "网段与分布"
        case .trend: bulk && checked == 0 ? "异常走势" : "实时趋势"
        case .comparison: bulk ? "逐台基线" : "逐台对比"
        }
    }

    private func subtitle(_ mode: PingChartMode, count: Int, checked: Int) -> String {
        switch mode {
        case .distribution: return "批量态势 · \(count) 台最近延迟分布与网段对比"
        case .comparison: return "逐台对比 · 按导入顺序排列，点击定位主机"
        case .trend:
            if checked > 8 { return "实时趋势 · 显示前 8 台勾选目标，× 表示超时" }
            if checked > 0 { return "实时趋势 · 已勾选 \(checked) 台，× 表示超时" }
            if count > 12 { return "异常走势 · 丢包或延迟较高的 5 台，× 表示超时" }
            if count > 8 { return "实时趋势 · 最多展示 8 台，勾选主机可切换" }
            return "实时趋势 · 观察多机同步抖动，× 表示超时"
        }
    }
}

private struct PingDistributionView: View {
    let data: PingChartDistribution
    let select: (PingSubnet) -> Void

    var body: some View {
        GeometryReader { proxy in
            let compact = proxy.size.width < 830 || proxy.size.height < 145
            HStack(spacing: compact ? 10 : 22) {
                histogram(compact: compact)
                    .frame(width: proxy.size.width * (compact ? 0.43 : 0.44))
                WorkbenchPalette.line.frame(width: 1)
                segments(compact: compact)
            }
            .frame(height: proxy.size.height, alignment: .top)
        }
        .monospacedDigit().lineLimit(1)
    }

    private func value(_ number: Double?) -> String {
        number.map { String(format: "%.2f", $0) } ?? "—"
    }

    private func histogram(compact: Bool) -> some View {
        let buckets = PingLatencyBucket.allCases.filter { $0 != .unmeasured || data.counts[$0] != nil }
        let largest = max(1, data.counts.values.max() ?? 0)
        let q = data.quantiles
        return VStack(alignment: .leading, spacing: compact ? 4 : 12) {
            HStack(spacing: 4) {
                ForEach(["P50", "P95", "P99"], id: \.self) { title in
                    let number = title == "P50" ? q.p50 : title == "P95" ? q.p95 : q.p99
                    HStack(alignment: .firstTextBaseline, spacing: compact ? 3 : 6) {
                        Text(title).foregroundStyle(WorkbenchPalette.muted)
                        Text(value(number)).font(.system(size: compact ? 12 : 19, weight: .semibold))
                        if !compact { Text("ms").foregroundStyle(WorkbenchPalette.muted) }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .font(.system(size: compact ? 10 : 12))
            .help("最新一轮收到应答的主机延迟分位值，单位毫秒。无响应和未采样的目标单独计数。")
            HStack(alignment: .bottom, spacing: compact ? 3 : 8) {
                ForEach(buckets, id: \.self) { bucket in
                    let count = data.counts[bucket, default: 0]
                    let tint = color(bucket)
                    VStack(spacing: compact ? 3 : 6) {
                        GeometryReader { geometry in
                            let h = max(0, geometry.size.height - 20)
                            VStack(spacing: 4) {
                                Text(String(count))
                                    .font(.system(size: compact ? 11 : 13, weight: .medium))
                                    .foregroundStyle(count == 0 ? WorkbenchPalette.muted : WorkbenchPalette.ink)
                                RoundedRectangle(cornerRadius: 4).fill(tint.opacity(0.85))
                                    .frame(width: geometry.size.width * 0.65,
                                           height: count == 0 ? 0 : max(2, h * CGFloat(count) / CGFloat(largest)))
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        }
                        WorkbenchPalette.line.frame(height: 1)
                        Text(compact ? bucket.rawValue.replacingOccurrences(of: " ms", with: "") : bucket.rawValue)
                            .font(.system(size: compact ? 10 : 12)).foregroundStyle(WorkbenchPalette.muted)
                            .minimumScaleFactor(0.82)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(bucket.rawValue)，\(count) 台")
                }
            }
        }
    }

    private func color(_ bucket: PingLatencyBucket) -> Color {
        switch bucket {
        case .under10, .under30: WorkbenchPalette.healthy
        case .through80: WorkbenchPalette.warning
        case .over80, .timeout: WorkbenchPalette.failure
        case .unmeasured: WorkbenchPalette.muted
        }
    }

    private func segments(compact: Bool) -> some View {
        let gap: CGFloat = compact ? 5 : 12
        let cidr: CGFloat = compact ? 118 : 148
        let metric: CGFloat = compact ? 51 : 76
        return VStack(spacing: compact ? 2 : 7) {
            HStack(spacing: gap) {
                Text(compact ? "网段 /24" : "网段 /24 · 点击圈选").frame(width: cidr, alignment: .leading)
                Text("正常 / 异常").frame(maxWidth: .infinity, alignment: .leading)
                Text("平均 ms").frame(width: metric, alignment: .trailing)
                Text("P95 ms").frame(width: metric, alignment: .trailing)
            }
            .font(.system(size: compact ? 10 : 12, weight: .medium))
            .foregroundStyle(WorkbenchPalette.muted)
            if data.subnets.isEmpty {
                Text("当前范围暂无可归属网段的 IPv4 地址")
                    .foregroundStyle(WorkbenchPalette.muted).frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(data.subnets) { row in
                            Button { select(row.subnet) } label: {
                                HStack(spacing: gap) {
                                    Text(verbatim: row.id)
                                        .font(.system(size: compact ? 10.5 : 13, design: .monospaced))
                                        .frame(width: cidr, alignment: .leading)
                                    VStack(alignment: .leading, spacing: compact ? 2 : 5) {
                                        HStack(spacing: 4) {
                                            Text(String(row.alive)).foregroundStyle(WorkbenchPalette.healthy)
                                            Text("/").foregroundStyle(WorkbenchPalette.muted)
                                            Text(String(row.abnormal))
                                                .foregroundStyle(row.abnormal > 0 ? WorkbenchPalette.failure : WorkbenchPalette.muted)
                                        }
                                        GeometryReader { geo in
                                            let unit = geo.size.width / CGFloat(max(1, row.total))
                                            HStack(spacing: 0) {
                                                WorkbenchPalette.healthy.frame(width: CGFloat(row.alive) * unit)
                                                WorkbenchPalette.failure.frame(width: CGFloat(row.abnormal) * unit)
                                            }
                                        }
                                        .frame(height: compact ? 4 : 7).background(WorkbenchPalette.line).clipShape(Capsule())
                                    }
                                    Text(value(row.mean)).frame(width: metric, alignment: .trailing)
                                    Text(value(row.p95)).frame(width: metric, alignment: .trailing)
                                }
                                .font(.system(size: compact ? 11 : 13, weight: .medium))
                                .frame(height: compact ? 29 : 46).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("查看 \(row.id) 范围内的 \(row.total) 台主机。灰色表示未测或暂停。")
                        }
                    }
                }
            }
        }
    }
}

private struct PingTopOverview: View {
    @ObservedObject var store: PingTopStore
    @Binding var metric: PingOverviewMetric
    let focused: UUID?
    let locate: (UUID) -> Void
    @Environment(\.workbenchTheme) private var theme

    private struct Point {
        let id: UUID
        let label: String
        let active: Double?
        let reference: Double?
        let abnormal: Bool
    }

    var body: some View {
        let marked = store.baselineDate != nil
        // Keep the x-axis in import order when RTTs change the table's sort order.
        let values = store.scopedItems.compactMap { item -> Point? in
            guard store.matches(item, filter: store.resultFilter) else { return nil }
            let reference = marked ? store.baselineValue(for: item, metric: metric) : metric.value(item.stats, previous: true)
            return Point(id: item.id, label: item.resolvedIP ?? item.targetInput,
                         active: metric.value(item.stats), reference: reference, abnormal: item.state.isAbnormal)
        }
        let peak = values.reduce(0.0) { max($0, $1.active ?? 0, $1.reference ?? 0) }
        let scale = PingPlotScale(maximum: peak)
        let p95 = PingLatencyQuantiles(values.compactMap(\.active)).p95
        VStack(spacing: 3) {
            HStack(spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(metric == .loss ? "逐台丢包率" : "逐台延迟").font(DiagnosticTypography.section)
                    Text(metric == .loss ? "/ %" : "/ ms").foregroundStyle(WorkbenchPalette.muted)
                }
                Spacer(minLength: 0)
                legend("当前", .signal)
                if values.contains(where: { $0.reference != nil }) {
                    legend(marked ? "起点基线" : "上次采样", .reference)
                }
                if let p95 {
                    Text("P95 \(String(format: "%.2f", p95))").monospacedDigit()
                        .font(DiagnosticTypography.detail).foregroundStyle(WorkbenchPalette.muted)
                }
                Spacer(minLength: 0)
                HStack(spacing: 1) {
                    ForEach(PingOverviewMetric.allCases, id: \.self) { mode in
                        Button {
                            metric = mode
                        } label: {
                            Text(mode.rawValue).font(.system(size: 12, weight: metric == mode ? .semibold : .regular))
                                .padding(.horizontal, 10).frame(height: 24)
                                .foregroundStyle(metric == mode ? WorkbenchPalette.ink : WorkbenchPalette.muted)
                                .background(metric == mode ? WorkbenchPalette.surface : .clear, in: RoundedRectangle(cornerRadius: 5))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityAddTraits(metric == mode ? .isSelected : [])
                    }
                }
                .padding(3).background(ThemeColorRole.sidebar.swiftUI(for: theme), in: RoundedRectangle(cornerRadius: 8))
            }.lineLimit(1)
            if values.contains(where: { $0.active != nil || $0.reference != nil }) {
                GeometryReader { proxy in
                    let rect = CGRect(x: scale.left, y: 8, width: max(1, proxy.size.width - scale.left - 5),
                                      height: max(1, proxy.size.height - 32))
                    Canvas { context, _ in
                        draw(in: &context, rect: rect, scale: scale, values: values, p95: p95)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { location in
                        let fraction = min(1, max(0, (location.x - rect.minX) / rect.width))
                        let index = Int((fraction * CGFloat(values.count - 1)).rounded())
                        locate(values[index].id)
                    }
                    .accessibilityLabel("逐台\(metric.rawValue)，按导入顺序排列。点击定位列表目标")
                }
            } else {
                Text(metric == .loss ? "当前范围暂无样本" : "当前范围暂无应答延迟")
                    .font(DiagnosticTypography.detail).foregroundStyle(WorkbenchPalette.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func legend(_ title: String, _ role: ThemeColorRole) -> some View {
        HStack(spacing: 5) {
            Capsule().fill(role.swiftUI(for: theme)).frame(width: 16, height: 2.5)
            Text(title).font(DiagnosticTypography.detail).foregroundStyle(WorkbenchPalette.muted)
        }
    }

    private func draw(in context: inout GraphicsContext, rect: CGRect, scale: PingPlotScale, values: [Point], p95: Double?) {
        let signal = ThemeColorRole.signal.swiftUI(for: theme)
        let reference = ThemeColorRole.reference.swiftUI(for: theme)
        let muted = ThemeColorRole.secondary.swiftUI(for: theme)
        let rule = ThemeColorRole.border.swiftUI(for: theme)
        let intervals = rect.height < 100 ? 2 : 4
        func x(_ index: Int) -> CGFloat {
            values.count == 1 ? rect.midX : rect.minX + CGFloat(index) * rect.width / CGFloat(values.count - 1)
        }
        func caption(_ text: String) -> Text {
            Text(verbatim: text).font(.system(size: 11).monospacedDigit()).foregroundColor(muted)
        }
        for i in 0...intervals {
            let t = CGFloat(i) / CGFloat(intervals)
            let y = rect.maxY - t * rect.height
            var path = Path()
            path.move(to: CGPoint(x: rect.minX, y: y))
            path.addLine(to: CGPoint(x: rect.maxX, y: y))
            context.stroke(path, with: .color(rule), style: StrokeStyle(lineWidth: 0.7, dash: i == 0 ? [] : [3, 4]))
            context.draw(caption(scale.label(scale.peak * t)), at: CGPoint(x: rect.minX - 9, y: y), anchor: .trailing)
        }

        let labelCount = min(values.count, max(2, Int(rect.width / 133)))
        for i in 0..<labelCount {
            let index = Int((Double(i * (values.count - 1)) / Double(max(1, labelCount - 1))).rounded())
            let label = values[index].label
            let shown = label.count > 16 ? String(label.prefix(15)) + "…" : label
            let anchor: UnitPoint = labelCount == 1 ? .center : i == 0 ? .leading : i == labelCount - 1 ? .trailing : .center
            context.draw(caption(shown), at: CGPoint(x: x(index), y: rect.maxY + 15), anchor: anchor)
        }

        if let p95 {
            let y = rect.maxY - rect.height * p95 / scale.peak
            let marker = Path { path in
                path.move(to: CGPoint(x: rect.minX, y: y))
                path.addLine(to: CGPoint(x: rect.maxX, y: y))
            }
            context.stroke(marker, with: .color(muted), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        }
        for active in [false, true] {
            let color = active ? signal : reference
            var line = Path(), area = Path(), dots = Path()
            var previous: CGPoint?
            func endRun() {
                if let previous {
                    area.addLine(to: CGPoint(x: previous.x, y: rect.maxY))
                    area.closeSubpath()
                }
                previous = nil
            }
            for (i, point) in values.enumerated() {
                guard let value = active ? point.active : point.reference else { endRun(); continue }
                let p = CGPoint(x: x(i), y: rect.maxY - rect.height * value / scale.peak)
                if previous == nil {
                    line.move(to: p)
                    area.move(to: CGPoint(x: p.x, y: rect.maxY))
                } else {
                    line.addLine(to: p)
                }
                area.addLine(to: p)
                let selected = point.id == focused
                if selected || values.count <= 180 || previous == nil {
                    let r: CGFloat = selected ? 4 : active ? 1.45 : 2.1
                    dots.addEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
                }
                previous = p
            }
            endRun()
            if active {
                context.fill(area, with: .linearGradient(Gradient(colors: [color.opacity(0.24), color.opacity(0.035)]),
                                                        startPoint: CGPoint(x: 0, y: rect.minY),
                                                        endPoint: CGPoint(x: 0, y: rect.maxY)))
            }
            context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: active ? 1.8 : 1.1, lineJoin: .round))
            context.fill(dots, with: .color(color))
        }
        for (index, point) in values.enumerated() where point.abnormal {
            guard let active = point.active else {
                // A missing RTT is not a measurement of zero milliseconds.
                let x = x(index)
                let y = rect.maxY + 3
                let cross = Path { path in
                    path.move(to: CGPoint(x: x - 2.5, y: y - 2.5))
                    path.addLine(to: CGPoint(x: x + 2.5, y: y + 2.5))
                    path.move(to: CGPoint(x: x - 2.5, y: y + 2.5))
                    path.addLine(to: CGPoint(x: x + 2.5, y: y - 2.5))
                }
                context.stroke(cross, with: .color(WorkbenchPalette.failure), lineWidth: 1.5)
                continue
            }
            let y = rect.maxY - rect.height * active / scale.peak
            let radius: CGFloat = point.id == focused ? 5 : 3
            let marker = CGRect(x: x(index) - radius, y: y - radius, width: 2 * radius, height: 2 * radius)
            context.fill(Path(ellipseIn: marker), with: .color(WorkbenchPalette.failure))
        }
    }
}
