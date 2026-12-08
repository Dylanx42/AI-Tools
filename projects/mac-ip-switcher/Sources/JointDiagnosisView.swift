import Foundation
import SwiftUI

@MainActor
private final class JointUIState: ObservableObject {
    @Published var exportErrorMessage: String?
    @Published var copiedCommands = false
}

struct JointDiagnosisView: View {
    @ObservedObject var store: JointDiagnosisStore
    @ObservedObject var interfaceContext: DiagnosticInterfaceContext
    var onSendToPingTop: (String) -> Void = { _ in }
    var onSendToMTR: (String) -> Void = { _ in }
    var onSendToNmap: (String) -> Void = { _ in }

    @StateObject private var ui = JointUIState()

    var body: some View {
        VStack(spacing: 8) {
            controlsCard
            progressStrip
            if let err = ui.exportErrorMessage ?? store.errorMessage {
                errorBanner(err)
            }
            contentScroll
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Controls Card

    private var controlsCard: some View {
        DiagnosticCard {
            VStack(spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        targetField
                        portsField
                        InterfacePickerControl(
                            selectedInterface: $store.selectedInterface,
                            interfaceContext: interfaceContext,
                            disabled: store.isRunning
                        )
                    }
                    VStack(spacing: 6) {
                        HStack(spacing: 8) {
                            targetField
                            portsField
                        }
                        HStack {
                            InterfacePickerControl(
                                selectedInterface: $store.selectedInterface,
                                interfaceContext: interfaceContext,
                                disabled: store.isRunning
                            )
                            Spacer(minLength: 0)
                        }
                    }
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        actionButtons
                        Spacer(minLength: 4)
                        exportButtons
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            actionButtons
                            Spacer(minLength: 0)
                        }
                        HStack {
                            exportButtons
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
        }
    }

    private var targetField: some View {
        HStack(spacing: 6) {
            Text("目标")
                .font(.caption.weight(.medium))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: true, vertical: false)
            TextField("单一 IPv4 或域名（如 10.20.88.10）", text: $store.targetInput)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .frame(minWidth: 150)
                .onSubmit {
                    if !store.isRunning {
                        store.startDiagnosis()
                    }
                }
        }
    }

    private var portsField: some View {
        HStack(spacing: 6) {
            Text("关键端口")
                .font(.caption.weight(.medium))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: true, vertical: false)
            TextField("22,443,10050", text: $store.portSpec)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .frame(minWidth: 115, maxWidth: 195)
                .disabled(store.isRunning)
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 6) {
            Button {
                store.startDiagnosis()
            } label: {
                HStack(spacing: 5) {
                    if store.isRunning {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    Text(store.isRunning ? "取证中…" : "一键联合取证")
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(store.isRunning || store.targetInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            Button("停止") {
                store.stopDiagnosis()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(!store.isRunning)
        }
    }

    private var exportButtons: some View {
        DiagnosticExportButtons(baseFilename: "joint-diagnosis-report") {
            ReportExporter.payload(from: store)
        } onError: { msg in
            ui.exportErrorMessage = msg
        }
    }

    // MARK: - 4-Step Progress Bar

    private var progressStrip: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                stepBadge(number: "1", title: "活不活 / 稳不稳", status: store.step1PingStatus)
                stepBadge(number: "2", title: "哪里坏", status: store.step2PathStatus)
                stepBadge(number: "3", title: "开什么", status: store.step3PortStatus)
                stepBadge(number: "4", title: "综合结论", status: store.step4ConclusionStatus)
            }
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    stepBadge(number: "1", title: "活不活 / 稳不稳", status: store.step1PingStatus)
                    stepBadge(number: "2", title: "哪里坏", status: store.step2PathStatus)
                }
                HStack(spacing: 8) {
                    stepBadge(number: "3", title: "开什么", status: store.step3PortStatus)
                    stepBadge(number: "4", title: "综合结论", status: store.step4ConclusionStatus)
                }
            }
        }
    }

    private func stepBadge(number: String, title: String, status: JointStepStatus) -> some View {
        let tint = statusColor(status)
        return HStack(spacing: 6) {
            if status == .running {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 14, height: 14)
            } else {
                Image(systemName: statusIcon(status))
                    .font(.caption)
                    .foregroundColor(tint)
            }
            Text("\(number). \(title)")
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 2)
            Text(status.rawValue)
                .font(.caption2.weight(.semibold))
                .foregroundColor(tint)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(status == .pending ? Color(nsColor: .controlBackgroundColor) : tint.opacity(0.11))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder((status == .pending ? Color(nsColor: .separatorColor) : tint).opacity(0.45), lineWidth: 0.75)
        )
    }

    private func statusColor(_ status: JointStepStatus) -> Color {
        switch status {
        case .pending: return .secondary
        case .running: return .blue
        case .completed: return .green
        case .failed: return .red
        case .cancelled: return .orange
        }
    }

    private func statusIcon(_ status: JointStepStatus) -> String {
        switch status {
        case .pending: return "circle"
        case .running: return "arrow.triangle.2.circlepath"
        case .completed: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .cancelled: return "slash.circle.fill"
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "xmark.octagon.fill")
                .foregroundColor(.red)
            Text(message)
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("关闭") {
                ui.exportErrorMessage = nil
                store.errorMessage = nil
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.red.opacity(0.12)))
    }

    // MARK: - Evidence Content

    @ViewBuilder
    private var contentScroll: some View {
        if let snap = store.snapshot {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    contextAndCommandsCard(snap)
                    layer1PingCard(snap)
                    layer2PathCard(snap)
                    layer3PortsCard(snap)
                    layer4ConclusionCard(snap)
                    crossTabFooter(snap)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            DiagnosticCard {
                VStack(spacing: 8) {
                    Text("四步自动化联合取证")
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.secondary)
                    Text("依次采集：1) 10 次 ICMP 往返与抖动 → 2) Traceroute + 逐跳 ICMP 采样（自动识别控制面限速）→ 3) 关键业务端口开放/关闭/过滤状态 → 4) 综合结论与误判排查。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 520)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func contextAndCommandsCard(_ snap: JointDiagnosisSnapshot) -> some View {
        DiagnosticCard {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Label("本机网络上下文与等效复核命令", systemImage: "network")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Text("目标：\(snap.targetInput) (\(snap.resolvedIP ?? "—")) · 端口：\(snap.portSpec)")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.secondary)
                }

                Text(snap.localContext.summaryLine)
                    .font(.caption)
                    .foregroundColor(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                if !snap.equivalentCommands.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(snap.equivalentCommands, id: \.self) { cmd in
                                Text(cmd)
                                    .font(.system(.caption2, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Button {
                            let all = snap.equivalentCommands.joined(separator: "\n")
                            if DiagnosticExporterUI.copyText(all) {
                                ui.copiedCommands = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                    ui.copiedCommands = false
                                }
                            }
                        } label: {
                            Label(ui.copiedCommands ? "已复制" : "复制命令", systemImage: ui.copiedCommands ? "checkmark" : "doc.on.doc")
                                .font(.caption2)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    .padding(7)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                }
            }
        }
    }

    private func layer1PingCard(_ snap: JointDiagnosisSnapshot) -> some View {
        DiagnosticCard {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("证据层 1 · 活不活 & 稳不稳（ICMP 探测）")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if let ping = snap.pingSummary {
                        DiagnosticPill(
                            text: "\(ping.received)/\(ping.sent) 响应 · 丢包 \(String(format: "%.1f%%", ping.lossPercent))",
                            tint: ping.received == 0 ? .red : (ping.lossPercent > 0 ? .orange : .green)
                        )
                        .monospacedDigit()
                    }
                }

                if let ping = snap.pingSummary {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 6)], spacing: 4) {
                        metricPair("最小 RTT", ping.minMs.map { String(format: "%.2f ms", $0) } ?? "—")
                        metricPair("平均 RTT", ping.avgMs.map { String(format: "%.2f ms", $0) } ?? "—")
                        metricPair("最大 RTT", ping.maxMs.map { String(format: "%.2f ms", $0) } ?? "—")
                        metricPair("抖动 StdDev", ping.stdDevMs.map { String(format: "%.2f ms", $0) } ?? "—")
                    }
                    if let conclusion = snap.conclusion {
                        Text(conclusion.reachabilityLayer)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                } else {
                    Text("等待第 1 步 ICMP 探测结果…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    private func layer2PathCard(_ snap: JointDiagnosisSnapshot) -> some View {
        DiagnosticCard {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("证据层 2 · 哪里坏（MTR 路径定位）")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if let diag = snap.mtrDiagnosis {
                        DiagnosticPill(text: diag.severity.label, tint: mtrSeverityColor(diag.severity), showDot: true)
                    }
                }

                if let diag = snap.mtrDiagnosis {
                    Text(diag.title)
                        .font(.caption.weight(.semibold))
                    Text(diag.detail)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !snap.mtrHops.isEmpty {
                    Divider()
                    ForEach(snap.mtrHops) { hop in
                        HStack(spacing: 6) {
                            Text("#\(hop.hop)")
                                .font(.system(.caption2, design: .monospaced).monospacedDigit())
                                .foregroundColor(.secondary)
                                .frame(width: 28, alignment: .leading)
                            Text(hop.ip ?? "*")
                                .font(.system(.caption2, design: .monospaced))
                                .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)
                            Text(String(format: "丢包 %.1f%%", hop.stats.lossPercent))
                                .font(.system(.caption2, design: .monospaced).monospacedDigit())
                                .foregroundColor(hop.stats.lossPercent >= 10 ? .red : (hop.stats.lossPercent > 0 ? .orange : .secondary))
                                .frame(width: 78, alignment: .trailing)
                            Text(hop.stats.avgMs.map { String(format: "均 %.1f ms", $0) } ?? "—")
                                .font(.system(.caption2, design: .monospaced).monospacedDigit())
                                .frame(width: 74, alignment: .trailing)
                        }
                    }
                } else {
                    Text("等待第 2 步逐跳路径诊断…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    private func layer3PortsCard(_ snap: JointDiagnosisSnapshot) -> some View {
        DiagnosticCard {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("证据层 3 · 开什么（端口与服务核验）")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if let nmap = snap.nmapResult {
                        DiagnosticPill(text: nmap.engineLabel, tint: nmap.usedFallback ? .orange : .blue)
                    }
                }

                if let nmap = snap.nmapResult {
                    let ports = nmap.hosts.first?.ports ?? []
                    if ports.isEmpty {
                        Text(nmap.summary)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(ports) { port in
                            HStack(spacing: 8) {
                                Text("\(String(port.port))/\(port.protocolName)")
                                    .font(.system(.caption, design: .monospaced).weight(.semibold).monospacedDigit())
                                    .frame(width: 68, alignment: .leading)
                                DiagnosticPill(
                                    text: "\(port.state.badgeText) (\(port.state.rawValue))",
                                    tint: port.state == .open ? .green : (port.state == .closed ? .secondary : .orange),
                                    showDot: true
                                )
                                let svc = [port.serviceName, port.product, port.version].filter { !$0.isEmpty }.joined(separator: " ")
                                Text(svc.isEmpty ? "—" : svc)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundColor(.secondary)
                                Spacer()
                                Text(port.reason)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    if let conclusion = snap.conclusion {
                        Text(conclusion.serviceLayer)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                } else {
                    Text("等待第 3 步端口核验结果…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    private func layer4ConclusionCard(_ snap: JointDiagnosisSnapshot) -> some View {
        DiagnosticCard {
            VStack(alignment: .leading, spacing: 7) {
                Text("第四层 · 综合结论与误判边界核对")
                    .font(.subheadline.weight(.semibold))

                if let conclusion = snap.conclusion {
                    Text(conclusion.overallSummary)
                        .font(.callout.weight(.medium))
                        .foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.09)))

                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(conclusion.falsePositiveChecks, id: \.self) { check in
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "checkmark.shield")
                                    .font(.caption)
                                    .foregroundColor(.blue)
                                    .padding(.top, 2)
                                Text(check)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                } else {
                    Text("完成前三步取证后将自动生成四层综合判断与误判检查项。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Divider()

                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.top, 1)
                    Text(ReportExporter.fixedDisclaimer)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func crossTabFooter(_ snap: JointDiagnosisSnapshot) -> some View {
        HStack(spacing: 8) {
            Text("延伸排查")
                .font(.caption)
                .foregroundColor(.secondary)
            Button("在 PingTop 持续盯盘") { onSendToPingTop(snap.targetInput) }
                .buttonStyle(.bordered)
                .controlSize(.small)
            Button("在 MTR 深入追踪") { onSendToMTR(snap.targetInput) }
                .buttonStyle(.bordered)
                .controlSize(.small)
            Button("在 Nmap 扩展端口扫描") { onSendToNmap(snap.targetInput) }
                .buttonStyle(.bordered)
                .controlSize(.small)
            Spacer()
        }
    }

    private func metricPair(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption2)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 4)
            Text(value)
                .font(.system(.caption, design: .monospaced).monospacedDigit())
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: .textBackgroundColor)))
    }

    private func mtrSeverityColor(_ severity: MTRDiagnosis.Severity) -> Color {
        switch severity {
        case .healthy: return .green
        case .rateLimitedIntermediate: return .blue
        case .pathDegraded: return .orange
        case .targetUnreachable: return .red
        case .partialBlind: return .yellow
        }
    }
}
