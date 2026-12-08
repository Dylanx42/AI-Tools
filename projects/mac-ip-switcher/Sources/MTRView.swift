import Foundation
import SwiftUI

extension MTRStore {
    var canUseUnprivilegedMtr: Bool { mtrCapable }
}

@MainActor
private final class MTRUIState: ObservableObject {
    var didCheckCapability = false
    @Published var showEngineInfoPopover = false
    @Published var exportErrorMessage: String?
}

struct MTRView: View {
    @ObservedObject var store: MTRStore
    @ObservedObject var interfaceContext: DiagnosticInterfaceContext
    var onSendToPingTop: (String) -> Void = { _ in }
    var onSendToNmap: (String) -> Void = { _ in }
    var onSendToJoint: (String) -> Void = { _ in }

    @StateObject private var ui = MTRUIState()

    var body: some View {
        VStack(spacing: 8) {
            controlsCard
            if let err = ui.exportErrorMessage ?? store.errorMessage {
                errorBanner(err)
            }
            diagnosisCard
            hopTableCard
            bottomBar
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            guard !ui.didCheckCapability else { return }
            ui.didCheckCapability = true
            await store.checkMtrCapability()
        }
    }

    // MARK: - Controls Card

    private var controlsCard: some View {
        DiagnosticCard {
            VStack(spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        targetInputField
                        InterfacePickerControl(
                            selectedInterface: $store.selectedInterface,
                            interfaceContext: interfaceContext,
                            disabled: store.isRunning
                        )
                        actionButtons
                    }
                    VStack(spacing: 6) {
                        HStack(spacing: 8) {
                            targetInputField
                            InterfacePickerControl(
                                selectedInterface: $store.selectedInterface,
                                interfaceContext: interfaceContext,
                                disabled: store.isRunning
                            )
                        }
                        HStack {
                            actionButtons
                            Spacer(minLength: 0)
                        }
                    }
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        modeAndPTControls
                        Spacer(minLength: 4)
                        engineStatusControl
                        roundStatusBadge
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 10) {
                            modeAndPTControls
                            Spacer(minLength: 0)
                            if store.currentRound > 0 {
                                DiagnosticPill(
                                    text: store.roundLimit.map { "第 \(store.currentRound)/\($0) 轮" } ?? "第 \(store.currentRound) 轮",
                                    tint: .accentColor
                                )
                                .monospacedDigit()
                            }
                        }
                        HStack(spacing: 8) {
                            engineStatusControl
                            if store.isRunning {
                                ProgressView().controlSize(.mini)
                            }
                            Text(store.phaseDescription)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
        }
    }

    private var targetInputField: some View {
        HStack(spacing: 6) {
            Text("目标")
                .font(.caption.weight(.medium))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: true, vertical: false)
            TextField("输入 IPv4 或域名（如 10.20.88.10）", text: $store.targetInput)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .frame(minWidth: 150)
                .onSubmit {
                    if !store.isRunning {
                        store.start()
                    }
                }
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 6) {
            Button(store.isRunning ? "追踪中…" : "开始追踪") {
                store.start()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(store.isRunning || store.targetInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            Button("停止") {
                store.stop()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(!store.isRunning)

            Button("清空") {
                store.clear()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(store.isRunning && store.hops.isEmpty)

            DiagnosticExportButtons(baseFilename: "mtr-report") {
                ReportExporter.payload(from: store)
            } onError: { msg in
                ui.exportErrorMessage = msg
            }
        }
    }

    private var modeAndPTControls: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                Text("模式")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                Picker("探测轮次", selection: roundModeBinding) {
                    Text("100 轮报告模式").tag(true)
                    Text("持续模式").tag(false)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(store.isRunning)
            }

            Toggle("PTR 反查", isOn: $store.resolvePTR)
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var roundModeBinding: Binding<Bool> {
        Binding(
            get: { store.roundLimit != nil },
            set: { isReportMode in
                store.roundLimit = isReportMode ? 100 : nil
            }
        )
    }

    @ViewBuilder
    private var engineStatusControl: some View {
        if store.canUseUnprivilegedMtr {
            HStack(spacing: 4) {
                Text("引擎")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                Picker(
                    "引擎",
                    selection: Binding(
                        get: { store.activeEngineMode },
                        set: { store.selectEngineMode($0) }
                    )
                ) {
                    Text("原生免密双阶段引擎 (traceroute + 内置 ICMP)").tag(MTREngineMode.nativeTwoPhase)
                    Text("mtr --json 引擎").tag(MTREngineMode.mtrJSON)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(store.isRunning)
            }
        } else {
            Button {
                store.selectEngineMode(.nativeTwoPhase)
                ui.showEngineInfoPopover = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.shield")
                        .font(.caption)
                    Text("原生免密双阶段引擎 (traceroute + 内置 ICMP)")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                }
                .foregroundColor(.blue)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.blue.opacity(0.11)))
                .overlay(Capsule().strokeBorder(Color.blue.opacity(0.3), lineWidth: 0.75))
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .popover(isPresented: $ui.showEngineInfoPopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("已自动启用原生免密兜底引擎")
                        .font(.headline)
                    Text("本机外部 mtr 需要特权原始套接字（sudo/setuid），工作台已自动使用「/usr/sbin/traceroute 发现路径 + 无特权 SOCK_DGRAM ICMP 并发逐跳探测」，免密码即可完成全部采样。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(width: 320)
            }
        }
    }

    private var roundStatusBadge: some View {
        HStack(spacing: 6) {
            if store.isRunning {
                ProgressView()
                    .controlSize(.mini)
            }
            Text(store.phaseDescription)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            if store.currentRound > 0 {
                DiagnosticPill(
                    text: store.roundLimit.map { "第 \(store.currentRound)/\($0) 轮" } ?? "第 \(store.currentRound) 轮",
                    tint: .accentColor
                )
                .monospacedDigit()
            }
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

    // MARK: - Attribution Card

    private var diagnosisCard: some View {
        let diag = store.diagnosis
        let tint: Color = {
            guard let diag else { return .secondary }
            switch diag.severity {
            case .healthy: return .green
            case .rateLimitedIntermediate: return .blue
            case .pathDegraded: return .orange
            case .targetUnreachable: return .red
            case .partialBlind: return .yellow
            }
        }()

        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: severityIcon(diag?.severity))
                .font(.title3)
                .foregroundColor(tint)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(diag?.title ?? "路径误判自动归因待命")
                        .font(.subheadline.weight(.semibold))
                    if let diag {
                        DiagnosticPill(text: diag.severity.label, tint: tint, showDot: true)
                    }
                    Spacer()
                    if let ip = store.resolvedIP, !ip.isEmpty {
                        Text("解析 IP：\(ip)")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                }
                Text(diag?.detail ?? "自动区分「中间跳控制面 ICMP 限速」与「端到端路径劣化」：仅当丢包或高延迟持续传递至终点时才判定路径劣化。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(diag == nil ? Color(nsColor: .controlBackgroundColor) : tint.opacity(0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder((diag == nil ? Color(nsColor: .separatorColor) : tint).opacity(0.45), lineWidth: 0.85)
        )
    }

    private func severityIcon(_ severity: MTRDiagnosis.Severity?) -> String {
        switch severity {
        case .healthy: return "checkmark.circle.fill"
        case .rateLimitedIntermediate: return "gauge.with.dots.needle.33percent"
        case .pathDegraded: return "exclamationmark.triangle.fill"
        case .targetUnreachable: return "xmark.circle.fill"
        case .partialBlind: return "eye.slash.fill"
        case nil: return "point.topleft.down.curvedto.point.bottomright.up"
        }
    }

    // MARK: - Hop Table

    private var hopTableCard: some View {
        let scaleMax = max(store.hops.compactMap(\.stats.maxMs).max() ?? 10.0, 5.0)
        let suspectHop = store.diagnosis?.suspectHop

        return DiagnosticCard {
            VStack(spacing: 0) {
                hopHeader
                Divider()
                if store.hops.isEmpty {
                    VStack(spacing: 6) {
                        Text("尚无路径跳点数据")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.secondary)
                        Text("输入目标主机或 IPv4，点击「开始追踪」发现逐跳路径并采集 Best / Avg / Wrst 延迟分布。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 150)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(store.hops) { hop in
                                hopRow(hop, scaleMax: scaleMax, isSuspect: suspectHop == hop.hop)
                                Divider().opacity(0.45)
                            }
                        }
                    }
                    .frame(minHeight: 160, maxHeight: .infinity)
                }
            }
        }
    }

    private var hopHeader: some View {
        HStack(spacing: 4) {
            Text("Hop#")
                .frame(width: 34, alignment: .leading)
            Text("IP / 主机名")
                .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)
            Text("Loss%")
                .frame(width: 46, alignment: .trailing)
            Text("Snt")
                .frame(width: 34, alignment: .trailing)
            Text("Last")
                .frame(width: 44, alignment: .trailing)
            Text("Avg")
                .frame(width: 44, alignment: .trailing)
            Text("Best")
                .frame(width: 44, alignment: .trailing)
            Text("Wrst")
                .frame(width: 44, alignment: .trailing)
            Text("StDev")
                .frame(width: 44, alignment: .trailing)
            Text("延迟区间 (Best–Avg–Wrst)")
                .frame(minWidth: 88, idealWidth: 124, maxWidth: 156, alignment: .leading)
                .padding(.leading, 12)
        }
        .font(.caption2.weight(.semibold))
        .foregroundColor(.secondary)
        .padding(.bottom, 5)
    }

    private func hopRow(_ hop: MTRHopItem, scaleMax: Double, isSuspect: Bool) -> some View {
        HStack(spacing: 4) {
            HStack(spacing: 2) {
                Text("\(hop.hop)")
                    .font(.system(.caption, design: .monospaced).weight(.semibold).monospacedDigit())
                if hop.isTarget {
                    Image(systemName: "flag.fill")
                        .font(.system(size: 8.5))
                        .foregroundColor(.accentColor)
                        .help("目标终点")
                }
            }
            .frame(width: 34, alignment: .leading)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(hop.ip ?? "*（无 ICMP 回应）")
                        .font(.system(.caption, design: .monospaced).weight(.medium))
                        .foregroundColor(hop.ip == nil ? .secondary : .primary)
                        .lineLimit(1)
                    if isSuspect {
                        DiagnosticPill(text: "关注跳", tint: .orange)
                    }
                }
                if let host = hop.hostname, !host.isEmpty, host != hop.ip {
                    Text(host)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

            Text(String(format: "%.1f%%", hop.stats.lossPercent))
                .font(.system(.caption, design: .monospaced).monospacedDigit())
                .foregroundColor(hop.stats.lossPercent >= 10 ? .red : (hop.stats.lossPercent > 0 ? .orange : .primary))
                .frame(width: 46, alignment: .trailing)

            Text("\(hop.stats.sent)")
                .font(.system(.caption, design: .monospaced).monospacedDigit())
                .frame(width: 34, alignment: .trailing)

            hopRTTCell(hop.stats.lastMs, width: 44)
            hopRTTCell(hop.stats.avgMs, width: 44)
            hopRTTCell(hop.stats.minMs, width: 44)
            hopRTTCell(hop.stats.maxMs, width: 44)
            hopRTTCell(hop.stats.stdDevMs, width: 44)

            MTRLatencyRangeBar(
                best: hop.stats.minMs,
                avg: hop.stats.avgMs,
                worst: hop.stats.maxMs,
                lossPercent: hop.stats.lossPercent,
                scaleMax: scaleMax
            )
            .frame(minWidth: 88, idealWidth: 124, maxWidth: 156, minHeight: 16, maxHeight: 16)
            .padding(.leading, 12)
        }
        .padding(.vertical, 4)
        .background(isSuspect ? Color.orange.opacity(0.06) : Color.clear)
        .contextMenu {
            if let ip = hop.ip {
                Button("复制跳点 IP：\(ip)") { _ = DiagnosticExporterUI.copyText(ip) }
                Button("送该跳点去 PingTop") { onSendToPingTop(ip) }
                Button("送该跳点去 Nmap") { onSendToNmap(ip) }
                Button("送该跳点去联合取证") { onSendToJoint(ip) }
            }
        }
    }

    private func hopRTTCell(_ value: Double?, width: CGFloat) -> some View {
        Text(value.map { String(format: "%.1f", $0) } ?? "—")
            .font(.system(.caption, design: .monospaced).monospacedDigit())
            .foregroundColor(value == nil ? .secondary : .primary)
            .frame(width: width, alignment: .trailing)
            .lineLimit(1)
    }

    // MARK: - Bottom Bar (CLI Preview + Cross-Tab Jumps)

    private var bottomBar: some View {
        VStack(spacing: 6) {
            CommandPreviewBar(title: "等效 CLI", command: fullEquivalentCLI)

            HStack(spacing: 8) {
                Text("跨页签流转")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Button("送去 PingTop") {
                    if let t = activeTargetForTransfer { onSendToPingTop(t) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(activeTargetForTransfer == nil)

                Button("送去 Nmap") {
                    if let t = activeTargetForTransfer { onSendToNmap(t) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(activeTargetForTransfer == nil)

                Button("送去联合取证") {
                    if let t = activeTargetForTransfer { onSendToJoint(t) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(activeTargetForTransfer == nil)

                Spacer()
            }
        }
    }

    private var activeTargetForTransfer: String? {
        let trimmed = store.targetInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return store.resolvedIP
    }

    private var fullEquivalentCLI: String {
        let target = store.resolvedIP
            ?? (store.targetInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "<target>"
                : store.targetInput.trimmingCharacters(in: .whitespacesAndNewlines))
        let mtrCycles = store.roundLimit.map { "-c \($0)" } ?? "-c 100"
        let ifaceFlag = store.selectedInterface.flatMap { try? TargetValidator.validateInterface($0) }.map { " -I \($0)" } ?? ""
        if store.activeEngineMode == .mtrJSON && store.canUseUnprivilegedMtr {
            return store.equivalentCommandPreview
        }
        return "\(store.equivalentCommandPreview)  |  等效复核: mtr -rw \(mtrCycles)\(ifaceFlag) \(target)"
    }
}

// MARK: - Hop Latency Range Bar

private struct MTRLatencyRangeBar: View {
    let best: Double?
    let avg: Double?
    let worst: Double?
    let lossPercent: Double
    let scaleMax: Double

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 10)
            let safeScale = max(scaleMax, 1.0)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.16))
                    .frame(height: 6)

                if let best, let avg, let worst {
                    let startRatio = min(max(best / safeScale, 0), 1)
                    let endRatio = min(max(worst / safeScale, startRatio), 1)
                    let avgRatio = min(max(avg / safeScale, startRatio), endRatio)
                    let xStart = CGFloat(startRatio) * width
                    let barWidth = max(4, CGFloat(endRatio - startRatio) * width)
                    let xAvg = min(max(CGFloat(avgRatio) * width, 3), width - 3)
                    let barColor: Color = lossPercent >= 10 ? .red : (avg >= 50 ? .orange : .green)

                    Capsule()
                        .fill(barColor.opacity(0.75))
                        .frame(width: min(barWidth, width - xStart), height: 6)
                        .offset(x: xStart)

                    Circle()
                        .fill(Color.primary)
                        .frame(width: 6, height: 6)
                        .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1))
                        .offset(x: xAvg - 3)
                }
            }
            .frame(maxHeight: .infinity)
        }
        .help(tooltipText)
    }

    private var tooltipText: String {
        guard let best, let avg, let worst else { return "暂无有效 RTT 样本" }
        return String(format: "Best: %.2f ms · Avg: %.2f ms · Wrst: %.2f ms", best, avg, worst)
    }
}
