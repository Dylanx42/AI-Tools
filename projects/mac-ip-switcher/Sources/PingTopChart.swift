import Charts
import SwiftUI

struct PingTopChart: View {
    private struct ChartSegmentPoint: Identifiable {
        let id: String
        let hostLabel: String
        let seriesKey: String
        let seq: Int
        let rttMs: Double
        let isIsolated: Bool
    }

    private struct ChartLossPoint: Identifiable {
        let id: String
        let hostLabel: String
        let seq: Int
    }

    private struct ChartPlotData {
        let linePoints: [ChartSegmentPoint]
        let lossPoints: [ChartLossPoint]
        let xDomain: ClosedRange<Double>
        let yDomain: ClosedRange<Double>
        let topTick: Double
        let minSeq: Int
        let maxSeq: Int
    }

    private static let lightColors: [Color] = [
        WorkbenchPalette.accent,
        .init(red: 0.20, green: 0.43, blue: 0.52),
        .init(red: 0.33, green: 0.44, blue: 0.24),
        .init(red: 0.51, green: 0.36, blue: 0.57),
        .init(red: 0.52, green: 0.42, blue: 0.18),
        .init(red: 0.33, green: 0.43, blue: 0.65)
    ]
    private static let darkColors: [Color] = [
        WorkbenchPalette.accent,
        .init(red: 0.46, green: 0.75, blue: 0.80),
        .init(red: 0.65, green: 0.76, blue: 0.50),
        .init(red: 0.78, green: 0.66, blue: 0.84),
        .init(red: 0.86, green: 0.77, blue: 0.48),
        .init(red: 0.53, green: 0.67, blue: 0.88)
    ]

    let hosts: [HostMonitorItem]
    @Binding var focusedHostID: UUID?
    var compact = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let focused = hosts.first { $0.id == focusedHostID }
        let plotData = buildChartData(for: focused.map { [$0] } ?? hosts)

        Group {
            if compact {
                HStack(spacing: 12) {
                    plot(plotData, focused: focused)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) { legendItems }
                    }
                    .frame(width: 146)
                }
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    plot(plotData, focused: focused)
                        .chartYAxisLabel {
                            Text("ms").font(DiagnosticTypography.monoDetail)
                        }
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 6) { legendItems }
                    }
                    .frame(height: 24)
                }
            }
        }
        .onChange(of: hosts.map(\.id)) { ids in
            if let focusedHostID, !ids.contains(focusedHostID) {
                self.focusedHostID = nil
            }
        }
    }

    @ViewBuilder
    private func plot(_ plotData: ChartPlotData, focused: HostMonitorItem?) -> some View {
        if plotData.linePoints.isEmpty && plotData.lossPoints.isEmpty {
            Text(focused.map { "\($0.targetInput) 暂无采样" } ?? "暂无采样")
                .font(DiagnosticTypography.body)
                .foregroundStyle(WorkbenchPalette.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Chart {
                RuleMark(y: .value("基线", 0.0))
                    .foregroundStyle(Color.secondary.opacity(0.22))
                    .lineStyle(StrokeStyle(lineWidth: 0.75))

                ForEach(plotData.linePoints) { point in
                    LineMark(
                        x: .value("序号", Double(point.seq)),
                        y: .value("延迟 (ms)", point.rttMs),
                        series: .value("分段", point.seriesKey)
                    )
                    .foregroundStyle(by: .value("目标", point.hostLabel))
                    .lineStyle(StrokeStyle(lineWidth: 1.8))

                    if point.isIsolated {
                        PointMark(
                            x: .value("序号", Double(point.seq)),
                            y: .value("延迟 (ms)", point.rttMs)
                        )
                        .foregroundStyle(by: .value("目标", point.hostLabel))
                        .symbolSize(24)
                    }
                }

                ForEach(plotData.lossPoints) { loss in
                    PointMark(
                        x: .value("序号", Double(loss.seq)),
                        y: .value("延迟 (ms)", 0.0)
                    )
                    .symbol {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.red)
                    }
                    .accessibilityLabel(Text("\(loss.hostLabel)，第 \(loss.seq) 次探测超时"))
                }
            }
            .chartXScale(domain: plotData.xDomain)
            .chartYScale(domain: plotData.yDomain)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: compact ? 4 : 6)) { value in
                    if let v = value.as(Double.self),
                       abs(v - v.rounded()) < 0.01,
                       Int(v.rounded()) >= plotData.minSeq,
                       Int(v.rounded()) <= plotData.maxSeq {
                        AxisGridLine()
                        AxisTick()
                        AxisValueLabel {
                            Text(String(Int(v.rounded()))).font(DiagnosticTypography.monoDetail)
                        }
                    }
                }
            }
            .chartYAxis {
                if compact {
                    AxisMarks(position: .leading, values: [0, plotData.topTick]) { value in
                        AxisGridLine()
                        AxisTick()
                        AxisValueLabel {
                            if let y = value.as(Double.self) {
                                let label = y.formatted(.number.precision(.fractionLength(0...2)))
                                Text(y == 0 ? label : "\(label) ms")
                                    .font(DiagnosticTypography.monoDetail)
                            }
                        }
                    }
                } else {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                        if let y = value.as(Double.self), y >= -0.001 {
                            AxisGridLine()
                            AxisTick()
                            AxisValueLabel {
                                Text(y, format: .number.precision(.fractionLength(0...2)))
                                    .font(DiagnosticTypography.monoDetail)
                            }
                        }
                    }
                }
            }
            .chartForegroundStyleScale(domain: hosts.map(\.targetInput), range: hosts.indices.map { color(at: $0) })
            .chartLegend(.hidden)
        }
    }

    private var legendItems: some View {
        ForEach(Array(hosts.enumerated()), id: \.element.id) { index, host in
            let focused = focusedHostID == host.id
            Button {
                focusedHostID = focused ? nil : host.id
            } label: {
                HStack(spacing: 5) {
                    Capsule()
                        .fill(color(at: index))
                        .frame(width: 13, height: 3)
                    Text(host.targetInput)
                        .font(DiagnosticTypography.monoDetail)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: compact ? 112 : 220, alignment: .leading)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, compact ? 2 : 4)
                .background(focused ? WorkbenchPalette.line.opacity(0.5) : .clear, in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(focusedHostID == nil || focused ? WorkbenchPalette.ink : WorkbenchPalette.muted)
            .accessibilityValue(focused ? "单独显示" : "")
            .help(legendHelp(for: host, focused: focused))
        }
    }

    private func legendHelp(for host: HostMonitorItem, focused: Bool) -> String {
        let address = host.resolvedIP.flatMap { $0 == host.targetInput ? nil : $0 }
        let target = address.map { "\(host.targetInput) · \($0)" } ?? host.targetInput
        return "\(target) · \(focused ? "显示全部曲线" : "单独查看此目标")"
    }

    private func color(at index: Int) -> Color {
        let colors = colorScheme == .dark ? Self.darkColors : Self.lightColors
        return colors[index % colors.count]
    }

    private func buildChartData(for hosts: [HostMonitorItem]) -> ChartPlotData {
        var linePoints: [ChartSegmentPoint] = []
        var lossPoints: [ChartLossPoint] = []

        for host in hosts {
            let label = host.targetInput
            var segmentIndex = 0
            var currentRun: [PingSample] = []

            func flushRun() {
                guard !currentRun.isEmpty else { return }
                let isolated = currentRun.count == 1
                let seriesKey = "\(host.id.uuidString)#\(segmentIndex)"
                for sample in currentRun {
                    if let rtt = sample.rttMs {
                        linePoints.append(
                            ChartSegmentPoint(
                                id: "\(seriesKey)-\(sample.seq)",
                                hostLabel: label,
                                seriesKey: seriesKey,
                                seq: sample.seq,
                                rttMs: rtt,
                                isIsolated: isolated
                            )
                        )
                    }
                }
                segmentIndex += 1
                currentRun.removeAll(keepingCapacity: true)
            }

            for sample in host.stats.samples {
                if sample.rttMs != nil {
                    currentRun.append(sample)
                } else {
                    flushRun()
                    lossPoints.append(
                        ChartLossPoint(
                            id: "\(host.id.uuidString)-loss-\(sample.seq)",
                            hostLabel: label,
                            seq: sample.seq
                        )
                    )
                }
            }
            flushRun()
        }

        let allSeqs = linePoints.map(\.seq) + lossPoints.map(\.seq)
        let minSeq = allSeqs.min() ?? 1
        let maxSeq = allSeqs.max() ?? 10
        let xSpan = max(Double(maxSeq - minSeq), 1.0)
        let xLower = Double(minSeq) - max(0.35, xSpan * 0.03)
        let xUpper = Double(maxSeq) + max(0.45, xSpan * 0.04)

        let maxRTT = max(linePoints.map(\.rttMs).max() ?? 10.0, 5.0)
        let yUpper = maxRTT * 1.14
        let yLower = -yUpper * 0.10

        return ChartPlotData(
            linePoints: linePoints,
            lossPoints: lossPoints,
            xDomain: xLower...xUpper,
            yDomain: yLower...yUpper,
            topTick: maxRTT,
            minSeq: minSeq,
            maxSeq: maxSeq
        )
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
            context.stroke(baseline, with: .color(.secondary.opacity(0.2)), lineWidth: 0.75)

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
                    context.fill(Path(ellipseIn: dropRect), with: .color(.red))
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
