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

    private enum PathColumn {
        static let hop: CGFloat = 32
        static let loss: CGFloat = 65
        static let delay: CGFloat = 108
        static let spacing: CGFloat = 10
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                DiagnosticPageTitle(tab: .joint)
                Spacer(minLength: 4)
                DiagnosisOptions(selectedInterface: $store.selectedInterface, interfaceContext: interfaceContext,
                                 running: store.isRunning) { EmptyView() }
                Menu("发送到") {
                    if let target = store.snapshot?.targetInput {
                        Button(WorkbenchTab.pingTop.title) { onSendToPingTop(target) }
                        Button(WorkbenchTab.mtr.title) { onSendToMTR(target) }
                        Button(WorkbenchTab.nmap.title) { onSendToNmap(target) }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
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
                                start: startDiagnosis, stop: { store.stopDiagnosis() })
            }
            HStack(spacing: 8) {
                step("连通性", store.step1PingStatus)
                WorkbenchPalette.line.frame(height: 1)
                step("路径", store.step2PathStatus)
                WorkbenchPalette.line.frame(height: 1)
                step("端口", store.step3PortStatus)
                WorkbenchPalette.line.frame(height: 1)
                step("综合结论", store.step4ConclusionStatus)
            }
            DiagnosisError(exportError: $ui.exportError, storeError: $store.errorMessage)
            if let snapshot = store.snapshot {
                evidence(snapshot)
            } else {
                DiagnosisPlaceholder(icon: "waveform.path.ecg",
                                     title: store.isRunning ? "正在诊断…" : "等待诊断",
                                     detail: "结合 10 次 ICMP 往返、逐跳路径和关键端口状态，判断目标可达性。")
            }
        }
        .diagnosisPage()
        .environment(\.workbenchTheme, theme.current)
    }

    private func startDiagnosis() {
        guard !store.isRunning,
              !store.targetInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        store.startDiagnosis()
    }

    private func step(_ title: String, _ status: JointStepStatus) -> some View {
        HStack(spacing: 5) {
            if status == .running {
                ProgressView().controlSize(.small).frame(width: 16, height: 16)
            } else {
                let (icon, color) = statusPresentation(status)
                Image(systemName: icon).foregroundStyle(color).accessibilityHidden(true)
            }
            Text(title).font(DiagnosticTypography.label)
            Text(status.rawValue).font(DiagnosticTypography.detail).foregroundStyle(WorkbenchPalette.muted)
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    private func statusPresentation(_ status: JointStepStatus) -> (String, Color) {
        switch status {
        case .pending: return ("circle", WorkbenchPalette.muted)
        case .running: return ("arrow.triangle.2.circlepath", WorkbenchPalette.accent)
        case .completed: return ("checkmark.circle.fill", .green)
        case .failed: return ("xmark.circle.fill", .red)
        case .cancelled: return ("slash.circle.fill", .orange)
        }
    }

    private func evidence(_ snap: JointDiagnosisSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let conclusion = snap.conclusion {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Label("综合结论", systemImage: "checklist")
                            .font(DiagnosticTypography.section)
                        Spacer(minLength: 6)
                        Text(snap.targetInput).font(DiagnosticTypography.monoDetail)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .foregroundStyle(WorkbenchPalette.accent)
                    Text(conclusion.overallSummary)
                        .font(DiagnosticTypography.body.weight(.medium))
                        .monospacedDigit().lineLimit(3)
                        .help(conclusion.overallSummary)
                }
                .textSelection(.enabled)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(WorkbenchPalette.selectionTint, in: RoundedRectangle(cornerRadius: 10))
            }
            ScrollView {
                evidenceDetails(snap)
            }
        }
    }

    private func evidenceDetails(_ snap: JointDiagnosisSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("采集证据", systemImage: "doc.text.magnifyingglass")
                .font(DiagnosticTypography.section).accessibilityAddTraits(.isHeader)
            if snap.conclusion != nil {
                Text(ReportExporter.fixedDisclaimer)
                    .font(DiagnosticTypography.detail).foregroundStyle(WorkbenchPalette.muted)
            }
            DisclosureGroup("本机网络与目标") {
                VStack(alignment: .leading, spacing: 6) {
                    let target = Text(snap.targetInput).font(DiagnosticTypography.mono)
                    let ports = Text(snap.portSpec).font(DiagnosticTypography.mono)
                    Text("目标 \(target) · 端口 \(ports)")
                    if let ip = snap.resolvedIP, ip != snap.targetInput {
                        Text("解析地址 \(Text(ip).font(DiagnosticTypography.mono))")
                    }
                    Text(snap.localContext.summaryLine).font(DiagnosticTypography.monoDetail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .padding(.top, 6)
            }
            .foregroundStyle(WorkbenchPalette.muted)
            DisclosureGroup("01  连通性与抖动") { pingCard(snap).padding(.top, 6) }
            DisclosureGroup("02  IP 路径") { pathCard(snap).padding(.top, 6) }
            DisclosureGroup("03  端口证据") { portsCard(snap).padding(.top, 6) }
            if let conclusion = snap.conclusion, !conclusion.falsePositiveChecks.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("误判核对").font(DiagnosticTypography.section)
                    ForEach(conclusion.falsePositiveChecks, id: \.self) { check in
                        Text(check).foregroundStyle(WorkbenchPalette.muted)
                    }
                }
                .textSelection(.enabled)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .diagnosisPanel()
            }
        }
    }

    private func pingCard(_ snap: JointDiagnosisSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("连通性与抖动").font(DiagnosticTypography.section)
                Spacer(minLength: 8)
                if let ping = snap.pingSummary, let loss = ping.sampledLossPercent {
                    Text("\(ping.received)/\(ping.sent) 响应")
                        .monospacedDigit()
                        .foregroundStyle(WorkbenchPalette.muted)
                    Text("丢包").foregroundStyle(WorkbenchPalette.muted)
                    DiagnosticLossText(percent: loss)
                }
            }

            if let ping = snap.pingSummary {
                if ping.sampledLossPercent != nil {
                    HStack(spacing: 10) {
                        metricPair("最小延迟", ping.minMs)
                        metricPair("平均延迟", ping.avgMs)
                        metricPair("最大延迟", ping.maxMs)
                        metricPair("抖动", ping.stdDevMs).help("往返延迟的标准差")
                    }
                } else {
                    Text("暂无有效 ICMP 样本").foregroundStyle(WorkbenchPalette.muted)
                }
            } else {
                Text("连通性探测 · \(store.step1PingStatus.rawValue)")
                    .foregroundStyle(WorkbenchPalette.muted)
            }
            if let conclusion = snap.conclusion {
                Text(conclusion.reachabilityLayer).monospacedDigit().foregroundStyle(WorkbenchPalette.muted)
            }
        }
        .padding(14)
        .diagnosisPanel()
    }

    private func pathCard(_ snap: JointDiagnosisSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("逐跳路径").font(DiagnosticTypography.section)
                Spacer(minLength: 8)
                if let diag = snap.mtrDiagnosis {
                    DiagnosticPill(text: diag.severity.label, tint: diag.severity.tint, showDot: true)
                }
            }
            if let diag = snap.mtrDiagnosis {
                Text(diag.title).font(DiagnosticTypography.label)
                Text(diag.detail).monospacedDigit().foregroundStyle(WorkbenchPalette.muted)
            }

            if !snap.mtrHops.isEmpty {
                Divider()
                pathHeader
                ForEach(snap.mtrHops) { hop in
                    pathRow(hop)
                }
            } else {
                Text("逐跳探测 · \(store.step2PathStatus.rawValue)")
                    .foregroundStyle(WorkbenchPalette.muted)
            }
        }
        .padding(14)
        .diagnosisPanel()
    }

    private var pathHeader: some View {
        HStack(spacing: PathColumn.spacing) {
            Text("跳数").frame(width: PathColumn.hop, alignment: .leading)
            Text("地址").frame(maxWidth: .infinity, alignment: .leading)
            Text("丢包率").frame(width: PathColumn.loss, alignment: .trailing)
            Text("平均延迟（ms）").frame(width: PathColumn.delay, alignment: .trailing)
        }
        .font(DiagnosticTypography.label)
        .foregroundStyle(WorkbenchPalette.muted)
    }

    private func pathRow(_ hop: MTRHopItem) -> some View {
        let loss = hop.sampledLossPercent
        let average = loss == nil ? nil : hop.avgMs
        return HStack(spacing: PathColumn.spacing) {
            Text("\(hop.hop)")
                .monospacedDigit()
                .foregroundStyle(WorkbenchPalette.muted)
                .frame(width: PathColumn.hop, alignment: .leading)
            Group {
                if let ip = hop.ip {
                    Text(ip).font(DiagnosticTypography.mono).textSelection(.enabled)
                } else {
                    Text("\(Text("*").font(DiagnosticTypography.mono)) 无回应")
                        .foregroundStyle(WorkbenchPalette.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            DiagnosticLossText(percent: loss)
                .frame(width: PathColumn.loss, alignment: .trailing)
            Text(average.map { String(format: "%.1f", $0) } ?? "—")
                .monospacedDigit()
                .foregroundStyle(average == nil ? WorkbenchPalette.muted : WorkbenchPalette.ink)
                .frame(width: PathColumn.delay, alignment: .trailing)
        }
    }

    private func portsCard(_ snap: JointDiagnosisSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("端口与服务").font(DiagnosticTypography.section)
                Spacer(minLength: 8)
                if let scan = snap.nmapResult {
                    Text("引擎 · \(Text(scan.engineLabel).font(DiagnosticTypography.monoDetail))")
                        .font(DiagnosticTypography.detail)
                        .foregroundStyle(WorkbenchPalette.muted)
                }
            }
            if let scan = snap.nmapResult {
                let ports = scan.hosts.first?.ports ?? []
                if ports.isEmpty {
                    Text(scan.summary).foregroundStyle(WorkbenchPalette.muted)
                } else {
                    Divider()
                    ForEach(ports) { port in
                        portRow(port)
                    }
                }
                if let conclusion = snap.conclusion {
                    Text(conclusion.serviceLayer).monospacedDigit().foregroundStyle(WorkbenchPalette.muted)
                }
            } else {
                Text("端口检测 · \(store.step3PortStatus.rawValue)")
                    .foregroundStyle(WorkbenchPalette.muted)
            }
        }
        .padding(14)
        .diagnosisPanel()
    }

    private func portRow(_ port: NmapPortEntry) -> some View {
        let service = [port.serviceName, port.product, port.version].filter { !$0.isEmpty }.joined(separator: " ")
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: "\(port.port)/\(port.protocolName)")
                .font(DiagnosticTypography.mono.weight(.semibold))
                .frame(width: 82, alignment: .leading)
            DiagnosticPortStatus(state: port.state)
                .frame(width: 86, alignment: .leading)
            Text(service.isEmpty ? "—" : service)
                .monospacedDigit()
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(port.reason.isEmpty ? "—" : port.reason)
                .font(DiagnosticTypography.monoDetail)
                .foregroundStyle(WorkbenchPalette.muted)
                .multilineTextAlignment(.trailing)
                .frame(width: 112, alignment: .trailing)
        }
        .textSelection(.enabled)
    }

    private func metricPair(_ label: String, _ value: Double?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(DiagnosticTypography.detail).foregroundStyle(WorkbenchPalette.muted)
            Text(value.map { String(format: "%.2f ms", $0) } ?? "—")
                .font(DiagnosticTypography.mono.weight(.medium))
                .foregroundStyle(value == nil ? WorkbenchPalette.muted : WorkbenchPalette.ink)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 5)
    }
}
