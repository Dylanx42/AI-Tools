import Foundation
import SwiftUI

struct JointDiagnosisView: View {
    @ObservedObject private var theme = WorkbenchThemeSelection.shared
    @ObservedObject var store: JointDiagnosisStore
    @ObservedObject var interfaceContext: DiagnosticInterfaceContext
    var onSendToPingTop: (String) -> Void = { _ in }
    var onSendToMTR: (String) -> Void = { _ in }
    var onSendToNmap: (String) -> Void = { _ in }

    @StateObject private var ui = DiagnosisPageState()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                DiagnosticPageTitle(tab: .joint)
                runStatus.pill
                Spacer(minLength: 4)
                DiagnosisOptions(selectedInterface: $store.selectedInterface, interfaceContext: interfaceContext,
                                 running: store.isRunning) { EmptyView() }
                DiagnosisMenu(title: "发送到") {
                    if let target = store.snapshot?.targetInput {
                        Button(WorkbenchTab.pingTop.title) { onSendToPingTop(target) }
                        Button(WorkbenchTab.mtr.title) { onSendToMTR(target) }
                        Button(WorkbenchTab.nmap.title) { onSendToNmap(target) }
                    }
                }
                .disabled(store.snapshot == nil)
                DiagnosisReportTools(filename: "joint-diagnosis-report",
                                     payload: { ReportExporter.payload(from: store) },
                                     command: { store.snapshot?.equivalentCommands.joined(separator: "\n") ?? "" },
                                     error: $ui.exportError)
            }
            HStack(spacing: 10) {
                DiagnosisField(label: "目标", prompt: "单一 IPv4 或域名", text: $store.targetInput)
                    .onSubmit(startDiagnosis)
                    .disabled(store.isRunning)
                DiagnosisField(label: "关键端口", prompt: "22,443,10050", text: $store.portSpec)
                    .frame(maxWidth: 300)
                    .disabled(store.isRunning)
                DiagnosisAction(title: "开始诊断", running: store.isRunning, target: store.targetInput,
                                start: startDiagnosis, stop: stopDiagnosis)
            }
            progress
            DiagnosisError(exportError: $ui.exportError, storeError: $store.errorMessage)
            if let snapshot = store.snapshot {
                JointDiagnosisEvidence(
                    snapshot: snapshot,
                    pingStatus: store.step1PingStatus,
                    pathStatus: store.step2PathStatus,
                    portStatus: store.step3PortStatus
                )
                .id(snapshot.id)
            } else {
                DiagnosisPlaceholder(icon: "waveform.path.ecg",
                                     title: store.isRunning ? "正在诊断…" : "等待诊断",
                                     detail: "结合 10 次 ICMP 往返、逐跳路径和关键端口状态，判断目标可达性。")
            }
        }
        .diagnosisPage()
        .environment(\.workbenchTheme, theme.current)
    }

    private var runStatus: DiagnosisRunStatus {
        if store.isRunning { return .running }
        let steps = [store.step1PingStatus, store.step2PathStatus, store.step3PortStatus, store.step4ConclusionStatus]
        if ui.stopped { return .stopped }
        if steps.contains(.cancelled) || store.errorMessage == "联合诊断已取消。" { return .cancelled }
        if steps.contains(.failed) || store.errorMessage != nil { return .failed }
        return store.step4ConclusionStatus == .completed ? .completed : .idle
    }

    private func startDiagnosis() {
        guard !store.isRunning,
              !store.targetInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        ui.stopped = false
        store.startDiagnosis()
    }

    private func stopDiagnosis() {
        store.stopDiagnosis()
        ui.stopped = true
    }

    private var progress: some View {
        HStack(spacing: 8) {
            step("连通性", store.step1PingStatus)
            stepRule
            step("路径", store.step2PathStatus)
            stepRule
            step("端口", store.step3PortStatus)
            stepRule
            step("综合结论", store.step4ConclusionStatus)
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .diagnosisPanel()
    }

    private var stepRule: some View {
        WorkbenchPalette.line.frame(width: 1, height: 16).accessibilityHidden(true)
    }

    private func step(_ title: String, _ status: JointStepStatus) -> some View {
        let (icon, color) = statusPresentation(status)
        return HStack(spacing: 6) {
            if status == .running {
                ProgressView().controlSize(.small).frame(width: 13, height: 13)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: icon).foregroundStyle(color).accessibilityHidden(true)
            }
            Text(title).font(DiagnosticTypography.label)
            Text(status.rawValue).font(DiagnosticTypography.detail).foregroundStyle(WorkbenchPalette.muted)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func statusPresentation(_ status: JointStepStatus) -> (String, Color) {
        switch status {
        case .pending: return ("circle", WorkbenchPalette.muted)
        case .running: return ("arrow.triangle.2.circlepath", WorkbenchPalette.accent)
        case .completed: return ("checkmark.circle.fill", WorkbenchPalette.healthy)
        case .failed: return ("xmark.circle.fill", WorkbenchPalette.failure)
        case .cancelled: return ("slash.circle.fill", WorkbenchPalette.warning)
        }
    }
}

enum JointTraceCollapse {
    /// Zero-based ranges into the input. A fully unanswered, consecutive trace can be folded even below three hops.
    static func ranges(_ hops: [MTRHopItem]) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var start = hops.startIndex
        while start < hops.endIndex {
            guard isUnanswered(hops[start]) else {
                start += 1
                continue
            }
            var end = start + 1
            while end < hops.endIndex, isUnanswered(hops[end]),
                  hops[end - 1].hop < Int.max, hops[end].hop == hops[end - 1].hop + 1 {
                end += 1
            }
            if end - start >= 3 || (start == hops.startIndex && end == hops.endIndex) {
                result.append(start..<end)
            }
            start = end
        }
        return result
    }

    fileprivate static func isUnanswered(_ hop: MTRHopItem) -> Bool {
        hop.ip == nil && visibleHostname(hop) == nil && !hop.isTarget &&
            hop.discoveryRTT == nil && hop.stats.received == 0 &&
            hop.lastMs == nil && hop.minMs == nil && hop.avgMs == nil &&
            hop.maxMs == nil && hop.stdDevMs == nil
    }

    fileprivate static func visibleHostname(_ hop: MTRHopItem) -> String? {
        guard let name = hop.hostname, !name.isEmpty, name != "*", name != "???", name != hop.ip else {
            return nil
        }
        return name
    }
}

@MainActor
private final class JointTraceExpansion: ObservableObject {
    @Published var expanded: Set<Range<Int>> = []

    func toggle(_ range: Range<Int>) {
        if expanded.remove(range) == nil { expanded.insert(range) }
    }
}

struct JointDiagnosisEvidence: View {
    let snapshot: JointDiagnosisSnapshot
    var pingStatus: JointStepStatus = .pending
    var pathStatus: JointStepStatus = .pending
    var portStatus: JointStepStatus = .pending

    @StateObject private var traceExpansion = JointTraceExpansion()
    private let pathFractions: [CGFloat] = [0.16, 0.40, 0.20, 0.24]

    var body: some View {
        GeometryReader { bounds in
            // 两张表各需约 520 点，窄窗保留单列和原有滚动顺序。
            let layout = bounds.size.width >= 1050
                ? AnyLayout(HStackLayout(alignment: .top, spacing: 10))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            evidence(layout)
        }
    }

    private func evidence(_ layout: AnyLayout) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let conclusion = snapshot.conclusion {
                    conclusionCard(conclusion)
                }
                pingCard
                layout {
                    pathCard
                    portsCard
                }
                localContext
                    .padding(12)
                    .diagnosisPanel()
                if let conclusion = snapshot.conclusion {
                    Text(ReportExporter.fixedDisclaimer)
                        .font(DiagnosticTypography.detail).foregroundStyle(WorkbenchPalette.muted)
                        .textSelection(.enabled)
                    if !conclusion.falsePositiveChecks.isEmpty {
                        reviewCard(conclusion.falsePositiveChecks)
                    }
                }
            }
        }
    }

    private func conclusionCard(_ conclusion: JointDiagnosisConclusion) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Label("综合结论", systemImage: "checklist")
                    .font(DiagnosticTypography.section)
                    .foregroundStyle(WorkbenchPalette.accent)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 6)
                Text(snapshot.targetInput)
                    .font(DiagnosticTypography.monoDetail)
                    .foregroundStyle(WorkbenchPalette.muted)
                    .lineLimit(1).truncationMode(.middle).help(snapshot.targetInput)
            }
            Text(conclusion.overallSummary)
                .font(DiagnosticTypography.body.weight(.medium))
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
        }
        .textSelection(.enabled)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .diagnosisPanel()
        .overlay(alignment: .leading) {
            Capsule().fill(WorkbenchPalette.accent)
                .frame(width: 3.5).padding(.vertical, 8).padding(.leading, 4)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private var pingCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("连通性与抖动").font(DiagnosticTypography.section)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 6)
                if let ping = snapshot.pingSummary, let loss = ping.sampledLossPercent {
                    let percent = String(format: "%.1f%%", loss)
                    let tint = loss >= 10 ? WorkbenchPalette.failure :
                        (loss > 0 ? WorkbenchPalette.warning : WorkbenchPalette.healthy)
                    DiagnosticPill(text: "\(ping.received)/\(ping.sent) 响应 · 丢包\(percent)", tint: tint)
                        .monospacedDigit()
                        .fixedSize()
                }
            }
            if let ping = snapshot.pingSummary, ping.sampledLossPercent != nil {
                HStack(spacing: 0) {
                    metric("最小", ping.minMs)
                    metricRule
                    metric("平均", ping.avgMs)
                    metricRule
                    metric("最大", ping.maxMs)
                    metricRule
                    metric("抖动", ping.stdDevMs).help("往返延迟的标准差")
                }
                .padding(.vertical, 8)
                .background(WorkbenchPalette.canvas, in: RoundedRectangle(cornerRadius: 7))
            } else {
                Text(snapshot.pingSummary == nil ? "连通性探测 · \(pingStatus.rawValue)" : "暂无有效 ICMP 样本")
                    .foregroundStyle(WorkbenchPalette.muted)
            }
            if let conclusion = snapshot.conclusion {
                Text(conclusion.reachabilityLayer).monospacedDigit().foregroundStyle(WorkbenchPalette.muted)
                    .font(DiagnosticTypography.detail).textSelection(.enabled)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .diagnosisPanel()
    }

    private var metricRule: some View {
        WorkbenchPalette.line.frame(width: 1, height: 32).accessibilityHidden(true)
    }

    private func metric(_ title: String, _ value: Double?) -> some View {
        VStack(spacing: 3) {
            Text(title).font(DiagnosticTypography.detail).foregroundStyle(WorkbenchPalette.muted)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value.map { String(format: "%.2f", $0) } ?? "—")
                    .font(.system(size: 26, weight: .semibold, design: .monospaced))
                    .foregroundStyle(value == nil ? WorkbenchPalette.muted : WorkbenchPalette.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                if value != nil {
                    Text("ms").font(DiagnosticTypography.detail).foregroundStyle(WorkbenchPalette.muted)
                }
            }
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private var pathCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("IP 路径").font(DiagnosticTypography.section)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 6)
                if let diag = snapshot.mtrDiagnosis {
                    DiagnosticPill(text: diag.severity.label, tint: diag.severity.tint)
                        .fixedSize()
                }
            }
            if let diag = snapshot.mtrDiagnosis {
                VStack(alignment: .leading, spacing: 3) {
                    Text(diag.title).font(DiagnosticTypography.label)
                    Text(diag.detail)
                        .font(DiagnosticTypography.detail)
                        .monospacedDigit().foregroundStyle(WorkbenchPalette.muted)
                }
                .textSelection(.enabled)
            }

            if snapshot.mtrHops.isEmpty {
                Text("逐跳探测 · \(pathStatus.rawValue)")
                    .foregroundStyle(WorkbenchPalette.muted)
            } else {
                pathTable(snapshot.mtrHops)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .diagnosisPanel()
    }

    private func pathTable(_ hops: [MTRHopItem]) -> some View {
        let ranges = JointTraceCollapse.ranges(hops)
        return VStack(spacing: 0) {
            DiagnosisEvidenceColumns(fractions: pathFractions) {
                Text("跳数")
                Text("地址与主机名")
                Text("应答丢包")
                    .help("各跳点的 ICMP 应答丢包。")
                Text("平均 ms")
            }
            .diagnosisTableHeader()
            ForEach(hops.indices, id: \.self) { index in
                if let range = ranges.first(where: { $0.contains(index) }) {
                    if index == range.lowerBound {
                        let expanded = traceExpansion.expanded.contains(range)
                        collapseButton(range, in: hops, expanded: expanded)
                            .diagnosisTableRow(separator: expanded || range.upperBound < hops.endIndex)
                        if expanded {
                            ForEach(range, id: \.self) { rowIndex in
                                pathRow(hops[rowIndex], separator: rowIndex < hops.endIndex - 1)
                            }
                        }
                    }
                } else {
                    pathRow(hops[index], separator: index < hops.endIndex - 1)
                }
            }
        }
    }

    private func collapseButton(_ range: Range<Int>, in hops: [MTRHopItem], expanded: Bool) -> some View {
        let first = hops[range.lowerBound].hop
        let last = hops[range.upperBound - 1].hop
        let label = first == last ? "第 \(first) 跳" : "第 \(first)–\(last) 跳"
        let action = expanded ? "点击收起" : "点击展开全部 \(range.count) 跳"
        return Button {
            traceExpansion.toggle(range)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 12)
                    .accessibilityHidden(true)
                Text("\(label) · 均无回应（\(action)）")
                    .font(DiagnosticTypography.label)
                    .monospacedDigit()
                Spacer(minLength: 0)
            }
            .foregroundStyle(WorkbenchPalette.accent)
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(WorkbenchPalette.accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(expanded ? "已展开" : "已收起")
    }

    private func pathRow(_ hop: MTRHopItem, separator: Bool) -> some View {
        let loss = hop.sampledLossPercent
        let average = hop.avgMs
        return DiagnosisEvidenceColumns(fractions: pathFractions) {
            HStack(spacing: 4) {
                Text("\(hop.hop)").monospacedDigit().fontWeight(.medium)
                if hop.isTarget {
                    Image(systemName: "flag.fill").foregroundStyle(WorkbenchPalette.accent)
                        .help("目标终点")
                }
            }
            pathAddress(hop)
            DiagnosticLossText(percent: loss)
            Text(average.map { String(format: "%.1f", $0) } ?? "—")
                .monospacedDigit()
                .foregroundStyle(average == nil ? WorkbenchPalette.muted : WorkbenchPalette.ink)
        }
        .diagnosisTableRow(separator: separator)
    }

    private func pathAddress(_ hop: MTRHopItem) -> some View {
        let name = JointTraceCollapse.visibleHostname(hop)
        return VStack(alignment: .leading, spacing: 2) {
            if let ip = hop.ip {
                Text(verbatim: ip).font(DiagnosticTypography.mono)
                    .lineLimit(1).truncationMode(.middle).help(ip)
            }
            if let name {
                Text(verbatim: name).font(DiagnosticTypography.monoDetail)
                    .foregroundStyle(WorkbenchPalette.muted)
                    .lineLimit(1).truncationMode(.middle).help(name)
            } else if hop.ip == nil {
                Text(JointTraceCollapse.isUnanswered(hop) ? "* 无回应" : "—")
                    .foregroundStyle(WorkbenchPalette.muted)
            }
        }
        .textSelection(.enabled)
    }

    private var portsCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text("端口证据").font(DiagnosticTypography.section)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 6)
                if let scan = snapshot.nmapResult {
                    Text(verbatim: scan.engineLabel)
                        .font(DiagnosticTypography.monoDetail)
                        .foregroundStyle(WorkbenchPalette.muted)
                        .lineLimit(1).truncationMode(.middle).help(scan.engineLabel)
                }
            }
            if let scan = snapshot.nmapResult {
                let ports = scan.hosts.first?.ports ?? []
                if ports.isEmpty {
                    Text(scan.summary).foregroundStyle(WorkbenchPalette.muted)
                        .textSelection(.enabled)
                } else {
                    DiagnosticPortTable(ports: ports)
                }
                if let conclusion = snapshot.conclusion {
                    Text(conclusion.serviceLayer)
                        .font(DiagnosticTypography.detail)
                        .monospacedDigit().foregroundStyle(WorkbenchPalette.muted)
                        .textSelection(.enabled)
                }
            } else {
                Text("端口检测 · \(portStatus.rawValue)")
                    .foregroundStyle(WorkbenchPalette.muted)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .diagnosisPanel()
    }

    private var localContext: some View {
        DisclosureGroup("本机网络与目标") {
            VStack(alignment: .leading, spacing: 6) {
                let target = Text(snapshot.targetInput).font(DiagnosticTypography.mono)
                let ports = Text(snapshot.portSpec).font(DiagnosticTypography.mono)
                Text("目标 \(target) · 端口 \(ports)")
                if let ip = snapshot.resolvedIP, ip != snapshot.targetInput {
                    Text("解析地址 \(Text(ip).font(DiagnosticTypography.mono))")
                }
                Text(snapshot.localContext.summaryLine).font(DiagnosticTypography.monoDetail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            .padding(.top, 6)
        }
        .foregroundStyle(WorkbenchPalette.muted)
    }

    private func reviewCard(_ checks: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("误判核对").font(DiagnosticTypography.section)
                .accessibilityAddTraits(.isHeader)
            ForEach(checks, id: \.self) { check in
                Text(check).foregroundStyle(WorkbenchPalette.muted)
            }
        }
        .textSelection(.enabled)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .diagnosisPanel()
    }
}
