import AppKit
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
        switch exit {
        case .interface(let device, _): exitDev = device
        case .absent: exitDev = nil
        case .unknown: exitDev = defaultExitDevice
        }
        interfaces = list.isEmpty ? [] : LocalNetworkContext.diagnosticInterfaces(list, defaultDevice: exitDev)
        if exit != .unknown {
            defaultExitDevice = exitDev
            defaultExitLabel = exit.label
        } else if interfaces.isEmpty {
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
        Menu {
            Button("复制 Markdown") {
                if DiagnosticExporterUI.copyMarkdown(makePayload()) {
                    feedback.trigger()
                }
            }
            Divider()
            ForEach(DiagnosticExportFormat.allCases) { format in
                Button("保存为 \(format.rawValue)…") {
                    if let error = DiagnosticExporterUI.saveReport(makePayload(), format: format, defaultBaseName: baseFilename) {
                        onError(error)
                    }
                }
            }
        } label: {
            Label(feedback.copied ? "已复制" : "导出", systemImage: feedback.copied ? "checkmark" : "square.and.arrow.up")
        }
        .fixedSize()
        .controlSize(.small)
    }
}

struct InterfacePickerControl: View {
    @Binding var selectedInterface: String?
    @ObservedObject var interfaceContext: DiagnosticInterfaceContext
    var disabled: Bool = false

    var body: some View {
        HStack(spacing: 4) {
            Picker("出接口", selection: $selectedInterface) {
                Text("系统自动选路")
                    .tag(Optional<String>.none)
                ForEach(interfaceContext.interfaces, id: \.device) { iface in
                    let ipPart = iface.ipv4Address.isEmpty ? "" : " (\(iface.ipv4Address))"
                    Text("\(iface.device) · \(iface.serviceName)\(ipPart)")
                        .monospacedDigit()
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
            .help("本机默认出口：\(interfaceContext.defaultExitLabel)。自动模式按每个目标的路由选取出接口。")

            Button {
                interfaceContext.refresh()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .disabled(interfaceContext.isRefreshing || disabled)
            .accessibilityLabel("刷新出接口")
            .help("刷新活跃网络接口列表")
        }
    }

}

struct DiagnosticPill: View {
    let text: String
    let tint: Color
    var showDot: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            if showDot {
                Circle().fill(tint).frame(width: 6, height: 6).accessibilityHidden(true)
            }
            Text(text)
                .font(DiagnosticTypography.detail.weight(.medium))
                .lineLimit(1)
        }
        .foregroundStyle(WorkbenchPalette.ink)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(tint.opacity(0.10), in: Capsule())
    }
}

struct DiagnosticCard<Content: View>: View {
    var verticalPadding: CGFloat = 10
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .padding(.horizontal, 10)
            .padding(.vertical, verticalPadding)
            .diagnosisPanel()
    }
}

// MARK: - Batch Ping

private enum PingTopChartHeight: String, CaseIterable {
    case compact = "紧凑"
    case standard = "标准"
    case expanded = "展开"
}

@MainActor
private final class PingTopUIState: ObservableObject {
    @Published var rawTargetsText = ""
    @Published var importExpanded = false
    @Published var chartExpanded = false
    @Published var chartHeight = PingTopChartHeight.standard
    @Published var chartTargetID: UUID?
    @Published var detailTargetID: UUID?
    @Published var inspectedTargetID: UUID?
    @Published var showChecklist = false
    @Published var showHandover = false
    @Published var showSettings = false
    @Published var showTargetGroups = false
    @Published var showFpingPopover = false
    @Published var fpingCIDRInput = ""
    @Published var showRejectedPopover = false
    @Published var localNoticeMessage: String?
}

struct PingTopView: View {
    @ObservedObject private var theme = WorkbenchThemeSelection.shared
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ObservedObject var store: PingTopStore
    @ObservedObject var interfaceContext: DiagnosticInterfaceContext
    var onSendToMTR: (String) -> Void = { _ in }
    var onSendToNmap: (String) -> Void = { _ in }
    var onSendToJoint: (String) -> Void = { _ in }

    @StateObject private var ui = PingTopUIState()

    @StateObject private var copiedIPs = CopyFeedbackState()

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 840
            let split = geometry.size.width >= 970 && geometry.size.height >= 445
            VStack(alignment: .leading, spacing: geometry.size.height < 520 ? 5 : 9) {
                pageHeader(compact: compact)
                if store.items.isEmpty {
                    Spacer(minLength: 0)
                    emptyImport(editorHeight: geometry.size.height < 500 ? 112 : 150)
                        .frame(maxWidth: .infinity)
                    Spacer(minLength: 0)
                } else {
                    listImport(compact: compact || geometry.size.height < 530)
                    results(size: geometry.size, compact: compact, split: split)
                    if store.presentation == .list && !(ui.importExpanded && geometry.size.height < 540) {
                        chartSection(windowHeight: geometry.size.height, showTransfer: !split)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .diagnosisPage()
        .environment(\.workbenchTheme, theme.current)
        .sheet(isPresented: $ui.showHandover) { PingHandoverSheet(store: store) }
        .sheet(isPresented: $ui.showChecklist) { PingChecklistSheet(store: store) }
        .onChange(of: store.items.isEmpty) { empty in
            if !empty && !ui.rawTargetsText.isEmpty { ui.importExpanded = true }
        }
    }

    private func pageHeader(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            WorkbenchGlass.controls(enabled: glassControls) {
                HStack(spacing: 10) {
                    DiagnosticPageTitle(tab: .pingTop)
                    Picker("展示方式", selection: $store.presentation) {
                        ForEach(PingPresentation.allCases, id: \.self) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .labelsHidden().pickerStyle(.segmented)
                    .frame(width: compact ? 150 : 204)
                    .help("切换显示方式，保留目标、筛选和采样")
                    Spacer(minLength: 4)
                    PingTopTargetGroupsButton(store: store, isPresented: $ui.showTargetGroups) {
                        ui.localNoticeMessage = nil
                    }
                    Button {
                        ui.showSettings = true
                    } label: {
                        Group {
                            if compact { Image(systemName: "slider.horizontal.3").accessibilityLabel("探测设置") }
                            else { Label("探测设置", systemImage: "slider.horizontal.3") }
                        }
                            .padding(.horizontal, glassControls ? 9 : 0)
                            .frame(minHeight: glassControls ? 28 : 20)
                    }
                    .buttonStyle(.borderless)
                    .workbenchGlassControl(enabled: glassControls)
                    .fixedSize()
                    .help("探测设置")
                    .popover(isPresented: $ui.showSettings) { settings }
                    if store.isRunning && !store.isPausedAll {
                        Button("暂停全部") { store.pauseAll() }
                            .buttonStyle(.bordered)
                    } else if store.isRunning || !store.items.isEmpty {
                        Button(store.isPausedAll ? "恢复监控" : "开始监控") { store.start() }
                            .buttonStyle(DiagnosticPrimaryButtonStyle())
                            .help(store.isPausedAll ? "继续探测未单独暂停的目标" : "开始持续探测")
                    }
                    if store.isRunning {
                        Button("停止") { store.stop() }
                            .buttonStyle(.bordered)
                    }
                }
            }
            if !store.items.isEmpty {
                HStack(spacing: 10) {
                    DiagnosticPill(text: monitorLabel, tint: store.isRunning && !store.isPausedAll ? .green : WorkbenchPalette.accent, showDot: true)
                    Label(store.selectedInterface.map { "绑定 \($0)" } ?? "自动选路", systemImage: "point.3.connected.trianglepath.dotted")
                        .fixedSize()
                    if !compact {
                        Divider().frame(height: 17)
                        Text("\(store.totalCount) 个目标  ·  已采样 \(store.totalSent) 包").fixedSize()
                    }
                    Spacer(minLength: 0)
                    if let date = store.baselineDate {
                        Menu {
                            Button("重新标记起点") { store.markBaseline() }
                            Button("取消起点，按累计统计") { store.removeBaseline() }
                        } label: {
                            Label("起点 \(date.formatted(date: .omitted, time: .standard))", systemImage: "flag.fill")
                        }
                        .menuStyle(.borderlessButton).fixedSize()
                        .help("零丢包与待复核按起点后的采样判断，表格保留累计数据")
                    } else {
                        Button { store.markBaseline() } label: {
                            Label("标记起点", systemImage: "flag")
                        }.help("从现在起判断零丢包，保留之前的统计")
                    }
                    Button { ui.showChecklist = true } label: {
                        Label("核对清单", systemImage: "checklist")
                    }
                    Button { ui.showHandover = true } label: {
                        Label("交接单", systemImage: "doc.text")
                    }
                }
                .font(DiagnosticTypography.detail)
                .monospacedDigit()
                .foregroundStyle(WorkbenchPalette.muted)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .diagnosisPanel()
                .help(summary)
            }
        }
        .controlSize(.small)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var glassControls: Bool {
        WorkbenchGlass.isEnabled(theme: theme.current, reduceTransparency: reduceTransparency)
    }

    private var monitorLabel: String {
        if store.isPausedAll { return "已暂停" }
        if !store.isRunning { return store.totalSent > 0 ? "历史样本" : "未开始" }
        return store.pausedCount == store.totalCount ? "所有目标已暂停" : "监控中"
    }

    private var summary: String {
        let loss = store.totalSent > 0 ? String(format: "%.1f%%", store.overallLossPercent) : "—"
        return "正常 \(store.aliveCount)　异常 \(store.abnormalCount)　未测 \(store.unmeasuredCount)　暂停 \(store.pausedCount)　·　已发 \(store.totalSent) 包　总丢包率 \(loss)"
    }

    private var settings: some View {
        PingTopSettings(store: store, interfaceContext: interfaceContext)
    }

    private func emptyImport(editorHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("添加目标").font(DiagnosticTypography.section)
            Text("输入 IPv4、主机名或 CIDR（最大 /22），也可粘贴 Excel 多行多列。")
                .monospacedDigit()
                .foregroundStyle(WorkbenchPalette.muted)
            targetEditor(height: editorHeight)
            HStack(spacing: 10) {
                fileAndDiscoveryButtons
                Spacer(minLength: 8)
                pasteTargetsButton
                if !ui.rawTargetsText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    addTargetsButton
                }
            }
            importFeedback
        }
        .frame(maxWidth: 620)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func listImport(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                disclosure("添加目标", expanded: ui.importExpanded) { ui.importExpanded.toggle() }
                importFeedback
                Spacer(minLength: 0)
                if store.isScanningCIDR && !ui.importExpanded { discoveryButton }
                pasteTargetsButton
            }
            if ui.importExpanded {
                if compact {
                    HStack(spacing: 12) {
                        targetEditor(height: 44)
                        VStack(alignment: .trailing, spacing: 5) {
                            addTargetsButton
                            fileAndDiscoveryButtons
                        }
                    }
                } else {
                    targetEditor(height: 60)
                    HStack(spacing: 10) {
                        fileAndDiscoveryButtons
                        Spacer(minLength: 0)
                        addTargetsButton
                    }
                }
            }
        }
        .controlSize(.small)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func targetEditor(height: CGFloat) -> some View {
        PingTopTargetEditor(text: $ui.rawTargetsText)
            .frame(height: height)
            .background(WorkbenchPalette.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay(alignment: .topLeading) {
                if ui.rawTargetsText.isEmpty {
                    Text("192.0.2.1, core-sw.lab, 192.0.2.0/26")
                        .font(DiagnosticTypography.mono)
                        .lineLimit(1)
                        .foregroundStyle(WorkbenchPalette.muted)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(WorkbenchPalette.line)
                    .allowsHitTesting(false)
            }
    }

    @ViewBuilder
    private var pasteTargetsButton: some View {
        let button = Button(action: importClipboardTargets) {
            Label("粘贴并加入", systemImage: "doc.on.clipboard")
        }
        .help("将剪贴板中的目标直接加入监控列表")
        if store.items.isEmpty && ui.rawTargetsText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            button.buttonStyle(DiagnosticPrimaryButtonStyle())
        } else {
            button.buttonStyle(.bordered).fixedSize()
        }
    }

    @ViewBuilder
    private var addTargetsButton: some View {
        let button = Button("添加到列表", action: commitInputTargets)
            .disabled(ui.rawTargetsText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        if store.items.isEmpty {
            button.buttonStyle(DiagnosticPrimaryButtonStyle())
        } else {
            button.buttonStyle(.bordered).fixedSize()
        }
    }

    private var fileAndDiscoveryButtons: some View {
        HStack(spacing: 12) {
            Button("导入文件…") { importHostsFile() }
            discoveryButton
        }
        .font(DiagnosticTypography.detail)
        .buttonStyle(.link)
        .fixedSize()
    }

    private var discoveryButton: some View {
        Button(store.isScanningCIDR ? "发现中…" : "发现在线主机…") {
            prepareFpingCIDR()
            ui.showFpingPopover = true
        }
        .popover(isPresented: $ui.showFpingPopover) { fpingSweepPopover }
    }

    @ViewBuilder
    private var importFeedback: some View {
        if store.statusMessage != "就绪" || !store.lastRejectedInputs.isEmpty || ui.localNoticeMessage != nil {
            HStack(spacing: 6) {
                if let notice = ui.localNoticeMessage {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(notice).lineLimit(1).help(notice)
                    Button {
                        ui.localNoticeMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭提示")
                } else if store.statusMessage != "就绪" {
                    Text(store.statusMessage).lineLimit(1).help(store.statusMessage)
                }
                if !store.lastRejectedInputs.isEmpty {
                    Button("未导入 \(store.lastRejectedInputs.count) 项") { ui.showRejectedPopover = true }
                        .buttonStyle(.link)
                        .fixedSize()
                        .popover(isPresented: $ui.showRejectedPopover) { rejectedInputsPopover }
                }
            }
            .font(DiagnosticTypography.detail)
            .monospacedDigit()
            .foregroundStyle(WorkbenchPalette.muted)
        }
    }

    private func disclosure(_ title: String, expanded: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold)).frame(width: 10)
                    .accessibilityHidden(true)
                Text(title).font(DiagnosticTypography.section)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityValue(expanded ? "已展开" : "已折叠")
    }

    private func results(size: CGSize, compact: Bool, split: Bool) -> some View {
        let rows = store.filteredAndSortedItems
        let inspected = inspectorItem(in: rows)
        let narrowColumns = size.width - (split ? 258 : 0) < 820
        return VStack(spacing: 6) {
            filterBar(compact: compact)
            HStack(spacing: 8) {
                if store.matrixReview != .all {
                    Button { store.matrixReview = .all } label: {
                        Label(store.matrixReview.rawValue, systemImage: "xmark.circle.fill")
                    }.fixedSize().help("取消矩阵条件")
                } else if store.scopedIDs != nil {
                    Button { store.scopedIDs = nil } label: {
                        Label("取消圈选", systemImage: "xmark.circle.fill")
                    }.fixedSize().help("解除清单或图选范围，保留搜索与状态筛选")
                }
                Text(rows.count == store.totalCount ? "\(rows.count) 个" : "\(rows.count) / \(store.totalCount) 个")
                    .foregroundStyle(WorkbenchPalette.muted).monospacedDigit().fixedSize()
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(WorkbenchPalette.muted)
                    TextField("搜索 IP、主机名或状态", text: $store.searchQuery)
                        .textFieldStyle(.plain)
                    if !store.searchQuery.isEmpty {
                        Button { store.searchQuery = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).accessibilityLabel("清除搜索")
                    }
                }
                .frame(minWidth: 125)
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(WorkbenchPalette.canvas))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(WorkbenchPalette.line))
                sortMenu(compact: compact)
                DiagnosticExportButtons(baseFilename: "pingtop-report") {
                    ReportExporter.payload(from: store)
                } onError: { ui.localNoticeMessage = $0 }
                .help("按当前名单、搜索、筛选和排序导出")
                Menu {
                    Button("清零统计") { store.clearStats() }
                    Button("清空目标列表", role: .destructive) { store.removeAllTargets() }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("列表操作")
            }
            .controlSize(.small)
            HStack(alignment: .top, spacing: 12) {
                VStack(spacing: 6) {
                    if rows.isEmpty && store.presentation != .matrix {
                        noMatchingTargets
                    } else if store.presentation == .orbit {
                        PingSubnetOrbit(rows: rows, focusedID: inspected?.id, onFocus: focus, onScope: scope)
                    } else {
                        if store.presentation == .matrix {
                            PingFocusMatrix(rows: store.matrixSourceItems, focusedID: inspected?.id,
                                            onFocus: focus, review: $store.matrixReview)
                                .frame(height: min(195, max(130, (size.height - 180) * 0.34)))
                        }
                        if rows.isEmpty {
                            noMatchingTargets
                        } else if store.presentation == .list || size.height >= (ui.importExpanded ? 580 : 465) {
                            targetList(rows: rows, compact: narrowColumns, inlineDetails: split, inspectedID: inspected?.id)
                        }
                    }
                    if !split && store.presentation != .list && !(ui.importExpanded && size.height < 510), let inspected {
                        focusBar(inspected)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                if split {
                    ScrollView { targetInspector }
                        .frame(width: 246)
                        .frame(maxHeight: .infinity, alignment: .top)
                }
            }
        }
    }

    private func focus(_ id: UUID) { ui.inspectedTargetID = id }

    private func scope(_ ids: Set<UUID>) {
        store.scopedIDs = ids.isEmpty ? nil : ids
    }

    private func focusBar(_ item: HostMonitorItem) -> some View {
        HStack {
            targetIdentity(item)
            if store.matrixReview != .all && !store.matrixReview.matches(item) {
                Text("筛选外").foregroundStyle(WorkbenchPalette.muted)
            }
            DiagnosticPill(text: item.state.label, tint: stateColor(item.state), showDot: true)
            Text("最近 \(formattedRTT(item.stats.lastMs)) ms").monospacedDigit()
            Spacer()
            Button("复制 IP") { _ = DiagnosticExporterUI.copyText(item.resolvedIP ?? item.targetInput) }
            Menu("发送到") {
                Button("路径追踪") { onSendToMTR(item.targetInput) }
                Button("端口检测") { onSendToNmap(item.targetInput) }
                Button("综合诊断") { onSendToJoint(item.targetInput) }
            }.fixedSize()
        }.controlSize(.small)
    }

    private func filterBar(compact: Bool) -> some View {
        let counts = store.filterCounts
        return HStack(spacing: compact ? 2 : 6) {
            ForEach(PingResultFilter.allCases, id: \.self) { filter in
                let selected = store.resultFilter == filter
                Button {
                    store.resultFilter = filter
                } label: {
                    HStack(spacing: 4) {
                        Text(filter.rawValue)
                        Text("\(counts[filter, default: 0])").monospacedDigit()
                            .foregroundStyle(selected ? Color.white : WorkbenchPalette.muted)
                    }
                    .font(compact ? DiagnosticTypography.detail : DiagnosticTypography.body)
                    .padding(.horizontal, compact ? 6 : 10).padding(.vertical, 5)
                    .foregroundStyle(selected ? Color.white : WorkbenchPalette.ink)
                    .background(selected ? WorkbenchPalette.accent : WorkbenchPalette.surface,
                                in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help(filterHint(filter))
            }
            Spacer(minLength: 0)
            Button(action: copyOnline) {
                Label(copiedIPs.copied ? "已复制" : "复制连通 IP", systemImage: copiedIPs.copied ? "checkmark" : "doc.on.doc")
            }
            .controlSize(.small)
            .disabled(!store.filteredAndSortedItems.contains { store.matches($0, filter: .online) })
            .help("复制当前显示结果中最近一次有回包的 IPv4，按显示顺序去重")
        }
        .lineLimit(1)
    }

    private func copyOnline() {
        let ips = PingHandoverSnapshot(store: store).onlineIPs
        guard !ips.isEmpty else { ui.localNoticeMessage = "当前结果中没有连通的 IPv4"; return }
        if DiagnosticExporterUI.copyText(ips.joined(separator: "\n")) {
            ui.localNoticeMessage = nil
            copiedIPs.trigger()
        } else { ui.localNoticeMessage = "无法写入剪贴板" }
    }

    private func filterHint(_ filter: PingResultFilter) -> String {
        switch filter {
        case .all: return "当前搜索与圈选范围内的全部目标"
        case .online: return "最近一次收到回应，可能曾经丢包"
        case .clean: return "最近一次有回应，并且统计期间至少采样一次、无丢包"
        case .review: return "未满足零丢包条件，包含未测、暂停、异常或区间样本不足"
        case .abnormal: return "有丢包、ICMP 无响应、解析或探测失败"
        }
    }

    private func targetList(rows: [HostMonitorItem], compact: Bool, inlineDetails: Bool, inspectedID: UUID?) -> some View {
        DiagnosticCard(verticalPadding: 5) {
            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section {
                        ForEach(rows) { item in
                            columnLayout(for: item, compact: compact, inlineDetails: inlineDetails, inspectedID: inspectedID)
                                .padding(.vertical, 4)
                                .frame(minHeight: 32)
                                .background {
                                    if inspectedID == item.id {
                                        RoundedRectangle(cornerRadius: 6).fill(WorkbenchPalette.selectionTint)
                                    }
                                }
                                .overlay(alignment: .leading) {
                                    if item.state.isAbnormal {
                                        Capsule().fill(stateColor(item.state).opacity(0.8))
                                            .frame(width: 2).padding(.vertical, 5)
                                            .allowsHitTesting(false)
                                    }
                                }
                                .contentShape(Rectangle())
                                .contextMenu { rowMenu(item) }
                            Divider().opacity(0.54)
                        }
                    } header: {
                        columnHeader(compact: compact)
                    }
                }
            }
            .frame(maxHeight: .infinity)
        }
    }

    private func sortMenu(compact: Bool) -> some View {
        Menu {
            Picker("排序字段", selection: $store.sortColumn) {
                ForEach(PingSortColumn.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.inline)
            Divider()
            Picker("顺序", selection: $store.sortAscending) {
                Text("升序").tag(true)
                Text("降序").tag(false)
            }
            .pickerStyle(.inline)
        } label: {
            Label(compact ? "排序" : "排序 · \(store.sortColumn.rawValue)", systemImage: store.sortAscending ? "arrow.up" : "arrow.down")
        }
        .fixedSize()
        .help("当前排序：\(store.sortColumn.rawValue)，\(store.sortAscending ? "升序" : "降序")")
    }

    private func columnHeader(compact: Bool) -> some View {
        VStack(spacing: 0) {
            columnLayout(for: nil, compact: compact)
                .font(DiagnosticTypography.label)
                .foregroundStyle(WorkbenchPalette.muted)
                .padding(.vertical, 4)
            Divider()
        }
        .background(WorkbenchPalette.surface)
    }

    private var noMatchingTargets: some View {
        VStack(spacing: 6) {
            Text("没有符合条件的目标").foregroundStyle(WorkbenchPalette.muted)
            Button("显示全部目标") {
                store.resetFilters()
            }
            .buttonStyle(.link)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // Both header and rows use the same widths. The remaining space belongs to the address.
    private func columnLayout(for item: HostMonitorItem?, compact: Bool, inlineDetails: Bool = false, inspectedID: UUID? = nil) -> some View {
        HStack(spacing: compact ? 6 : 10) {
            Group {
                if let item {
                    Toggle("对照 \(item.targetInput)", isOn: Binding(
                        get: { item.selectedForChart },
                        set: { _ in store.toggleChartSelection(id: item.id) }
                    ))
                    .toggleStyle(.checkbox).labelsHidden()
                } else { Text("图").help("勾选目标以对照延迟") }
            }
            .frame(width: 20)
            Group {
                if let item {
                    if inlineDetails {
                        Button {
                            ui.inspectedTargetID = item.id
                        } label: {
                            targetIdentity(item)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("在右侧查看 \(item.targetInput)")
                        .accessibilityAddTraits(inspectedID == item.id ? .isSelected : [])
                    } else {
                        targetIdentity(item)
                    }
                } else { sortHeader("目标 / IP", column: .host) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Group {
                if let item {
                    HStack(spacing: 4) {
                        Circle().fill(stateColor(item.state)).frame(width: 6, height: 6)
                        Text(item.state.label).font(DiagnosticTypography.detail)
                    }
                    .help(item.state.probeErrorDetail ?? item.state.label)
                } else { sortHeader("状态", column: .state) }
            }
            .frame(width: 90, alignment: .leading)
            Group {
                if let item {
                    DiagnosticLossText(percent: item.stats.sent == 0 ? nil : item.stats.lossPercent)
                } else { sortHeader("丢包率", column: .loss) }
            }
            .frame(width: 59, alignment: .trailing)
            rttColumn(.last, value: item?.stats.lastMs, header: item == nil)
            if !compact { rttColumn(.min, value: item?.stats.minMs, header: item == nil) }
            rttColumn(.avg, value: item?.stats.avgMs, header: item == nil)
            if !compact {
                rttColumn(.max, value: item?.stats.maxMs, header: item == nil)
                rttColumn(.stdDev, value: item?.stats.stdDevMs, header: item == nil)
            }
            Group {
                if let item {
                    if item.stats.samples.isEmpty {
                        Text("—").foregroundStyle(WorkbenchPalette.muted)
                    } else {
                        PingSparklineView(samples: Array(item.stats.samples.suffix(40)))
                            .frame(height: 17)
                    }
                } else { Text("趋势") }
            }
            .frame(width: compact ? 48 : 76)
            Group {
                if let item {
                    Menu { rowMenu(item) } label: { Image(systemName: "ellipsis") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden)
                        .accessibilityLabel("\(item.targetInput) 的操作")
                        .popover(isPresented: Binding(
                            get: { ui.detailTargetID == item.id },
                            set: { if !$0 { ui.detailTargetID = nil } }
                        )) { sampleDetails(item) }
                } else { Color.clear.frame(height: 1) }
            }
            .frame(width: 24)
        }
        .lineLimit(1)
        .padding(.trailing, 5)
    }

    private func targetIdentity(_ item: HostMonitorItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(item.targetInput).font(DiagnosticTypography.mono)
                .lineLimit(1).truncationMode(.middle)
            if let failure = item.resolveFailure {
                Text(failure).font(DiagnosticTypography.detail).foregroundStyle(.red).lineLimit(1)
            } else if let ip = item.resolvedIP, ip != item.targetInput {
                Text(ip).font(DiagnosticTypography.monoDetail).foregroundStyle(WorkbenchPalette.muted)
            }
        }
        .help(item.resolveFailure ?? item.targetInput)
    }

    private func inspectorItem(in rows: [HostMonitorItem]) -> HostMonitorItem? {
        if store.presentation == .matrix, let id = ui.inspectedTargetID,
           let item = store.matrixSourceItems.first(where: { $0.id == id }) { return item }
        return rows.first { $0.id == ui.inspectedTargetID } ?? rows.first { $0.state.isAbnormal } ?? rows.first
    }

    private var targetInspector: some View {
        DiagnosticCard {
            VStack(alignment: .leading, spacing: 11) {
                Label("设备详情", systemImage: "sidebar.right")
                    .font(DiagnosticTypography.section)
                if let item = inspectorItem(in: store.filteredAndSortedItems) {
                    if store.matrixReview != .all && !store.matrixReview.matches(item) {
                        Text("仅查看 · 不在本次筛选内").foregroundStyle(WorkbenchPalette.muted)
                    }
                    Text(item.targetInput).font(DiagnosticTypography.mono.weight(.semibold))
                        .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    if let ip = item.resolvedIP, ip != item.targetInput {
                        Text(ip).font(DiagnosticTypography.monoDetail).foregroundStyle(WorkbenchPalette.muted)
                    }
                    DiagnosticPill(text: item.state.label, tint: stateColor(item.state), showDot: true)
                    Divider()
                    if store.baselineDate != nil {
                        if let count = store.intervalCounts(for: item), count.sent > 0 {
                            Text("起点后收到 \(count.received) / \(count.sent) 包").monospacedDigit()
                        } else { Text("起点后暂无有效样本").foregroundStyle(WorkbenchPalette.muted) }
                    }
                    Text("累计收到 \(item.stats.received) / \(item.stats.sent) 包").monospacedDigit()
                    if item.stats.sent == 0 {
                        Text(item.resolveFailure ?? item.probeFailure ?? "还没有样本")
                            .foregroundStyle(WorkbenchPalette.muted).lineLimit(2)
                    } else {
                        HStack {
                            Text("累计丢包")
                            DiagnosticLossText(percent: item.stats.lossPercent)
                        }
                        Text("最新 \(formattedRTT(item.stats.lastMs)) ms  ·  平均 \(formattedRTT(item.stats.avgMs)) ms")
                            .monospacedDigit()
                        PingSparklineView(samples: Array(item.stats.samples.suffix(40)))
                            .frame(height: 31)
                            .accessibilityLabel("最近最多 40 次的应答走势")
                    }
                    Divider()
                    Button { onSendToMTR(item.targetInput) } label: {
                        Label("发送到路径追踪", systemImage: "arrow.triangle.turn.up.right.diamond")
                    }
                    Button { onSendToNmap(item.targetInput) } label: {
                        Label("发送到端口检测", systemImage: "arrow.up.right.square")
                    }
                    Text("仅带入目标，不会自动探测。").font(DiagnosticTypography.detail)
                        .foregroundStyle(WorkbenchPalette.muted)
                } else {
                    Text("当前筛选没有目标。").font(DiagnosticTypography.detail)
                        .foregroundStyle(WorkbenchPalette.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .font(DiagnosticTypography.body)
            .padding(3)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func sortHeader(_ title: String, column: PingSortColumn) -> some View {
        let active = store.sortColumn == column
        return Button {
            store.sortByColumn(column)
        } label: {
            HStack(spacing: 3) {
                Text(title)
                if active {
                    Image(systemName: store.sortAscending ? "arrow.up" : "arrow.down")
                        .font(.system(size: 8, weight: .semibold))
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(active ? WorkbenchPalette.accent : WorkbenchPalette.muted)
        .accessibilityLabel("按\(column.rawValue)排序")
        .accessibilityValue(active ? (store.sortAscending ? "升序" : "降序") : "未选")
    }

    private func rttColumn(_ column: PingSortColumn, value: Double?, header: Bool) -> some View {
        Group {
            if header {
                sortHeader("\(column.rawValue) ms", column: column)
            } else {
                Text(formattedRTT(value))
                    .monospacedDigit()
                    .foregroundStyle(value == nil ? WorkbenchPalette.muted : WorkbenchPalette.ink)
            }
        }
        .frame(width: 60, alignment: .trailing)
    }

    private func formattedRTT(_ value: Double?) -> String {
        value.map { String(format: "%.1f", $0) } ?? "—"
    }

    @ViewBuilder
    private func rowMenu(_ item: HostMonitorItem) -> some View {
        Button("采样详情…") { ui.detailTargetID = item.id }
        Button(item.isPaused ? "恢复此目标" : "暂停此目标") { store.togglePause(id: item.id) }
            .disabled(store.isPausedAll)
        Button("复制目标地址") { _ = DiagnosticExporterUI.copyText(item.resolvedIP ?? item.targetInput) }
        Divider()
        Button("发送到\(WorkbenchTab.mtr.title)") { onSendToMTR(item.targetInput) }
        Button("发送到\(WorkbenchTab.nmap.title)") { onSendToNmap(item.targetInput) }
        Button("发送到\(WorkbenchTab.joint.title)") { onSendToJoint(item.targetInput) }
        Divider()
        Button("移除目标", role: .destructive) { store.removeItem(id: item.id) }
    }

    private func sampleDetails(_ item: HostMonitorItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(item.targetInput).font(DiagnosticTypography.mono.weight(.semibold)).textSelection(.enabled)
            if let ip = item.resolvedIP, ip != item.targetInput {
                Text(ip).font(DiagnosticTypography.monoDetail).textSelection(.enabled)
            }
            if let failure = item.resolveFailure ?? item.probeFailure { Text(failure).foregroundStyle(.red) }
            Text("已发 \(item.stats.sent) 包，已收 \(item.stats.received) 包").monospacedDigit()
            Grid(alignment: .leading, horizontalSpacing: 16) {
                ForEach([PingSortColumn.last, .min, .avg, .max, .stdDev], id: \.self) { column in
                    GridRow {
                        Text(column.rawValue)
                        let value = detailValue(column, item.stats)
                        Text(value.map { formattedRTT($0) + " ms" } ?? "—")
                            .font(DiagnosticTypography.mono)
                    }
                }
            }
        }
        .font(DiagnosticTypography.body)
        .lineLimit(nil)
        .padding(16)
    }

    private func detailValue(_ column: PingSortColumn, _ stats: RollingPingStats) -> Double? {
        switch column {
        case .last: return stats.lastMs
        case .min: return stats.minMs
        case .avg: return stats.avgMs
        case .max: return stats.maxMs
        case .stdDev: return stats.stdDevMs
        default: return nil
        }
    }

    private func chartSection(windowHeight: CGFloat, showTransfer: Bool) -> some View {
        let hosts = store.chartItems
        let hasSamples = hosts.contains { !$0.stats.samples.isEmpty }
        let showChart = hasSamples && ui.chartExpanded
        let shortWithEditor = ui.importExpanded && windowHeight < 500
        let plotHeight = shortWithEditor ? 52 : chartHeight(windowHeight: windowHeight)

        return DiagnosticCard(verticalPadding: showChart && shortWithEditor ? 6 : 10) {
            VStack(alignment: .leading, spacing: shortWithEditor ? 3 : 6) {
                HStack(spacing: 10) {
                    if hasSamples {
                        disclosure("延迟对照", expanded: ui.chartExpanded) { ui.chartExpanded.toggle() }
                        if showChart {
                            Text(store.items.contains(where: \.selectedForChart) ? "\(hosts.count) 个目标" : "前 \(hosts.count) 个目标")
                                .monospacedDigit()
                                .foregroundStyle(WorkbenchPalette.muted)
                        }
                    } else {
                        Text("延迟对照").font(DiagnosticTypography.section)
                        Text("等待首轮采样").foregroundStyle(WorkbenchPalette.muted)
                    }
                    Spacer(minLength: 4)
                    if showChart {
                        HStack(spacing: 4) {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.red)
                                .accessibilityHidden(true)
                            Text("超时").foregroundStyle(WorkbenchPalette.muted)
                        }
                        .help("横轴为探测序号，点击图例可单独查看目标。")
                        if !shortWithEditor {
                            Picker("图表高度", selection: $ui.chartHeight) {
                                ForEach(PingTopChartHeight.allCases, id: \.self) { height in
                                    Text(height.rawValue).tag(height)
                                }
                            }
                            .labelsHidden().fixedSize().controlSize(.small)
                        }
                    }
                    if showTransfer, let target = preferredNmapVerifyTarget {
                        Button("\(WorkbenchTab.nmap.title) · \(target)") { onSendToNmap(target) }
                            .buttonStyle(.link)
                            .lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: 190, alignment: .trailing)
                            .help("将 \(target) 发送到\(WorkbenchTab.nmap.title)")
                    }
                }
                .font(DiagnosticTypography.detail)
                if showChart {
                    PingTopChart(hosts: hosts, focusedHostID: $ui.chartTargetID, compact: plotHeight < 120)
                        .frame(height: plotHeight)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func chartHeight(windowHeight: CGFloat) -> CGFloat {
        let preferred: CGFloat
        switch ui.chartHeight {
        case .compact: preferred = 100
        case .standard: preferred = min(196, max(112, windowHeight * 0.24))
        case .expanded: preferred = 240
        }
        let availableFraction = ui.importExpanded ? 0.25 : 0.40
        return min(preferred, max(76, windowHeight * availableFraction))
    }

    private var fpingSweepPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("发现在线主机")
                .font(DiagnosticTypography.section)

            Text(ToolLocator.find("fping") != nil
                 ? "使用 fping 扫描所填网段，并将响应的地址加入列表。"
                 : "使用内置 ICMP 探测所填网段，并将响应的地址加入列表。")
                .font(DiagnosticTypography.detail)
                .foregroundColor(.secondary)

            TextField("网段（如 192.168.10.0/24，最大 /22）", text: $ui.fpingCIDRInput)
                .textFieldStyle(.roundedBorder)
                .font(DiagnosticTypography.mono)
                .disabled(store.isScanningCIDR)

            HStack {
                if store.isScanningCIDR {
                    ProgressView()
                        .controlSize(.small)
                    Text(store.statusMessage)
                        .font(DiagnosticTypography.detail)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                } else {
                    Text("出接口：\(store.selectedInterface ?? "系统自动选路")")
                        .font(DiagnosticTypography.detail)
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
                    Button("开始发现") {
                        store.startCIDRScan(cidr: ui.fpingCIDRInput, interface: store.selectedInterface)
                    }
                    .buttonStyle(DiagnosticPrimaryButtonStyle())
                    .disabled(ui.fpingCIDRInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    private var rejectedInputsPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("未导入的目标")
                .font(DiagnosticTypography.section)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(store.lastRejectedInputs.indices, id: \.self) { index in
                        let entry = store.lastRejectedInputs[index]
                        Text("• \(entry.line)：\(entry.reason)")
                            .font(DiagnosticTypography.detail)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .frame(maxHeight: 160)
        }
        .padding(12)
        .frame(width: 320)
    }

    private var preferredNmapVerifyTarget: String? {
        let target = store.chartItems.first { $0.id == ui.chartTargetID } ?? store.chartItems.first
        return target?.resolvedIP ?? target?.targetInput
    }

    // MARK: - Imports

    private func importClipboardTargets() {
        ui.localNoticeMessage = nil
        _ = store.importClipboard()
        if !ui.rawTargetsText.isEmpty { ui.importExpanded = true }
    }

    private func commitInputTargets() {
        ui.localNoticeMessage = nil
        let result = store.addTargetsFromText(ui.rawTargetsText)
        guard result.added > 0 else { return }
        if result.rejected.isEmpty {
            ui.rawTargetsText = ""
            ui.importExpanded = false
        } else {
            ui.rawTargetsText = result.rejected.map(\.line).joined(separator: "\n")
            ui.importExpanded = true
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
            ui.localNoticeMessage = nil
            let result = try store.importHostsFile(url: url)
            if result.added > 0 && result.rejected.isEmpty && ui.rawTargetsText.isEmpty {
                ui.importExpanded = false
            }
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
        ui.fpingCIDRInput = ""
    }

    private func stateColor(_ state: HostMonitorState) -> Color {
        switch state {
        case .alive: return .green
        case .degraded: return .orange
        case .unreachable, .resolveError, .probeError: return .red
        case .pending, .paused: return WorkbenchPalette.muted
        }
    }
}

private struct PingTopSettings: View {
    @ObservedObject var store: PingTopStore
    @ObservedObject var interfaceContext: DiagnosticInterfaceContext

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("探测设置").font(DiagnosticTypography.section)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("探测间隔")
                    Picker("探测间隔", selection: $store.probeInterval) {
                        ForEach(ProbeIntervalOption.allCases, id: \.rawValue) {
                            Text($0.label).monospacedDigit().tag($0.rawValue)
                        }
                    }
                    .labelsHidden()
                }
                GridRow {
                    Text("历史采样")
                    Picker("历史采样", selection: $store.bufferCapacity) {
                        ForEach(HistoryWindowOption.allCases, id: \.rawValue) {
                            Text($0.label).monospacedDigit().tag($0.rawValue)
                        }
                    }
                    .labelsHidden()
                }
                GridRow {
                    Text("出接口")
                    InterfacePickerControl(selectedInterface: $store.selectedInterface, interfaceContext: interfaceContext,
                                           disabled: store.hasActiveProbes)
                }
            }
            probeTimingNote
            Text("本机默认出口 \(interfaceContext.defaultExitLabel)")
                .font(DiagnosticTypography.detail)
                .foregroundStyle(WorkbenchPalette.muted)
        }
        .font(DiagnosticTypography.body)
        .padding(16)
        .frame(width: 320, alignment: .leading)
    }

    @ViewBuilder
    private var probeTimingNote: some View {
        let targetCount = store.items.lazy.filter { !$0.isPaused }.count
        let packetLimit = PingTopStore.maxPacketsPerSecond
        let minimumSeconds = Double(targetCount) / Double(packetLimit)
        if minimumSeconds > store.probeInterval {
            let duration = String(format: "%.2f", minimumSeconds)
            Text("\(targetCount) 个目标每轮发送至少约 \(duration) 秒（上限 \(packetLimit) 包/秒），超时会拉长间隔。")
                .font(DiagnosticTypography.detail)
                .monospacedDigit()
                .foregroundStyle(WorkbenchPalette.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
