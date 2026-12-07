import Foundation
import SwiftUI

@MainActor
private final class NmapUIState: ObservableObject {
    @Published var exportErrorMessage: String?
}

struct NmapView: View {
    @ObservedObject var store: NmapStore
    @ObservedObject var interfaceContext: DiagnosticInterfaceContext
    var onSendToPingTop: (String) -> Void = { _ in }
    var onSendToMTR: (String) -> Void = { _ in }
    var onSendToJoint: (String) -> Void = { _ in }

    @StateObject private var ui = NmapUIState()

    var body: some View {
        VStack(spacing: 8) {
            controlsCard
            CommandPreviewBar(title: "等效 CLI", command: store.equivalentCommandPreview)
            if let warning = store.pendingConfirmationWarning {
                confirmationBanner(warning)
            }
            if let err = ui.exportErrorMessage ?? store.errorMessage {
                errorBanner(err)
            }
            resultsArea
            bottomBar
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            store.refreshBinaryAvailability()
        }
    }

    // MARK: - Controls Card

    private var controlsCard: some View {
        DiagnosticCard {
            VStack(alignment: .leading, spacing: 8) {
                // Row 1: Preset buttons + mode badge
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        presetButtons
                        Spacer(minLength: 4)
                        engineBadge
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            presetButtons
                            Spacer(minLength: 0)
                        }
                        engineBadge
                    }
                }

                // Row 2: Target + Ports
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        targetField
                        portField
                    }
                    VStack(spacing: 6) {
                        targetField
                        portField
                    }
                }

                // Row 3: -sV toggle, interface, scan/stop/export
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        optionsControls
                        Spacer(minLength: 4)
                        scanButtons
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            optionsControls
                            Spacer(minLength: 0)
                        }
                        HStack {
                            scanButtons
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
        }
    }

    private var presetButtons: some View {
        HStack(spacing: 4) {
            Text("模板")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: true, vertical: false)
            ForEach(NmapPreset.allCases, id: \.self) { preset in
                let selected = store.selectedPreset == preset
                Button(presetLabel(preset)) {
                    store.applyPreset(preset)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(selected ? .accentColor : .secondary)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(selected ? Color.accentColor.opacity(0.14) : Color.clear)
                )
                .fixedSize(horizontal: true, vertical: false)
                .disabled(store.isScanning)
            }
        }
    }

    private func presetLabel(_ preset: NmapPreset) -> String {
        switch preset {
        case .opsCommon: return "运维常用"
        case .networkDevice: return "网络设备"
        case .webCommon: return "Web 常用"
        case .hostDiscoveryOnly: return "主机发现 (-sn)"
        case .custom: return "自定义"
        }
    }

    @ViewBuilder
    private var engineBadge: some View {
        if store.hasNmapBinary {
            DiagnosticPill(
                text: store.hostDiscoveryOnly ? "nmap -sn（ICMP/ARP 主机发现）" : "nmap -sT（支持 -sV 服务识别）",
                tint: .green,
                showDot: true
            )
        } else {
            DiagnosticPill(
                text: "原生 TCP Connect 兜底模式（可 brew install nmap 启用服务识别）",
                tint: .orange,
                showDot: true
            )
        }
    }

    private var targetField: some View {
        HStack(spacing: 6) {
            Text("目标")
                .font(.caption.weight(.medium))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: true, vertical: false)
            TextField("IP / 主机名 / CIDR（最大 /22）", text: $store.targetInput)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .frame(minWidth: 160)
                .onSubmit {
                    if !store.isScanning {
                        store.startScan()
                    }
                }
        }
    }

    private var portField: some View {
        HStack(spacing: 6) {
            Text("端口")
                .font(.caption.weight(.medium))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: true, vertical: false)
            TextField(
                store.hostDiscoveryOnly ? "-sn 模式不扫描端口" : "如 22,80,443,8000-8080",
                text: Binding(
                    get: { store.portSpec },
                    set: { newVal in
                        store.portSpec = newVal
                        if store.selectedPreset != .custom && newVal != store.selectedPreset.defaultPorts {
                            store.selectedPreset = .custom
                        }
                    }
                )
            )
            .textFieldStyle(.roundedBorder)
            .font(.system(.body, design: .monospaced))
            .frame(minWidth: 145, maxWidth: 260)
            .disabled(store.hostDiscoveryOnly || store.isScanning)
        }
    }

    private var optionsControls: some View {
        HStack(spacing: 8) {
            Toggle("-sV 服务版本识别", isOn: $store.serviceVersionDetection)
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(store.hostDiscoveryOnly || !store.hasNmapBinary || store.isScanning)
                .help(store.hasNmapBinary ? "启用 nmap -sV 探测监听端口服务版本" : "需安装 nmap 后支持 -sV 服务版本识别")

            InterfacePickerControl(
                selectedInterface: $store.selectedInterface,
                interfaceContext: interfaceContext,
                disabled: store.isScanning
            )
        }
    }

    private var scanButtons: some View {
        HStack(spacing: 6) {
            Button(store.isScanning ? "扫描中…" : "开始扫描") {
                store.startScan()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(store.isScanning || store.targetInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            Button("停止") {
                store.stopScan()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(!store.isScanning)

            DiagnosticExportButtons(baseFilename: "nmap-report") {
                ReportExporter.payload(from: store)
            } onError: { msg in
                ui.exportErrorMessage = msg
            }
        }
    }

    // MARK: - Safety & Error Banners

    private func confirmationBanner(_ warning: String) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.title3)
                .foregroundColor(.orange)
            Text(warning)
                .font(.caption.weight(.medium))
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                Button("取消") {
                    store.cancelPendingConfirmation()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)

                Button("确认继续扫描") {
                    store.startScan(confirmedLargeScope: true)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.13)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.5), lineWidth: 0.9))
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

    // MARK: - Results Area

    @ViewBuilder
    private var resultsArea: some View {
        if let scan = store.result {
            VStack(spacing: 8) {
                summaryStrip(for: scan)
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(scan.hosts) { host in
                            hostResultCard(host)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            DiagnosticCard {
                VStack(spacing: 8) {
                    if store.isScanning {
                        ProgressView()
                            .controlSize(.regular)
                        Text("正在执行端口与可达性核验…")
                            .font(.subheadline.weight(.medium))
                    } else {
                        Text("尚未执行端口核验")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.secondary)
                        Text("open（监听中）· closed（可达未监听，返回 RST）· filtered（被防火墙/ACL 过滤或回程不可达，无响应）")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func summaryStrip(for scan: NmapScanResult) -> some View {
        let allPorts = scan.hosts.flatMap(\.ports)
        let openCount = allPorts.filter { $0.state == .open }.count
        let closedCount = allPorts.filter { $0.state == .closed }.count
        let filteredCount = allPorts.filter { $0.state == .filtered || $0.state == .openFiltered || $0.state == .closedFiltered }.count

        return DiagnosticCard {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    DiagnosticPill(text: scan.engineLabel, tint: scan.usedFallback ? .orange : .blue)
                    Text(scan.summary)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    Spacer()
                    portSummaryPills(open: openCount, closed: closedCount, filtered: filteredCount, elapsed: scan.elapsedSeconds)
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        DiagnosticPill(text: scan.engineLabel, tint: scan.usedFallback ? .orange : .blue)
                        Text(scan.summary)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                    portSummaryPills(open: openCount, closed: closedCount, filtered: filteredCount, elapsed: scan.elapsedSeconds)
                }
            }
        }
    }

    private func portSummaryPills(open: Int, closed: Int, filtered: Int, elapsed: Double?) -> some View {
        HStack(spacing: 6) {
            DiagnosticPill(text: "open \(open)", tint: .green)
                .monospacedDigit()
            DiagnosticPill(text: "closed \(closed)", tint: .secondary)
                .monospacedDigit()
            DiagnosticPill(text: "filtered \(filtered)", tint: filtered > 0 ? .orange : .secondary)
                .monospacedDigit()
            if let elapsed {
                Text(String(format: "%.2fs", elapsed))
                    .font(.system(.caption, design: .monospaced).monospacedDigit())
                    .foregroundColor(.secondary)
            }
        }
    }

    private func hostResultCard(_ host: NmapHostResult) -> some View {
        DiagnosticCard {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(host.address)
                        .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                    if let name = host.hostname, !name.isEmpty {
                        Text("(\(name))")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    DiagnosticPill(
                        text: "\(host.status) · \(host.statusReason.isEmpty ? "已检查" : host.statusReason)",
                        tint: host.status == "up" ? .green : .secondary,
                        showDot: true
                    )
                    Spacer()
                    HStack(spacing: 4) {
                        Button("PingTop") { onSendToPingTop(host.address) }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        Button("MTR") { onSendToMTR(host.address) }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        Button("取证") { onSendToJoint(host.address) }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                }

                if host.ports.isEmpty {
                    Text("主机发现模式或无端口条目（状态原因：\(host.statusReason.isEmpty ? "—" : host.statusReason)）。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Divider()
                    HStack(spacing: 6) {
                        Text("端口")
                            .frame(width: 72, alignment: .leading)
                        Text("状态解读")
                            .frame(width: 210, alignment: .leading)
                        Text("服务 / 版本")
                            .frame(minWidth: 110, maxWidth: .infinity, alignment: .leading)
                        Text("判定依据")
                            .frame(width: 90, alignment: .trailing)
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.secondary)

                    ForEach(host.ports) { port in
                        portRow(port)
                        if port.id != host.ports.last?.id {
                            Divider().opacity(0.4)
                        }
                    }
                }
            }
        }
    }

    private func portRow(_ port: NmapPortEntry) -> some View {
        let stateInfo = portStateDisplay(port.state)
        let serviceInfo = [port.serviceName, port.product, port.version]
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        return HStack(spacing: 6) {
            Text("\(String(port.port))/\(port.protocolName)")
                .font(.system(.caption, design: .monospaced).weight(.semibold).monospacedDigit())
                .frame(width: 72, alignment: .leading)

            DiagnosticPill(text: stateInfo.label, tint: stateInfo.color, showDot: true)
                .frame(width: 210, alignment: .leading)

            Text(serviceInfo.isEmpty ? (store.hasNmapBinary ? "—" : "未启用 -sV") : serviceInfo)
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(serviceInfo.isEmpty ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: 110, maxWidth: .infinity, alignment: .leading)

            Text(port.reason.isEmpty ? "—" : port.reason)
                .font(.system(.caption2, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .frame(width: 90, alignment: .trailing)
        }
        .padding(.vertical, 2)
    }

    private func portStateDisplay(_ state: NmapPortEntry.PortState) -> (label: String, color: Color) {
        switch state {
        case .open:
            return ("open · 监听中", .green)
        case .closed:
            return ("closed · 可达未监听 (RST)", .secondary)
        case .filtered:
            return ("filtered · 防火墙/ACL过滤/回程不可达", .orange)
        case .openFiltered:
            return ("open|filtered · 开放或被过滤", .orange)
        case .closedFiltered:
            return ("closed|filtered · 关闭或被过滤", .orange)
        case .unfiltered:
            return ("unfiltered · 未过滤", .blue)
        case .unknown:
            return ("unknown · 未知", .secondary)
        }
    }

    // MARK: - Bottom Bar

    private var bottomBar: some View {
        HStack(spacing: 8) {
            Text("跨页签流转")
                .font(.caption)
                .foregroundColor(.secondary)

            Button("送去 PingTop") {
                if let t = primaryTransferTarget { onSendToPingTop(t) }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(primaryTransferTarget == nil)

            Button("送去 MTR") {
                if let t = primaryTransferTarget { onSendToMTR(t) }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(primaryTransferTarget == nil)

            Button("送去联合取证") {
                if let t = primaryTransferTarget { onSendToJoint(t) }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(primaryTransferTarget == nil)

            Spacer()
        }
    }

    private var primaryTransferTarget: String? {
        if let firstHost = store.result?.hosts.first?.address {
            return firstHost
        }
        let trimmed = store.targetInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
