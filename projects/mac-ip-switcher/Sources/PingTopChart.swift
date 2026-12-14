import SwiftUI

struct PingTrendSeries {
    static let sampleLimit = 60
    let samples: [PingSample]
    let segments: [[PingSample]]
    let timeouts: [PingSample]

    init(samples: [PingSample]) {
        self.samples = Array(samples.suffix(Self.sampleLimit))
        var segments: [[PingSample]] = []
        var current: [PingSample] = []
        var timeouts: [PingSample] = []
        for sample in self.samples {
            if sample.rttMs == nil {
                if !current.isEmpty { segments.append(current) }
                current = []
                timeouts.append(sample)
            } else {
                if let last = current.last, last.seq + 1 != sample.seq {
                    segments.append(current)
                    current = []
                }
                current.append(sample)
            }
        }
        if !current.isEmpty { segments.append(current) }
        self.segments = segments
        self.timeouts = timeouts
    }
}

private struct PingTimelineLayout {
    let rect: CGRect
    let scale: PingPlotScale
    let start: Date
    let duration: TimeInterval

    init(size: CGSize, samples: [PingSample]) {
        let first = samples.map(\.timestamp).min() ?? Date()
        let last = samples.map(\.timestamp).max() ?? first
        let span = last.timeIntervalSince(first)
        let padding = max(0.5, span * 0.012)
        start = first.addingTimeInterval(-padding)
        duration = span + padding * 2
        let scale = PingPlotScale(maximum: samples.compactMap(\.rttMs).max() ?? 0)
        self.scale = scale
        let inset = scale.left + 20  // Includes the “ms” suffix on the top tick.
        rect = CGRect(x: inset, y: 8, width: max(1, size.width - inset - 8),
                      height: max(1, size.height - 41))
    }

    func point(_ sample: PingSample, series: Int) -> CGPoint {
        let x: CGFloat = rect.minX + rect.width * CGFloat(sample.timestamp.timeIntervalSince(start) / duration)
        let y: CGFloat
        if let rtt = sample.rttMs {
            y = rect.maxY - rect.height * CGFloat(rtt / scale.peak)
        } else {
            y = rect.maxY + 6 + CGFloat(series % 4) * 3
        }
        return CGPoint(x: x, y: y)
    }
}

@MainActor
private final class PingTrendHover: ObservableObject {
    @Published var location: CGPoint?
}

struct PingTopChart: View {
    private struct Series {
        let index: Int
        let host: HostMonitorItem
        let data: PingTrendSeries
    }

    private struct Hit {
        let series: Series
        let sample: PingSample
    }

    let hosts: [HostMonitorItem]
    @Binding var focusedHostID: UUID?
    @StateObject private var hover = PingTrendHover()
    @Environment(\.workbenchTheme) private var theme

    var body: some View {
        let series = hosts.enumerated().map { index, host in
            Series(index: index, host: host, data: PingTrendSeries(samples: host.stats.samples))
        }
        let visible = series.contains { $0.host.id == focusedHostID }
            ? series.filter { $0.host.id == focusedHostID } : series
        let samples = visible.flatMap { $0.data.samples }
        VStack(alignment: .leading, spacing: 4) {
            if !series.isEmpty { legend(series) }
            if visible.allSatisfy({ $0.data.samples.isEmpty }) {
                Text(hosts.isEmpty ? "当前范围暂无采样" : "当前目标暂无采样")
                    .font(DiagnosticTypography.detail).foregroundStyle(WorkbenchPalette.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { proxy in
                    let layout = PingTimelineLayout(size: proxy.size, samples: samples)
                    let hit = hover.location.flatMap { nearestSample(to: $0, in: visible, layout: layout) }
                    Canvas { context, _ in
                        drawAxes(context, layout: layout)
                        drawSeries(context, series: visible, layout: layout)
                        if let hit { drawCursor(context, hit: hit, layout: layout) }
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point): hover.location = point
                        case .ended: hover.location = nil
                        }
                    }
                    .overlay(alignment: (hover.location?.x ?? 0) < proxy.size.width / 2 ? .topTrailing : .topLeading) {
                        if let hit { tooltip(hit).allowsHitTesting(false) }
                    }
                    .accessibilityLabel("探测时间与延迟，单位毫秒。红叉表示超时。")
                }
            }
        }
        .onChange(of: hosts.map(\.id)) { ids in
            if let focusedHostID, !ids.contains(focusedHostID) { self.focusedHostID = nil }
        }
    }

    private func legend(_ series: [Series]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5, alignment: .leading),
                                 count: min(4, series.count)), alignment: .leading, spacing: 1) {
            ForEach(series, id: \.host.id) { entry in
                let selected = focusedHostID == entry.host.id
                Button { focusedHostID = selected ? nil : entry.host.id } label: {
                    HStack(spacing: 5) {
                        Canvas { context, size in
                            let p = Path { path in
                                path.move(to: CGPoint(x: 0, y: size.height / 2))
                                path.addLine(to: CGPoint(x: size.width, y: size.height / 2))
                            }
                            context.stroke(p, with: .color(color(entry.index)), style: lineStyle(entry.index))
                        }.frame(width: 18, height: 12).accessibilityHidden(true)
                        Text(entry.host.targetInput).font(DiagnosticTypography.monoDetail)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .padding(.horizontal, 4).frame(height: 17)
                    .foregroundStyle(focusedHostID == nil || selected ? WorkbenchPalette.ink : WorkbenchPalette.muted)
                    .background(selected ? WorkbenchPalette.selectionTint : .clear, in: RoundedRectangle(cornerRadius: 4))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help(entry.host.targetInput + (selected ? " · 恢复全部曲线" : " · 聚焦此目标"))
            }
        }
    }

    private func color(_ index: Int) -> Color {
        let roles: [ThemeColorRole] = [.accent, .healthy, .reference, .text, .warning, .signal, .accent, .healthy]
        return roles[index % roles.count].swiftUI(for: theme)
    }

    private func lineStyle(_ index: Int) -> StrokeStyle {
        let patterns: [[CGFloat]] = [[], [], [], [], [2, 3], [5, 3], [8, 3], [3, 2, 7, 2]]
        return StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round, dash: patterns[index % patterns.count])
    }

    private func drawAxes(_ context: GraphicsContext, layout: PingTimelineLayout) {
        let rect = layout.rect
        let intervals = rect.height < 75 ? 2 : 4
        for index in 0...intervals {
            let fraction = CGFloat(index) / CGFloat(intervals)
            let y = rect.maxY - rect.height * fraction
            let path = Path { path in
                path.move(to: CGPoint(x: rect.minX, y: y))
                path.addLine(to: CGPoint(x: rect.maxX, y: y))
            }
            context.stroke(path, with: .color(WorkbenchPalette.line),
                           style: StrokeStyle(lineWidth: 0.8, dash: index == 0 ? [] : [3, 4]))
            let value = layout.scale.label(layout.scale.peak * fraction)
            context.draw(caption(index == intervals ? "\(value) ms" : value),
                         at: CGPoint(x: rect.minX - 5, y: y), anchor: .trailing)
        }

        let tickCount = min(5, max(2, Int(rect.width / 100)), max(2, Int(layout.duration) + 1))
        for index in 0..<tickCount {
            let fraction = Double(index) / Double(tickCount - 1)
            let date = layout.start.addingTimeInterval(layout.duration * fraction)
            let x = rect.minX + rect.width * fraction
            let anchor: UnitPoint = index == 0 ? .topLeading : index == tickCount - 1 ? .topTrailing : .top
            context.draw(caption(clock(date)), at: CGPoint(x: x, y: rect.maxY + 20), anchor: anchor)
        }
    }

    private func drawSeries(_ context: GraphicsContext, series: [Series], layout: PingTimelineLayout) {
        var losses = Path()
        for entry in series {
            var line = Path()
            var dots = Path()
            for segment in entry.data.segments {
                for (index, sample) in segment.enumerated() {
                    let point = layout.point(sample, series: entry.index)
                    if index == 0 { line.move(to: point) } else { line.addLine(to: point) }
                    if segment.count == 1 {
                        dots.addEllipse(in: CGRect(x: point.x - 2.3, y: point.y - 2.3, width: 4.6, height: 4.6))
                    }
                }
            }
            for sample in entry.data.timeouts {
                let point = layout.point(sample, series: entry.index)
                losses.move(to: CGPoint(x: point.x - 3, y: point.y - 3))
                losses.addLine(to: CGPoint(x: point.x + 3, y: point.y + 3))
                losses.move(to: CGPoint(x: point.x - 3, y: point.y + 3))
                losses.addLine(to: CGPoint(x: point.x + 3, y: point.y - 3))
            }
            let tint = color(entry.index)
            context.stroke(line, with: .color(tint), style: lineStyle(entry.index))
            context.fill(dots, with: .color(tint))
        }
        context.stroke(losses, with: .color(WorkbenchPalette.failure),
                       style: StrokeStyle(lineWidth: 2, lineCap: .round))
    }

    private func nearestSample(to location: CGPoint, in series: [Series], layout: PingTimelineLayout) -> Hit? {
        guard location.x >= layout.rect.minX - 6, location.x <= layout.rect.maxX + 6,
              location.y <= layout.rect.maxY + 19 else { return nil }
        var closest: Hit?
        var distance = CGFloat.infinity
        for entry in series {
            for sample in entry.data.samples {
                let point = layout.point(sample, series: entry.index)
                let dx = abs(point.x - location.x)
                guard dx <= 12 else { continue }
                let candidate = dx * dx * 4 + pow(point.y - location.y, 2)
                if candidate < distance {
                    distance = candidate
                    closest = Hit(series: entry, sample: sample)
                }
            }
        }
        return closest
    }

    private func drawCursor(_ context: GraphicsContext, hit: Hit, layout: PingTimelineLayout) {
        let p = layout.point(hit.sample, series: hit.series.index)
        let path = Path { path in
            path.move(to: CGPoint(x: p.x, y: layout.rect.minY))
            path.addLine(to: CGPoint(x: p.x, y: layout.rect.maxY + 16))
        }
        context.stroke(path, with: .color(WorkbenchPalette.muted.opacity(0.65)),
                       style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        let outline = Path(ellipseIn: CGRect(x: p.x - 4.5, y: p.y - 4.5, width: 9, height: 9))
        let tint = hit.sample.rttMs == nil ? WorkbenchPalette.failure : color(hit.series.index)
        context.stroke(outline, with: .color(tint), lineWidth: 1.5)
    }

    private func tooltip(_ hit: Hit) -> some View {
        let reading = hit.sample.rttMs.map { $0.formatted(.number.precision(.fractionLength(0...6))) + " ms" } ?? "超时"
        return VStack(alignment: .leading, spacing: 3) {
            Text(hit.series.host.targetInput).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
            Text("\(clock(hit.sample.timestamp))  ·  第 \(hit.sample.seq) 轮  ·  \(reading)")
                .foregroundStyle(hit.sample.rttMs == nil ? WorkbenchPalette.failure : WorkbenchPalette.ink)
        }
        .font(DiagnosticTypography.monoDetail)
        .padding(6).frame(maxWidth: 248, alignment: .leading)
        .background(WorkbenchPalette.surface, in: RoundedRectangle(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(WorkbenchPalette.line) }
    }

    private func caption(_ value: String) -> Text {
        Text(verbatim: value).font(DiagnosticTypography.monoDetail).foregroundColor(WorkbenchPalette.muted)
    }

    private func clock(_ date: Date) -> String {
        date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute().second())
    }
}

// MARK: - Inline Sparkline

struct PingSparklineView: View {
    let samples: [PingSample]

    var body: some View {
        Canvas { context, size in
            let midY = size.height / 2
            var baseline = Path()
            baseline.move(to: CGPoint(x: 0, y: size.height - 2))
            baseline.addLine(to: CGPoint(x: size.width, y: size.height - 2))
            context.stroke(baseline, with: .color(WorkbenchPalette.muted.opacity(0.2)), lineWidth: 0.75)

            guard !samples.isEmpty else { return }

            let validRTTs = samples.compactMap(\.rttMs)
            let minVal = validRTTs.min() ?? 0
            let maxVal = validRTTs.max() ?? 1
            let span = max(maxVal - minVal, 1.0)
            let count = samples.count
            let topPad: CGFloat = 2
            let bottomPad: CGFloat = 4
            let hPad: CGFloat = 2.5
            let usableHeight = max(size.height - topPad - bottomPad, 2)

            func pointX(_ idx: Int) -> CGFloat {
                guard count > 1 else { return size.width / 2 }
                return CGFloat(idx) / CGFloat(count - 1) * max(size.width - hPad * 2, 1) + hPad
            }

            func pointY(_ rtt: Double) -> CGFloat {
                let norm = (rtt - minVal) / span
                return topPad + usableHeight * (1.0 - CGFloat(norm))
            }

            var linePath = Path()
            var hasOpenSegment = false

            for (idx, sample) in samples.enumerated() {
                let x = pointX(idx)
                if let rtt = sample.rttMs {
                    let y = validRTTs.count == 1 ? midY : pointY(rtt)
                    if validRTTs.count == 1 {
                        let point = CGRect(x: x - 1.5, y: y - 1.5, width: 3, height: 3)
                        context.fill(Path(ellipseIn: point), with: .color(WorkbenchPalette.muted))
                    }
                    if hasOpenSegment {
                        linePath.addLine(to: CGPoint(x: x, y: y))
                    } else {
                        linePath.move(to: CGPoint(x: x, y: y))
                        hasOpenSegment = true
                    }
                } else {
                    hasOpenSegment = false
                    let dropRect = CGRect(x: x - 1.5, y: size.height - 4.5, width: 3, height: 3)
                    context.fill(Path(ellipseIn: dropRect), with: .color(WorkbenchPalette.failure))
                }
            }

            context.stroke(
                linePath,
                with: .color(WorkbenchPalette.muted),
                style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round)
            )
        }
        .accessibilityLabel("延迟趋势微图")
    }
}
