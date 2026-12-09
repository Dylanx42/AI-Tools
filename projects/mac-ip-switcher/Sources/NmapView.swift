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
            case .open: .green
            case .closed: .red
            case .uncertain: .orange
            }
        }
    }

    private enum Column {
        static let port: CGFloat = 84
        static let status: CGFloat = 108
        static let reason: CGFloat = 112
        static let spacing: CGFloat = 12
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                DiagnosticPageTitle(tab: .nmap)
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
                                start: startScan, stop: { store.stopScan() })
                    .disabled(store.pendingConfirmationWarning != nil && !store.isScanning)
            }
            HStack(spacing: 10) {
                Picker("端口模板", selection: Binding(get: { store.selectedPreset }, set: { store.applyPreset($0) })) {
                    ForEach(NmapPreset.allCases, id: \.self) { preset in
                        Text(preset == .hostDiscoveryOnly ? "仅发现主机" : preset.rawValue).tag(preset)
                    }
                }
                .fixedSize()
                .disabled(store.isScanning)
                Spacer(minLength: 4)
                if store.isScanning {
                    ProgressView().controlSize(.small)
                    Text(store.result == nil ? "正在检测…" : "正在检测，下方为上次结果")
                        .font(DiagnosticTypography.detail)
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

    private func startScan() {
        guard !store.isScanning, store.pendingConfirmationWarning == nil,
              !store.targetInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        store.startScan()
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
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(warning)
                .font(DiagnosticTypography.body)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                Button("取消") { store.cancelPendingConfirmation() }
                    .buttonStyle(.bordered)
                Button("确认继续扫描") {
                    guard !store.isScanning, store.pendingConfirmationWarning != nil else { return }
                    store.startScan(confirmedLargeScope: true)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            }
            .controlSize(.small)
            .fixedSize()
        }
        .padding(10)
        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(.orange.opacity(0.4))
                .allowsHitTesting(false)
        }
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
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text("\(scan.hosts.count) 台主机").font(DiagnosticTypography.section)
                if !ports.isEmpty {
                    ForEach(PortResultFilter.allCases, id: \.self) { option in
                        let count = ports.reduce(into: 0) { if option.matches($1) { $0 += 1 } }
                        Button { filterState.value = option } label: {
                            DiagnosticPill(text: "\(option.rawValue) \(count)", tint: option.tint, showDot: true)
                                .overlay {
                                    Capsule().strokeBorder(option.tint.opacity(resultFilter == option ? 0.65 : 0))
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(resultFilter == option ? .isSelected : [])
                        .help(option == .uncertain ? "包含无应答、过滤或扫描无法确定的状态；不等于已判定拦截" : "筛选后仅改变界面，导出仍包含全部结果")
                    }
                }
                Spacer(minLength: 4)
                if let elapsed = scan.elapsedSeconds {
                    Text(String(format: "%.2f s", elapsed))
                        .font(DiagnosticTypography.detail)
                        .foregroundStyle(WorkbenchPalette.muted)
                }
            }
            .monospacedDigit()
            Text("引擎 \(Text(scan.engineLabel).font(DiagnosticTypography.monoDetail)) · \(scan.summary)")
                .font(DiagnosticTypography.detail)
                .monospacedDigit()
                .foregroundStyle(WorkbenchPalette.muted)
                .textSelection(.enabled)
        }
        .padding(12)
        .background(WorkbenchPalette.selectionTint.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    private func hostResultCard(_ host: NmapHostResult, ports: [NmapPortEntry]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(host.address).font(DiagnosticTypography.mono.weight(.semibold))
                        .textSelection(.enabled)
                    if let name = host.hostname, !name.isEmpty, name != host.address {
                        Text(name).font(DiagnosticTypography.monoDetail)
                            .foregroundStyle(WorkbenchPalette.muted)
                            .lineLimit(1).truncationMode(.middle).help(name)
                    }
                }
                Spacer(minLength: 4)
                DiagnosticPill(text: hostStatusLabel(host.status),
                               tint: host.status == "up" ? .green : WorkbenchPalette.muted, showDot: true)
                    .fixedSize()
                    .help(host.status)
                if !host.statusReason.isEmpty {
                    Text(host.statusReason).font(DiagnosticTypography.monoDetail)
                        .foregroundStyle(WorkbenchPalette.muted)
                        .lineLimit(1).help(host.statusReason)
                }
                transferMenu(host.address)
            }
            if ports.isEmpty {
                Text("无端口记录").font(DiagnosticTypography.detail).foregroundStyle(WorkbenchPalette.muted)
            } else {
                Divider()
                HStack(spacing: Column.spacing) {
                    Text("端口").frame(width: Column.port, alignment: .leading)
                    Text("状态").frame(width: Column.status, alignment: .leading)
                    Text("服务 / 版本").frame(maxWidth: .infinity, alignment: .leading)
                    Text("判定依据").frame(width: Column.reason, alignment: .trailing)
                }
                .font(DiagnosticTypography.label)
                .foregroundStyle(WorkbenchPalette.muted)
                LazyVStack(spacing: 0) {
                    ForEach(ports) { port in
                        portRow(port)
                        if port.id != ports.last?.id { Divider() }
                    }
                }
            }
        }
        .padding(12)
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

    private func portRow(_ port: NmapPortEntry) -> some View {
        let service = [port.serviceName, port.product, port.version].filter { !$0.isEmpty }.joined(separator: " ")
        return HStack(alignment: .firstTextBaseline, spacing: Column.spacing) {
            Text(verbatim: "\(port.port)/\(port.protocolName)")
                .font(DiagnosticTypography.mono.weight(.semibold))
                .frame(width: Column.port, alignment: .leading)
            DiagnosticPortStatus(state: port.state)
                .frame(width: Column.status, alignment: .leading)
            Text(service.isEmpty ? "—" : service)
                .monospacedDigit()
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(port.reason.isEmpty ? "—" : port.reason)
                .font(DiagnosticTypography.monoDetail)
                .foregroundStyle(WorkbenchPalette.muted)
                .multilineTextAlignment(.trailing)
                .frame(width: Column.reason, alignment: .trailing)
        }
        .textSelection(.enabled)
        .padding(.vertical, 7)
    }

    private func transferMenu(_ target: String?) -> some View {
        Menu("发送到") {
            if let target {
                Button(WorkbenchTab.pingTop.title) { onSendToPingTop(target) }
                Button(WorkbenchTab.mtr.title) { onSendToMTR(target) }
                Button(WorkbenchTab.joint.title) { onSendToJoint(target) }
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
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

struct DiagnosticPortStatus: View {
    let state: NmapPortEntry.PortState

    var body: some View {
        let (detail, color) = presentation
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6).accessibilityHidden(true)
            Text(state.badgeText)
        }
        .fixedSize()
        .help(detail)
        .accessibilityLabel(detail)
    }

    private var presentation: (String, Color) {
        switch state {
        case .open: return ("open · 监听中", .green)
        case .closed: return ("closed · 可达未监听（RST）", WorkbenchPalette.muted)
        case .filtered: return ("filtered · 防火墙或 ACL 过滤，也可能回程不可达", .orange)
        case .openFiltered: return ("open|filtered · 开放或被过滤", .orange)
        case .closedFiltered: return ("closed|filtered · 关闭或被过滤", .orange)
        case .unfiltered: return ("unfiltered · 未过滤", .blue)
        case .unknown: return ("unknown · 未知", WorkbenchPalette.muted)
        }
    }
}
