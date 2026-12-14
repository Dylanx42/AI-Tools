import Foundation
import SwiftUI

struct NmapView: View {
    @ObservedObject private var theme = WorkbenchThemeSelection.shared
    @ObservedObject var store: NmapStore
    @ObservedObject var interfaceContext: DiagnosticInterfaceContext
    var onSendToPingTop: (String) -> Void = { _ in }
    var onSendToMTR: (String) -> Void = { _ in }
    var onSendToJoint: (String) -> Void = { _ in }

    @StateObject private var ui = DiagnosisPageState()

    @StateObject private var filterState = PortFilterState()
    private var resultFilter: PortResultFilter { filterState.value }

    @MainActor
    private final class PortFilterState: ObservableObject {
        @Published var value: PortResultFilter = .all
    }

    private enum PortResultFilter: String, CaseIterable {
        case all = "全部"
        case open = "开放"
        case closed = "关闭"
        case uncertain = "未确认"

        func matches(_ port: NmapPortEntry) -> Bool {
            switch self {
            case .all: true
            case .open: port.state == .open
            case .closed: port.state == .closed
            case .uncertain: port.state != .open && port.state != .closed
            }
        }

        var tint: Color {
            switch self {
            case .all: WorkbenchPalette.accent
            case .open: WorkbenchPalette.healthy
            case .closed: WorkbenchPalette.muted
            case .uncertain: WorkbenchPalette.warning
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                DiagnosticPageTitle(tab: .nmap)
                runStatus.pill
                Spacer(minLength: 4)
                settings
                transferMenu(primaryTransferTarget)
                DiagnosisReportTools(filename: "nmap-report", payload: { ReportExporter.payload(from: store) },
                                     command: { store.result?.commandLine ?? store.equivalentCommandPreview }, error: $ui.exportError)
            }
            HStack(spacing: 10) {
                DiagnosisField(label: "目标", prompt: "IP / 主机名 / CIDR", text: $store.targetInput)
                    .onSubmit(startScan)
                    .help("支持 CIDR，最大 /22")
                    .disabled(store.isScanning)
                if !store.hostDiscoveryOnly {
                    DiagnosisField(label: "端口", prompt: "22,80,443", text: ports)
                        .frame(maxWidth: 350)
                        .help("支持端口范围，如 8000-8080")
                        .disabled(store.isScanning)
                }
                DiagnosisAction(title: "开始检测", running: store.isScanning, target: store.targetInput,
                                start: startScan, stop: stopScan)
                    .disabled(store.pendingConfirmationWarning != nil && !store.isScanning)
            }
            HStack(spacing: 10) {
                DiagnosisMenu(title: store.selectedPreset == .hostDiscoveryOnly ? "仅发现主机" : store.selectedPreset.rawValue) {
                    Picker("端口模板", selection: Binding(get: { store.selectedPreset }, set: { store.applyPreset($0) })) {
                        ForEach(NmapPreset.allCases, id: \.self) { preset in
                            Text(preset == .hostDiscoveryOnly ? "仅发现主机" : preset.rawValue).tag(preset)
                        }
                    }
                    .pickerStyle(.inline)
                }
                .accessibilityLabel("端口模板")
                .accessibilityValue(store.selectedPreset.rawValue)
                .disabled(store.isScanning)
                Spacer(minLength: 4)
                if store.isScanning, store.result != nil {
                    Text("下方为上次结果").font(DiagnosticTypography.detail)
                }
            }
            .foregroundStyle(WorkbenchPalette.muted)
            if let warning = store.pendingConfirmationWarning {
                confirmationBanner(warning)
            }
            DiagnosisError(exportError: $ui.exportError, storeError: $store.errorMessage)
            resultsArea
        }
        .diagnosisPage()
        .environment(\.workbenchTheme, theme.current)
        .onAppear { if !store.isScanning { store.refreshBinaryAvailability() } }
    }

    private var runStatus: DiagnosisRunStatus {
        if store.isScanning { return .running }
        if store.pendingConfirmationWarning != nil { return .confirming }
        if ui.stopped { return .stopped }
        if let message = store.errorMessage {
            return message == "扫描已取消。" ? .cancelled : .failed
        }
        return store.result == nil ? .idle : .completed
    }

    private func startScan() {
        guard !store.isScanning, store.pendingConfirmationWarning == nil,
              !store.targetInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        ui.stopped = false
        store.startScan()
    }

    private func stopScan() {
        store.stopScan()
        ui.stopped = true
    }

    private var ports: Binding<String> {
        Binding(get: { store.portSpec }, set: { value in
            guard !store.isScanning else { return }
            store.portSpec = value
            if value != store.selectedPreset.defaultPorts { store.selectedPreset = .custom }
        })
    }

    private var settings: some View {
        DiagnosisOptions(selectedInterface: $store.selectedInterface, interfaceContext: interfaceContext,
                         running: store.isScanning) {
            Toggle("识别服务版本", isOn: $store.serviceVersionDetection)
                .disabled(store.hostDiscoveryOnly || !store.hasNmapBinary)
            Text("当前引擎 · \(Text(engineLabel).font(DiagnosticTypography.monoDetail))")
                .font(DiagnosticTypography.detail)
                .foregroundStyle(WorkbenchPalette.muted)
            if !store.hasNmapBinary {
                Text("安装 nmap 后可启用服务版本识别。")
                    .font(DiagnosticTypography.detail)
                    .foregroundStyle(WorkbenchPalette.muted)
            }
        }
    }

    private var engineLabel: String {
        if !store.hasNmapBinary {
            return store.hostDiscoveryOnly ? "内置 ICMP" : "内置 TCP Connect"
        }
        if store.hostDiscoveryOnly { return "nmap -sn" }
        return store.serviceVersionDetection ? "nmap -sT -sV" : "nmap -sT"
    }

    private func confirmationBanner(_ warning: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(DiagnosticTypography.section)
                .foregroundStyle(WorkbenchPalette.warning)
                .accessibilityHidden(true)
            Text(warning)
                .font(DiagnosticTypography.body)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                Button("取消") { store.cancelPendingConfirmation() }
                .buttonStyle(DiagnosisControlStyle())
                Button("确认继续扫描") {
                    guard !store.isScanning, store.pendingConfirmationWarning != nil else { return }
                    store.startScan(confirmedLargeScope: true)
                }
                .buttonStyle(DiagnosisControlStyle(prominent: true))
            }
            .controlSize(.small)
            .fixedSize()
        }
        .padding(12)
        .diagnosisPanel(fill: WorkbenchPalette.warning.opacity(0.10))
    }

    // MARK: - Results

    @ViewBuilder
    private var resultsArea: some View {
        if let scan = store.result {
            let ports = scan.hosts.flatMap(\.ports)
            summaryStrip(for: scan, ports: ports)
            let filter = ports.isEmpty ? PortResultFilter.all : resultFilter
            if filter != .all && !ports.contains(where: filter.matches) {
                DiagnosisPlaceholder(icon: "line.3.horizontal.decrease.circle",
                                     title: "没有符合此状态的端口", detail: "可切回「全部」查看当前结果。")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(scan.hosts) { host in
                            let shown = host.ports.filter(filter.matches)
                            if filter == .all || !shown.isEmpty {
                                hostResultCard(host, ports: shown)
                            }
                        }
                    }
                }
            }
        } else {
            DiagnosisPlaceholder(icon: "network",
                                 title: store.isScanning ? "正在检测…" : "等待检测",
                                 detail: store.hostDiscoveryOnly ? "当前模板仅发现主机。" :
                                    "选择端口模板，或输入端口号及范围，例如 22,443,8000-8080。")
        }
    }

    private func summaryStrip(for scan: NmapScanResult, ports: [NmapPortEntry]) -> some View {
        let open = ports.lazy.filter { $0.state == .open }.count
        let closed = ports.lazy.filter { $0.state == .closed }.count
        let counts: [PortResultFilter: Int] = [
            .all: ports.count, .open: open, .closed: closed, .uncertain: ports.count - open - closed
        ]
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                Text("\(scan.hosts.count) 台主机")
                    .font(DiagnosticTypography.section)
                    .fixedSize()
                if !ports.isEmpty {
                    HStack(spacing: 5) {
                        ForEach(PortResultFilter.allCases, id: \.self) { option in
                            filterChip(option, count: counts[option, default: 0])
                        }
                    }
                    .fixedSize()
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("端口状态筛选")
                }
                Spacer(minLength: 2)
                Text(verbatim: scan.engineLabel)
                    .font(DiagnosticTypography.monoDetail)
                    .lineLimit(1).truncationMode(.middle).help(scan.engineLabel)
                if let elapsed = scan.elapsedSeconds {
                    Text(String(format: "%.2f s", elapsed))
                        .font(DiagnosticTypography.detail)
                        .fixedSize()
                }
            }
            .foregroundStyle(WorkbenchPalette.muted)
            .monospacedDigit()
            if !scan.summary.isEmpty {
                Text(verbatim: scan.summary)
                    .font(DiagnosticTypography.detail)
                    .foregroundStyle(WorkbenchPalette.muted)
                    .lineLimit(2).help(scan.summary)
                    .textSelection(.enabled)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .diagnosisPanel()
    }

    private func filterChip(_ option: PortResultFilter, count: Int) -> some View {
        let selected = resultFilter == option
        return Button { filterState.value = option } label: {
            Text("\(option.rawValue) \(count)")
                .font(DiagnosticTypography.detail.weight(.medium))
                .foregroundStyle(selected ? option.tint : WorkbenchPalette.ink)
                .padding(.horizontal, 9)
                .frame(height: 25)
                .background(selected ? option.tint.opacity(0.12) : WorkbenchPalette.canvas, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(selected ? option.tint.opacity(0.55) : WorkbenchPalette.line)
                        .allowsHitTesting(false)
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(option == .uncertain ? "包含无应答、过滤或扫描无法确定的状态；不等于已判定拦截" :
                "筛选后仅改变界面，导出仍包含全部结果")
    }

    private func hostResultCard(_ host: NmapHostResult, ports: [NmapPortEntry]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(host.address)
                    .font(DiagnosticTypography.mono.weight(.semibold))
                    .fixedSize().textSelection(.enabled)
                if let name = host.hostname, !name.isEmpty, name != host.address {
                    Text(name).font(DiagnosticTypography.monoDetail)
                        .foregroundStyle(WorkbenchPalette.muted)
                        .lineLimit(1).truncationMode(.middle).help(name)
                        .textSelection(.enabled)
                }
                DiagnosticPill(text: hostStatusLabel(host.status),
                               tint: host.status == "up" ? WorkbenchPalette.healthy : WorkbenchPalette.muted)
                    .fixedSize().help(host.status)
                Spacer(minLength: 0)
                if !host.statusReason.isEmpty {
                    Text(host.statusReason).font(DiagnosticTypography.monoDetail)
                        .foregroundStyle(WorkbenchPalette.muted)
                        .lineLimit(1).help(host.statusReason)
                        .textSelection(.enabled)
                }
                transferMenu(host.address)
            }
            if ports.isEmpty {
                Text("无端口记录").font(DiagnosticTypography.detail).foregroundStyle(WorkbenchPalette.muted)
            } else {
                DiagnosticPortTable(ports: ports)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .diagnosisPanel()
    }

    private func hostStatusLabel(_ status: String) -> String {
        switch status {
        case "up": return "在线"
        case "down": return "无响应"
        case "", "unknown": return "未知"
        default: return status
        }
    }

    private func transferMenu(_ target: String?) -> some View {
        DiagnosisMenu(title: "发送到") {
            if let target {
                Button(WorkbenchTab.pingTop.title) { onSendToPingTop(target) }
                Button(WorkbenchTab.mtr.title) { onSendToMTR(target) }
                Button(WorkbenchTab.joint.title) { onSendToJoint(target) }
            }
        }
        .disabled(target == nil)
        .help(target ?? "请先输入目标")
    }

    private var primaryTransferTarget: String? {
        if let firstHost = store.result?.hosts.first?.address {
            return firstHost
        }
        let trimmed = store.targetInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// Header and rows use the same column proportions without measuring each row with GeometryReader.
struct DiagnosisEvidenceColumns: Layout {
    let fractions: [CGFloat]
    private let spacing: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 520, height: 0)).width
        let gaps = spacing * CGFloat(max(0, subviews.count - 1))
        let available = max(0, width - gaps)
        let height = zip(fractions, subviews).map { fraction, subview in
            subview.sizeThatFits(ProposedViewSize(width: available * fraction, height: proposal.height)).height
        }.max() ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let available = max(0, bounds.width - spacing * CGFloat(max(0, subviews.count - 1)))
        var x = bounds.minX
        for (fraction, subview) in zip(fractions, subviews) {
            let width = available * fraction
            subview.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width + spacing
        }
    }
}

struct DiagnosticPortTable: View {
    let ports: [NmapPortEntry]
    // 综合诊断并排显示时，端口列仍需完整容纳 65535/tcp。
    private let fractions: [CGFloat] = [0.19, 0.16, 0.41, 0.24]

    var body: some View {
        VStack(spacing: 0) {
            DiagnosisEvidenceColumns(fractions: fractions) {
                Text("端口")
                Text("状态")
                Text("服务 / 版本")
                Text("判定依据")
            }
            .diagnosisTableHeader()
            LazyVStack(spacing: 0) {
                ForEach(ports) { port in
                    portRow(port)
                }
            }
        }
    }

    private func portRow(_ port: NmapPortEntry) -> some View {
        let service = [port.serviceName, port.product, port.version].filter { !$0.isEmpty }.joined(separator: " ")
        return DiagnosisEvidenceColumns(fractions: fractions) {
            Text(verbatim: "\(port.port)/\(port.protocolName)")
                .font(DiagnosticTypography.mono.weight(.semibold))
                .lineLimit(1)
            DiagnosticPortStatus(state: port.state)
            Text(verbatim: service.isEmpty ? "—" : service)
                .lineLimit(2)
                .help(service)
            Text(verbatim: port.reason.isEmpty ? "—" : port.reason)
                .font(DiagnosticTypography.monoDetail)
                .foregroundStyle(WorkbenchPalette.muted)
                .lineLimit(2)
                .help(port.reason)
        }
        .textSelection(.enabled)
        .diagnosisTableRow(separator: port.id != ports.last?.id)
    }
}

struct DiagnosticPortStatus: View {
    let state: NmapPortEntry.PortState

    var body: some View {
        let (detail, color) = presentation
        Text(state.badgeText)
            .font(DiagnosticTypography.detail.weight(.medium))
            .foregroundStyle(color)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(color.opacity(0.10), in: Capsule())
            .help(detail)
            .accessibilityLabel(detail)
    }

    private var presentation: (String, Color) {
        switch state {
        case .open: return ("open · 监听中", WorkbenchPalette.healthy)
        case .closed: return ("closed · 可达未监听（RST）", WorkbenchPalette.muted)
        case .filtered: return ("filtered · 防火墙或 ACL 过滤，也可能回程不可达", WorkbenchPalette.warning)
        case .openFiltered: return ("open|filtered · 开放或被过滤", WorkbenchPalette.warning)
        case .closedFiltered: return ("closed|filtered · 关闭或被过滤", WorkbenchPalette.warning)
        case .unfiltered: return ("unfiltered · 未过滤", WorkbenchPalette.accent)
        case .unknown: return ("unknown · 未知", WorkbenchPalette.muted)
        }
    }
}
