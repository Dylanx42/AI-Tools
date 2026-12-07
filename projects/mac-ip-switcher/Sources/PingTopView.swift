import AppKit
import Charts
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Shared Diagnostic UI Context & Components

@MainActor
final class DiagnosticInterfaceContext: ObservableObject {
    @Published private(set) var interfaces: [LocalInterfaceSnapshot]
    @Published private(set) var defaultExitDevice: String?
    @Published private(set) var defaultExitLabel: String
    @Published private(set) var isRefreshing: Bool = false

    init(
        interfaces: [LocalInterfaceSnapshot] = [],
        defaultExitDevice: String? = nil,
        defaultExitLabel: String = "尚未采样"
    ) {
        self.interfaces = interfaces
        self.defaultExitDevice = defaultExitDevice
        self.defaultExitLabel = defaultExitLabel
    }

    func apply(_ context: LocalNetworkContext) {
        interfaces = context.interfaces
        defaultExitDevice = context.defaultExitDevice
        defaultExitLabel = context.defaultExitDescription
    }

    func applyServices(_ list: [Service], exit: DefaultExit = .unknown) {
        let exitDev: String?
        if case .interface(let dev, _) = exit {
            exitDev = dev
        } else {
            exitDev = defaultExitDevice
        }
        let snapshots = list
            .filter { $0.devicePresent && $0.enabled && $0.ipv4Enabled }
            .map { service -> LocalInterfaceSnapshot in
                let activeIP = !service.current.address.isEmpty ? service.current.address : service.config.address
                let activeMask = !service.current.mask.isEmpty ? service.current.mask : service.config.mask
                let activeRouter = !service.current.router.isEmpty ? service.current.router : service.config.router
                return LocalInterfaceSnapshot(
                    serviceName: service.name,
                    device: service.device,
                    ipv4Address: activeIP,
                    subnetMask: activeMask,
                    router: activeRouter,
                    isWiFi: service.isWiFi,
                    isWired: service.wired,
                    linkActive: service.linkActive
                )
            }
            .sorted { lhs, rhs in
                if lhs.device == exitDev, rhs.device != exitDev { return true }
                if rhs.device == exitDev, lhs.device != exitDev { return false }
                return lhs.device < rhs.device
            }
        interfaces = snapshots
        if exit != .unknown {
            defaultExitDevice = exitDev
            defaultExitLabel = exit.label
        } else if snapshots.isEmpty {
            defaultExitDevice = nil
            defaultExitLabel = "无活跃接口"
        }
    }

    func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        Task { [weak self] in
            let captured = await Task.detached(priority: .utility) {
                LocalNetworkContext.capture()
            }.value
            guard let self else { return }
            self.apply(captured)
            self.isRefreshing = false
        }
    }

    static func sampleFixture() -> DiagnosticInterfaceContext {
        DiagnosticInterfaceContext(
            interfaces: [
                LocalInterfaceSnapshot(
                    serviceName: "Wi-Fi",
                    device: "en0",
                    ipv4Address: "192.168.10.25",
                    subnetMask: "255.255.255.0",
                    router: "192.168.10.1",
                    isWiFi: true,
                    isWired: false,
                    linkActive: true
                ),
                LocalInterfaceSnapshot(
                    serviceName: "USB 千兆以太网",
                    device: "en8",
                    ipv4Address: "10.20.1.50",
                    subnetMask: "255.255.255.0",
                    router: "",
                    isWiFi: false,
                    isWired: true,
                    linkActive: true
                )
            ],
            defaultExitDevice: "en0",
            defaultExitLabel: "Wi-Fi（en0）"
        )
    }
}

enum DiagnosticExportFormat: String, CaseIterable, Identifiable {
    case markdown = "Markdown (.md)"
    case json = "JSON (.json)"
    case csv = "CSV (.csv)"

    var id: String { rawValue }

    var fileExtension: String {
        switch self {
        case .markdown: return "md"
        case .json: return "json"
        case .csv: return "csv"
        }
    }

    var contentType: UTType {
        switch self {
        case .markdown: return UTType(filenameExtension: "md") ?? .plainText
        case .json: return .json
        case .csv: return .commaSeparatedText
        }
    }
}

@MainActor
enum DiagnosticExporterUI {
    static func copyMarkdown(_ payload: DiagnosticReportPayload) -> Bool {
        let markdown = ReportExporter.toMarkdown(payload)
        let board = NSPasteboard.general
        board.prepareForNewContents(with: .currentHostOnly)
        return board.setString(markdown, forType: .string)
    }

    static func copyText(_ text: String) -> Bool {
        let board = NSPasteboard.general
        board.prepareForNewContents(with: .currentHostOnly)
        return board.setString(text, forType: .string)
    }

    static func saveReport(
        _ payload: DiagnosticReportPayload,
        format: DiagnosticExportFormat,
        defaultBaseName: String
    ) -> String? {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [format.contentType]
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = "\(defaultBaseName).\(format.fileExtension)"
        panel.title = "导出诊断报告"
        panel.prompt = "保存"

        let response = panel.runModal()
        guard response == .OK, let url = panel.url else { return nil }

        do {
            let data: Data
            switch format {
            case .markdown:
                data = Data(ReportExporter.toMarkdown(payload).utf8)
            case .json:
                data = try ReportExporter.toJSON(payload)
            case .csv:
                data = Data(ReportExporter.toCSV(payload).utf8)
            }
            try data.write(to: url, options: .atomic)
            return nil
        } catch {
            return "导出报告失败：\(error.localizedDescription)"
        }
    }
}

@MainActor
final class CopyFeedbackState: ObservableObject {
    @Published var copied = false

    func trigger() {
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            self?.copied = false
        }
    }
}

struct DiagnosticExportButtons: View {
    let baseFilename: String
    let makePayload: @MainActor () -> DiagnosticReportPayload
    var onError: (String) -> Void = { _ in }

    @StateObject private var feedback = CopyFeedbackState()

    var body: some View {
        HStack(spacing: 6) {
            Button {
                if DiagnosticExporterUI.copyMarkdown(makePayload()) {
                    feedback.trigger()
                }
            } label: {
                Label(feedback.copied ? "已复制" : "复制 MD", systemImage: feedback.copied ? "checkmark" : "doc.on.doc")
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)

            Menu {
                ForEach(DiagnosticExportFormat.allCases) { format in
                    Button("导出为 \(format.rawValue)") {
                        if let err = DiagnosticExporterUI.saveReport(
                            makePayload(),
                            format: format,
                            defaultBaseName: baseFilename
                        ) {
                            onError(err)
                        }
                    }
                }
            } label: {
                Label("导出", systemImage: "square.and.arrow.up")
                    .lineLimit(1)
            }
            .menuStyle(.borderedButton)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
        }
    }
}

struct InterfacePickerControl: View {
    @Binding var selectedInterface: String?
    @ObservedObject var interfaceContext: DiagnosticInterfaceContext
    var disabled: Bool = false

    var body: some View {
        HStack(spacing: 4) {
            Picker("出接口", selection: $selectedInterface) {
                Text(autoLabel)
                    .tag(Optional<String>.none)
                ForEach(interfaceContext.interfaces, id: \.device) { iface in
                    let ipPart = iface.ipv4Address.isEmpty ? "" : " (\(iface.ipv4Address))"
                    Text("\(iface.device) · \(iface.serviceName)\(ipPart)")
                        .tag(Optional(iface.device))
                }
                if let current = selectedInterface,
                   !interfaceContext.interfaces.contains(where: { $0.device == current }) {
                    Text("\(current)（当前指定）")
                        .tag(Optional(current))
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .frame(minWidth: 115, maxWidth: 205)
            .disabled(disabled)
            .help("绑定探测出接口（留空为系统自动选路）")

            Button {
                interfaceContext.refresh()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .disabled(interfaceContext.isRefreshing || disabled)
            .help("刷新活跃网络接口列表")
        }
    }

    private var autoLabel: String {
        if let dev = interfaceContext.defaultExitDevice {
            return "自动 (\(dev))"
        }
        return "自动出接口"
    }
}

struct DiagnosticPill: View {
    let text: String
    let tint: Color
    var showDot: Bool = false

    var body: some View {
        HStack(spacing: 4) {
            if showDot {
                Circle()
                    .fill(tint)
                    .frame(width: 6, height: 6)
            }
            Text(text)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .foregroundColor(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(
            Capsule()
                .fill(tint.opacity(0.13))
        )
        .overlay(
            Capsule()
                .strokeBorder(tint.opacity(0.32), lineWidth: 0.75)
        )
    }
}

struct CommandPreviewBar: View {
    let title: String
    let command: String

    @StateObject private var feedback = CopyFeedbackState()

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: true, vertical: false)

            Text(command)
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.primary)
                .textSelection(.enabled)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                if DiagnosticExporterUI.copyText(command) {
                    feedback.trigger()
                }
            } label: {
                Label(feedback.copied ? "已复制" : "复制命令", systemImage: feedback.copied ? "checkmark" : "doc.on.doc")
                    .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.8)
        )
    }
}

struct DiagnosticCard<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.8)
            )
    }
}

// MARK: - PingTop View

@MainActor
private final class PingTopUIState: ObservableObject {
    @Published var rawTargetsText: String = ""
    @Published var showFpingPopover: Bool = false
    @Published var fpingCIDRInput: String = ""
    @Published var showRejectedPopover: Bool = false
    @Published var localNoticeMessage: String?
}

struct PingTopView: View {
    @ObservedObject var store: PingTopStore
    @ObservedObject var interfaceContext: DiagnosticInterfaceContext
    var onSendToMTR: (String) -> Void = { _ in }
    var onSendToNmap: (String) -> Void = { _ in }
    var onSendToJoint: (String) -> Void = { _ in }

    @StateObject private var ui = PingTopUIState()

    var body: some View {
        VStack(spacing: 6) {
            summaryBar
            controlsCard
            if let notice = ui.localNoticeMessage {
                noticeBanner(notice)
            }
            targetTableCard
            gpingChartCard
            falsePositiveBanner
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Summary Strip

    private var summaryBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                summaryMetrics
            }
            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 6),
                    GridItem(.flexible(), spacing: 6),
                    GridItem(.flexible(), spacing: 6)
                ],
                spacing: 5
            ) {
                summaryMetrics
            }
        }
    }

    @ViewBuilder
    private var summaryMetrics: some View {
        summaryMetric(title: "总目标", value: "\(store.totalCount)", tint: .primary)
        summaryMetric(title: "在线", value: "\(store.aliveCount)", tint: .green)
        summaryMetric(
            title: "异常",
            value: "\(store.abnormalCount)",
            tint: store.abnormalCount > 0 ? .red : .secondary,
            hint: "包含波动/丢包、不可达及解析失败"
        )
        summaryMetric(title: "已暂停", value: "\(store.pausedCount)", tint: .secondary)
        summaryMetric(title: "总发包", value: "\(store.totalSent)", tint: .primary)
        summaryMetric(
            title: "总丢包率",
            value: String(format: "%.1f%%", store.overallLossPercent),
            tint: lossColor(store.overallLossPercent)
        )
    }

    private func summaryMetric(title: String, value: String, tint: Color, hint: String? = nil) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 2)
            Text(value)
                .font(.system(.subheadline, design: .default).weight(.semibold).monospacedDigit())
                .foregroundColor(tint)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 0.75)
        )
        .help(hint ?? title)
    }

    // MARK: - Controls Card

    private var controlsCard: some View {
        DiagnosticCard {
            VStack(spacing: 8) {
                // Row 1: Target text + Add / Import / fping sweep
                HStack(alignment: .center, spacing: 8) {
                    ZStack(alignment: .topLeading) {
                        if ui.rawTargetsText.isEmpty {
                            Text("输入目标：IP / 主机名 / CIDR（空格、逗号或换行分隔，支持最大 /22）")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundColor(.secondary.opacity(0.75))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 6)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $ui.rawTargetsText)
                            .font(.system(.caption, design: .monospaced))
                            .scrollContentBackground(.hidden)
                            .padding(.horizontal, 2)
                            .padding(.vertical, 2)
                    }
                    .frame(height: 32)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color(nsColor: .textBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Color(nsColor: .separatorColor).opacity(0.8), lineWidth: 0.8)
                    )

                    HStack(spacing: 6) {
                        Button("添加目标") {
                            commitInputTargets()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)
                        .disabled(ui.rawTargetsText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        Button("导入 hosts.txt") {
                            importHostsFile()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)

                        Button {
                            prepareFpingCIDR()
                            ui.showFpingPopover = true
                        } label: {
                            HStack(spacing: 4) {
                                if store.isScanningCIDR {
                                    ProgressView()
                                        .controlSize(.mini)
                                }
                                Text("fping -a -g 扫描在线导入")
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)
                        .popover(isPresented: $ui.showFpingPopover, arrowEdge: .bottom) {
                            fpingSweepPopover
                        }
                    }
                }

                // Row 2: Probe intervals, buffer points, interface, start/pause/stop/clear
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        parameterPickers
                        Spacer(minLength: 4)
                        lifecycleButtons
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            parameterPickers
                            Spacer(minLength: 0)
                        }
                        HStack(spacing: 6) {
                            lifecycleButtons
                            Spacer(minLength: 0)
                        }
                    }
                }

                // Row 3: Search filter, sort, status, export
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextField("搜索 Host / IP / 状态…", text: $store.searchQuery)
                            .textFieldStyle(.plain)
                            .font(.caption)
                        if !store.searchQuery.isEmpty {
                            Button {
                                store.searchQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .frame(minWidth: 120, maxWidth: 210)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color(nsColor: .textBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Color(nsColor: .separatorColor).opacity(0.7), lineWidth: 0.75)
                    )

                    HStack(spacing: 4) {
                        Picker("排序", selection: $store.sortColumn) {
                            ForEach(PingSortColumn.allCases, id: \.self) { col in
                                Text("按\(col.rawValue)").tag(col)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)

                        Button {
                            store.sortAscending.toggle()
                        } label: {
                            Image(systemName: store.sortAscending ? "arrow.up" : "arrow.down")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help(store.sortAscending ? "当前升序" : "当前降序")
                    }

                    Text(store.statusMessage)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if !store.lastRejectedInputs.isEmpty {
                        Button("忽略 \(store.lastRejectedInputs.count) 项") {
                            ui.showRejectedPopover = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: true, vertical: false)
                        .popover(isPresented: $ui.showRejectedPopover) {
                            rejectedInputsPopover
                        }
                    }

                    DiagnosticExportButtons(baseFilename: "pingtop-report") {
                        ReportExporter.payload(from: store)
                    } onError: { msg in
                        ui.localNoticeMessage = msg
                    }
                }
            }
        }
    }

    private var parameterPickers: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Text("间隔")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                Picker("间隔", selection: $store.probeInterval) {
                    ForEach(ProbeIntervalOption.allCases, id: \.rawValue) { opt in
                        Text(opt.label).tag(opt.rawValue)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
            }

            HStack(spacing: 4) {
                Text("曲线")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                Picker("曲线点数", selection: $store.bufferCapacity) {
                    ForEach(HistoryWindowOption.allCases, id: \.rawValue) { opt in
                        Text(opt.label).tag(opt.rawValue)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
            }

            InterfacePickerControl(
                selectedInterface: $store.selectedInterface,
                interfaceContext: interfaceContext,
                disabled: store.isRunning
            )
        }
    }

    private var lifecycleButtons: some View {
        HStack(spacing: 5) {
            Button(store.isRunning && store.isPausedAll ? "恢复全部" : "开始") {
                store.start()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(store.items.isEmpty || (store.isRunning && !store.isPausedAll))

            Button("暂停全部") {
                store.pauseAll()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(!store.isRunning || store.isPausedAll)

            Button("停止") {
                store.stop()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(!store.isRunning)

            Button("清零统计") {
                store.clearStats()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(store.items.isEmpty)

            if !store.items.isEmpty {
                Button("清空") {
                    store.removeAllTargets()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    private var fpingSweepPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("CIDR 在线主机发现并导入")
                .font(.headline)

            Text(ToolLocator.find("fping") != nil
                 ? "已检测到本机 fping，将执行 `fping -4 -a -q -g` 扫描在线主机。"
                 : "未检测到外部 fping，将自动使用内置无特权 ICMP 扫网。")
                .font(.caption)
                .foregroundColor(.secondary)

            TextField("网段（如 192.168.10.0/24，最大 /22）", text: $ui.fpingCIDRInput)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))

            HStack {
                if store.isScanningCIDR {
                    ProgressView()
                        .controlSize(.small)
                    Text(store.statusMessage)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                } else {
                    Text("自动沿用当前绑定的出接口：\(store.selectedInterface ?? "自动")")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
            }

            HStack {
                Spacer()
                if store.isScanningCIDR {
                    Button("停止扫描") {
                        store.cancelCIDRScan()
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button("关闭") {
                        ui.showFpingPopover = false
                    }
                    .buttonStyle(.bordered)
                    Button("开始扫描导入") {
                        store.startCIDRScan(cidr: ui.fpingCIDRInput, interface: store.selectedInterface)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(ui.fpingCIDRInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    private var rejectedInputsPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("已忽略无效输入")
                .font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(store.lastRejectedInputs.enumerated()), id: \.offset) { _, entry in
                        Text("• \(entry.line)：\(entry.reason)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .frame(maxHeight: 160)
        }
        .padding(12)
        .frame(width: 320)
    }

    private func noticeBanner(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
            Text(text)
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("关闭") {
                ui.localNoticeMessage = nil
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.orange.opacity(0.12)))
    }

    // MARK: - Target Table

    private var targetTableCard: some View {
        DiagnosticCard {
            VStack(spacing: 0) {
                tableHeader
                Divider()
                if store.filteredAndSortedItems.isEmpty {
                    VStack(spacing: 6) {
                        Text(store.items.isEmpty ? "尚未添加监控目标" : "没有匹配当前过滤条件的目标")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.secondary)
                        Text("支持输入多个 IP / 主机名 / CIDR、导入 hosts.txt 或使用 fping 扫描在线主机导入。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 96)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(store.filteredAndSortedItems) { item in
                                tableRow(for: item)
                                Divider().opacity(0.45)
                            }
                        }
                    }
                    .frame(minHeight: 74, maxHeight: 220)
                }
            }
        }
    }

    private var tableHeader: some View {
        HStack(spacing: 3) {
            Text("图")
                .font(.caption2.weight(.semibold))
                .foregroundColor(.secondary)
                .frame(width: 18, alignment: .center)
                .help("勾选加入下方 gping 多目标曲线对比")

            sortHeaderButton("Host / IP", column: .host, alignment: .leading)
                .frame(minWidth: 52, maxWidth: .infinity, alignment: .leading)

            sortHeaderButton("状态", column: .state, alignment: .center)
                .frame(width: 66, alignment: .center)

            sortHeaderButton("Loss%", column: .loss, alignment: .trailing)
                .frame(width: 44, alignment: .trailing)

            sortHeaderButton("Last", column: .last, alignment: .trailing)
                .frame(width: 38, alignment: .trailing)

            sortHeaderButton("Min", column: .min, alignment: .trailing)
                .frame(width: 36, alignment: .trailing)

            sortHeaderButton("Avg", column: .avg, alignment: .trailing)
                .frame(width: 36, alignment: .trailing)

            sortHeaderButton("Max", column: .max, alignment: .trailing)
                .frame(width: 36, alignment: .trailing)

            sortHeaderButton("StdDev", column: .stdDev, alignment: .trailing)
                .frame(width: 46, alignment: .trailing)

            Text("趋势")
                .font(.caption2.weight(.semibold))
                .foregroundColor(.secondary)
                .frame(width: 52, alignment: .center)
                .padding(.leading, 6)
                .padding(.trailing, 14)

            Text("操作")
                .font(.caption2.weight(.semibold))
                .foregroundColor(.secondary)
                .frame(width: 162, alignment: .center)
        }
        .padding(.bottom, 5)
    }

    private func sortHeaderButton(_ title: String, column: PingSortColumn, alignment: Alignment) -> some View {
        Button {
            if store.sortColumn == column {
                store.sortAscending.toggle()
            } else {
                store.sortColumn = column
                store.sortAscending = (column == .host || column == .state)
            }
        } label: {
            HStack(spacing: 2) {
                if alignment == .trailing {
                    Spacer(minLength: 0)
                }
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(store.sortColumn == column ? .accentColor : .secondary)
                    .lineLimit(1)
                if store.sortColumn == column {
                    Image(systemName: store.sortAscending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(.accentColor)
                }
                if alignment == .leading {
                    Spacer(minLength: 0)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func tableRow(for item: HostMonitorItem) -> some View {
        HStack(spacing: 3) {
            Button {
                store.toggleChartSelection(id: item.id)
            } label: {
                Image(systemName: item.selectedForChart ? "checkmark.square.fill" : "square")
                    .font(.system(size: 12))
                    .foregroundColor(item.selectedForChart ? .accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .frame(width: 18, alignment: .center)
            .help("勾选对比延迟曲线")

            VStack(alignment: .leading, spacing: 1) {
                Text(item.targetInput)
                    .font(.system(.caption, design: .monospaced).weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let failure = item.resolveFailure {
                    Text(failure)
                        .font(.caption2)
                        .foregroundColor(.red)
                        .lineLimit(1)
                } else if let ip = item.resolvedIP, ip != item.targetInput {
                    Text(ip)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(minWidth: 52, maxWidth: .infinity, alignment: .leading)

            DiagnosticPill(text: item.state.label, tint: stateColor(item.state))
                .frame(width: 66, alignment: .center)

            Text(String(format: "%.1f%%", item.stats.lossPercent))
                .font(.system(.caption, design: .monospaced).monospacedDigit())
                .foregroundColor(lossColor(item.stats.lossPercent))
                .frame(width: 44, alignment: .trailing)

            rttCell(item.stats.lastMs, width: 38)
            rttCell(item.stats.minMs, width: 36)
            rttCell(item.stats.avgMs, width: 36)
            rttCell(item.stats.maxMs, width: 36)
            rttCell(item.stats.stdDevMs, width: 46)

            PingSparklineView(samples: Array(item.stats.samples.suffix(40)))
                .frame(width: 52, height: 18)
                .clipped()
                .padding(.leading, 6)
                .padding(.trailing, 14)

            HStack(spacing: 3) {
                Button {
                    store.togglePause(id: item.id)
                } label: {
                    Image(systemName: item.isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 9.5))
                        .frame(width: 14, height: 14)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .fixedSize(horizontal: true, vertical: false)
                .help(item.isPaused ? "恢复探测" : "暂停探测")

                Button("MTR") {
                    onSendToMTR(item.targetInput)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .font(.system(size: 9.5))
                .fixedSize(horizontal: true, vertical: false)

                Button("Nmap") {
                    onSendToNmap(item.targetInput)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .font(.system(size: 9.5))
                .fixedSize(horizontal: true, vertical: false)

                Button("取证") {
                    onSendToJoint(item.targetInput)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .font(.system(size: 9.5))
                .fixedSize(horizontal: true, vertical: false)

                Button {
                    store.removeItem(id: item.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .frame(width: 14, height: 16)
                .help("移除目标")
            }
            .frame(width: 162, alignment: .trailing)
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button("在 MTR 中追踪路径") { onSendToMTR(item.targetInput) }
            Button("在 Nmap 中扫描端口") { onSendToNmap(item.targetInput) }
            Button("送去一键联合取证") { onSendToJoint(item.targetInput) }
            Divider()
            Button(item.isPaused ? "恢复此目标" : "暂停此目标") { store.togglePause(id: item.id) }
            Button("复制目标地址") { _ = DiagnosticExporterUI.copyText(item.resolvedIP ?? item.targetInput) }
            Button("移除目标", role: .destructive) { store.removeItem(id: item.id) }
        }
    }

    private func rttCell(_ value: Double?, width: CGFloat) -> some View {
        Text(value.map { String(format: "%.1f", $0) } ?? "—")
            .font(.system(.caption, design: .monospaced).monospacedDigit())
            .foregroundColor(value == nil ? .secondary : .primary)
            .frame(width: width, alignment: .trailing)
            .lineLimit(1)
    }

    // MARK: - gping Swift Charts Panel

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
        let minSeq: Int
        let maxSeq: Int
    }

    private var gpingChartCard: some View {
        let chartHosts = store.chartItems
        let plotData = buildChartData(for: chartHosts)

        return DiagnosticCard {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("gping 多目标延迟曲线")
                        .font(.subheadline.weight(.semibold))
                    Text(chartHosts.isEmpty ? "暂无对比目标" : "对比 \(chartHosts.count) 个目标（勾选框可自定义）")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    HStack(spacing: 4) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(.red)
                        Text("超时丢包")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }

                if plotData.linePoints.isEmpty && plotData.lossPoints.isEmpty {
                    VStack(spacing: 4) {
                        Text("等待 ICMP 采样数据…")
                            .font(.caption.weight(.medium))
                            .foregroundColor(.secondary)
                        Text("点击「开始」后将在此实时绘制多目标 RTT 折线并标出超时丢包点。")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 120)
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
                            .symbol(.cross)
                            .symbolSize(44)
                            .foregroundStyle(.red)
                        }
                    }
                    .chartXScale(domain: plotData.xDomain)
                    .chartYScale(domain: plotData.yDomain)
                    .chartYAxisLabel("ms")
                    .chartXAxis {
                        AxisMarks(values: .automatic(desiredCount: 6)) { value in
                            if let v = value.as(Double.self),
                               abs(v - v.rounded()) < 0.01,
                               Int(v.rounded()) >= plotData.minSeq,
                               Int(v.rounded()) <= plotData.maxSeq {
                                AxisGridLine()
                                AxisTick()
                                AxisValueLabel("\(Int(v.rounded()))")
                            }
                        }
                    }
                    .chartYAxis {
                        AxisMarks(position: .leading) { value in
                            if let y = value.as(Double.self), y >= -0.001 {
                                AxisGridLine()
                                AxisTick()
                                AxisValueLabel()
                            }
                        }
                    }
                    .chartLegend(position: .top, alignment: .leading)
                    .frame(minHeight: 82, idealHeight: 155, maxHeight: 220)
                }
            }
        }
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
            minSeq: minSeq,
            maxSeq: maxSeq
        )
    }

    // MARK: - False-Positive Banner

    private var falsePositiveBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundColor(.blue)
            Text("ICMP 无响应不等同于主机断电，建议联动「Nmap 端口」核实服务状态")
                .font(.caption)
                .foregroundColor(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let suspectTarget = preferredNmapVerifyTarget {
                Button("核验 \(suspectTarget)") {
                    onSendToNmap(suspectTarget)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(Color.blue.opacity(0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color.blue.opacity(0.25), lineWidth: 0.75)
        )
    }

    private var preferredNmapVerifyTarget: String? {
        store.items.first(where: { $0.state.isAbnormal })?.targetInput
            ?? store.chartItems.first?.targetInput
            ?? store.items.first?.targetInput
    }

    // MARK: - Actions & Helpers

    private func commitInputTargets() {
        let text = ui.rawTargetsText
        let result = store.addTargetsFromText(text)
        if result.added > 0 && result.rejected.isEmpty {
            ui.rawTargetsText = ""
        } else if !result.rejected.isEmpty {
            ui.rawTargetsText = result.rejected.map(\.line).joined(separator: "\n")
        }
    }

    private func importHostsFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.plainText, .text]
        panel.title = "选择 hosts.txt 或目标清单文件"
        panel.prompt = "导入"

        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            _ = try store.importHostsFile(url: url)
        } catch {
            ui.localNoticeMessage = "导入文件失败：\(error.localizedDescription)"
        }
    }

    private func prepareFpingCIDR() {
        if let token = ui.rawTargetsText
            .components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;")))
            .first(where: { $0.contains("/") && (try? CIDRExpander.parseCIDR($0)) != nil }) {
            ui.fpingCIDRInput = token
            return
        }
        if !ui.fpingCIDRInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return
        }
        let ifaceIP = interfaceContext.interfaces.first(where: {
            if let bound = store.selectedInterface { return $0.device == bound }
            return !($0.ipv4Address.isEmpty)
        })?.ipv4Address
        if let ifaceIP, let num = Prefix.number(ifaceIP) {
            let net24 = num & 0xFFFF_FF00
            ui.fpingCIDRInput = "\(Prefix.address(net24))/24"
        } else {
            ui.fpingCIDRInput = "192.168.1.0/24"
        }
    }

    private func stateColor(_ state: HostMonitorState) -> Color {
        switch state {
        case .alive: return .green
        case .degraded: return .orange
        case .unreachable, .resolveError: return .red
        case .pending: return .blue
        case .paused: return .secondary
        }
    }

    private func lossColor(_ loss: Double) -> Color {
        if loss >= 10.0 { return .red }
        if loss > 0.0 { return .orange }
        return .primary
    }
}

// MARK: - Inline Sparkline

private struct PingSparklineView: View {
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
                with: .color(samples.contains(where: { $0.rttMs == nil }) ? .orange : .green),
                style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round)
            )
        }
        .accessibilityLabel("延迟趋势微图")
    }
}
