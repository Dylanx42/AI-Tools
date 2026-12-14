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

@MainActor
private final class PingTopUIState: ObservableObject {
    @Published var rawTargetsText = ""
    @Published var targetEditorFocused = false
    @Published var importExpanded = false
    @Published var showCriteria = false
    @Published var detail: HostMonitorItem?
    @Published var showChecklist = false
    @Published var showHandover = false
    @Published var showSettings = false
    @Published var showTargetGroups = false
    @Published var showFpingPopover = false
    @Published var fpingCIDRInput = ""
    @Published var showRejectedPopover = false
    @Published var localNoticeMessage: String?
    @Published var chartTargetID: UUID?
    @Published var inspectedTargetID: UUID?
    @Published var sidebarHidden = false
    @Published var drawer = false
    @Published var metric = PingOverviewMetric.latest
    @Published var confirmClear = false
    @Published var confirmReset = false
}

struct PingEmptyImportLayout {
    let width: CGFloat
    var short = false

    var narrow: Bool { short || width < 700 }
    var cardWidth: CGFloat { min(720, max(0, width - (narrow ? 20 : 0))) }
    var cardInset: CGFloat { narrow ? 22 : 24 }
    var topInset: CGFloat { narrow ? 36 : 44 }
    var editorHeight: CGFloat { narrow ? 126 : 200 }
}

struct PingTopView: View {
    @ObservedObject private var theme = WorkbenchThemeSelection.shared
    @ObservedObject var store: PingTopStore
    @ObservedObject var interfaceContext: DiagnosticInterfaceContext
    var onSendToMTR: (String) -> Void = { _ in }
    var onSendToNmap: (String) -> Void = { _ in }
    var onSendToJoint: (String) -> Void = { _ in }

    @StateObject private var ui = PingTopUIState()

    var body: some View {
        GeometryReader { geometry in
            let narrow = geometry.size.width < 1040
            let iconOnly = geometry.size.width < 940
            let pinned = !narrow && !ui.sidebarHidden
            let width = geometry.size.width - (pinned ? 244 : 0)
            let inset: CGFloat = width >= 980 ? 30 : width >= 760 ? 20 : 12
            HStack(spacing: 0) {
                if pinned { sidebar(height: geometry.size.height) }
                workstation(width: width - inset * 2, height: geometry.size.height, narrow: narrow, iconOnly: iconOnly)
                    .padding(.horizontal, inset).padding(.bottom, 10)
            }
            .overlay(alignment: .leading) {
                if ui.drawer && narrow {
                    WorkbenchPalette.ink.opacity(0.12).onTapGesture { ui.drawer = false }
                    sidebar(height: geometry.size.height).background(WorkbenchPalette.canvas)
                }
            }
            .onChange(of: narrow) { _ in ui.drawer = false }
        }
        .foregroundStyle(WorkbenchPalette.ink)
        .background(WorkbenchPalette.canvas)
        .sheet(isPresented: $ui.showHandover) { PingHandoverSheet(store: store) }
        .sheet(isPresented: $ui.showChecklist) { PingChecklistSheet(store: store) }
        .sheet(isPresented: $ui.showTargetGroups) {
            VStack(alignment: .leading) {
                HStack {
                    Text("常用目标组").font(.headline)
                    Spacer()
                    Button("完成") { ui.showTargetGroups = false }.keyboardShortcut(.cancelAction)
                }.padding(.horizontal, 12)
                PingTopTargetGroupsPanel(store: store) { ui.showTargetGroups = false }
            }.padding(10).frame(width: 390)
        }
        .alert("清空全部 \(store.totalCount) 个目标？", isPresented: $ui.confirmClear) {
            Button("取消", role: .cancel) {}
            Button("清空目标列表", role: .destructive) { store.removeAllTargets() }
        } message: { Text("将停止监控并移除全部样本，已保存的目标组会保留。") }
        .alert("清零全部目标统计？", isPresented: $ui.confirmReset) {
            Button("取消", role: .cancel) {}
            Button("清零统计", role: .destructive) { store.clearStats() }
        } message: { Text("保留目标与监控状态。已有采样将清除，已标记时需重新标记起点。") }
        .environment(\.workbenchTheme, theme.current)
        .onReceive(store.$statusMessage) { message in
            if message == "就绪" || message.hasPrefix("正在") || ["已暂停全部探测。", "已恢复监控。", "已停止探测。"].contains(message) {
                ui.localNoticeMessage = nil
            } else {
                ui.localNoticeMessage = message
            }
        }
        .task(id: ui.localNoticeMessage) {
            guard ui.localNoticeMessage != nil else { return }
            do { try await Task.sleep(nanoseconds: 4_500_000_000) } catch { return }
            ui.localNoticeMessage = nil
        }
    }

    private func sidebar(height: CGFloat) -> some View {
        PingTopSidebar(store: store, manage: { ui.showTargetGroups = true }) { message in
            ui.drawer = false
            ui.localNoticeMessage = message
        }
        .frame(height: height)
    }

    private func workstation(width: CGFloat, height: CGFloat, narrow: Bool, iconOnly: Bool) -> some View {
        let short = height < 600 - WorkbenchNavigation.height
        let roomy = width >= 960 && height >= 735
        return ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 0) {
                actions(width: width, narrow: narrow, iconOnly: iconOnly)
                    .frame(height: short ? 50 : roomy ? 68 : 58)
                if ui.localNoticeMessage != nil || !store.lastRejectedInputs.isEmpty || store.isScanningCIDR {
                    notice
                }
                if store.items.isEmpty {
                    emptyImport(width: width, short: short)
                } else {
                    PingAcceptanceBar(store: store, available: width, checklist: { ui.showChecklist = true },
                                      handover: { ui.showHandover = true }, notify: { ui.localNoticeMessage = $0 }, help: $ui.showCriteria)
                    if !store.showChart {
                        PingHealth(store: store, compact: true, roomy: false)
                    }
                    listTools(width: width)
                        .frame(height: short ? 40 : 46)
                    if store.showChart {
                        PingHealth(store: store, compact: false, roomy: roomy, tight: short)
                        PingTopChartPanel(store: store, metric: $ui.metric, focusedHostID: $ui.chartTargetID,
                                          inspectedTargetID: ui.inspectedTargetID, short: short) { id in
                            ui.inspectedTargetID = id
                            proxy.scrollTo(id, anchor: .center)
                        }
                        .frame(height: plotHeight(height))
                        .padding(.bottom, 7)
                    }
                    PingTopList(store: store, selected: $ui.inspectedTargetID, transfer: { tab, target in
                        switch tab {
                        case .mtr: onSendToMTR(target)
                        case .nmap: onSendToNmap(target)
                        case .joint: onSendToJoint(target)
                        default: break
                        }
                    }, detail: $ui.detail)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func plotHeight(_ height: CGFloat) -> CGFloat {
        height < 600 - WorkbenchNavigation.height ? 156 : min(300, max(188, (height - 282) * 0.55))
    }

    private var monitorLabel: String {
        if store.isPausedAll { return "已暂停" }
        if !store.isRunning { return store.totalSent > 0 ? "已停止" : "未开始" }
        return store.pausedCount == store.totalCount ? "已暂停" : "监控中"
    }

    private func actions(width: CGFloat, narrow: Bool, iconOnly: Bool) -> some View {
        let compact = width < 1030
        let tight = width < 700
        let control = PingControlStyle(compact: compact, horizontalPadding: tight ? 6 : width < 800 ? 7 : nil)
        let running = store.isRunning && !store.isPausedAll
        return HStack(spacing: tight ? 4 : compact ? 6 : 10) {
            Button { if narrow { ui.drawer.toggle() } else { ui.sidebarHidden.toggle() } } label: {
                Image(systemName: "sidebar.left").font(.system(size: 16, weight: .medium))
                    .frame(width: 26, height: 30).foregroundStyle(WorkbenchPalette.muted).contentShape(Rectangle())
            }.buttonStyle(.plain).help("显示或收起范围侧栏").accessibilityLabel("切换范围侧栏")
            DiagnosticPageTitle(tab: .pingTop)
            HStack(spacing: 5) {
                let tint = running ? WorkbenchPalette.healthy : WorkbenchPalette.muted
                Circle().fill(tint).frame(width: 6, height: 6)
                Text(monitorLabel)
                if let date = store.baselineDate {
                    Text("· 起点 \(date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute().second()))")
                }
            }
            .font(.system(size: compact ? 11 : 12, weight: .medium)).monospacedDigit()
            .foregroundStyle(WorkbenchPalette.muted)
            .padding(.horizontal, tight ? 6 : 8).frame(height: 24)
            .background(ThemeColorRole.sidebar.swiftUI, in: Capsule()).fixedSize()
            .help("出接口 · " + (store.selectedInterface ?? "系统自动选路"))
            Spacer(minLength: 0)
            if !store.items.isEmpty {
                Button {
                    if running { store.pauseAll() } else { store.start() }
                } label: {
                    HStack(spacing: 5) {
                        if !compact { Image(systemName: running ? "pause.fill" : "play.fill").font(.system(size: 10)) }
                        Text(running ? "暂停" : store.isPausedAll ? (width < 800 ? "恢复" : "恢复监控") : "开始监控")
                    }
                    .font(.system(size: compact ? 12 : 13, weight: .semibold))
                    .padding(.horizontal, tight ? 8 : compact ? 10 : 14)
                    .frame(height: 32).foregroundStyle(ThemeColorRole.onAccent.swiftUI)
                    .background(WorkbenchPalette.accent, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain).fixedSize()
                .accessibilityLabel(running ? "暂停监控" : store.isPausedAll ? "恢复监控" : "开始监控")
                .help("监控列表内所有未单独暂停的目标，筛选仅影响显示")
                if store.isRunning {
                    Button("停止") { store.stop() }.buttonStyle(control)
                }
            }
            Button { importClipboardTargets() } label: {
                caption("粘贴目标", "doc.on.clipboard", icon: !compact)
            }
            .buttonStyle(control)
            .accessibilityLabel("粘贴目标")
            .help("追加剪贴板中的目标，保留搜索、圈选与筛选")
            Button { ui.importExpanded.toggle() } label: {
                caption(store.items.isEmpty ? "导入" : "添加 / 导入", "plus", icon: store.items.isEmpty || !compact)
            }
            .buttonStyle(control)
            .popover(isPresented: $ui.importExpanded) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("添加探测目标").font(.headline)
                    editor(height: 126)
                }.padding(16).frame(width: 460)
            }
            if !store.items.isEmpty {
                exportMenu.pingControl(compact, horizontalPadding: control.horizontalPadding)
                Button { ui.confirmReset = true } label: {
                    caption("清零统计", "arrow.counterclockwise", icon: !compact, iconOnly: iconOnly)
                }
                .buttonStyle(control)
                .disabled(store.totalSent == 0)
                .help("清零全部目标的统计")
                .accessibilityLabel("清零统计")
                Button { ui.confirmClear = true } label: {
                    caption("清空列表", "trash", icon: !compact, iconOnly: iconOnly)
                }
                .buttonStyle(control)
                .help("清空目标列表")
                .accessibilityLabel("清空目标列表")
            }
            settingsButton
        }
        .font(.system(size: compact ? 12 : 13, weight: .medium)).lineLimit(1)
    }

    private var exportMenu: some View {
        Menu {
            ForEach(DiagnosticExportFormat.allCases) { format in
                Button("导出 \(format.rawValue)…") {
                    ui.localNoticeMessage = DiagnosticExporterUI.saveReport(
                        ReportExporter.payload(from: store), format: format, defaultBaseName: "批量 Ping")
                }
            }
        } label: { menuCaption("导出") }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("按当前筛选和排序导出")
    }

    private func caption(_ text: String, _ symbol: String, icon: Bool, iconOnly: Bool = false) -> some View {
        HStack(spacing: 5) {
            if icon || iconOnly {
                Image(systemName: symbol).frame(width: iconOnly ? 16 : nil).accessibilityHidden(!iconOnly)
            }
            if !iconOnly { Text(text) }
        }
    }

    private var scopeTitle: String? {
        switch store.scopeSource {
        case nil: return nil
        case .checked: return "已勾选对比"
        case .subnet(let cidr): return cidr
        case .group(let id): return store.targetGroups.first(where: { $0.id == id })?.name ?? "目标组"
        case .checklist: return "核对清单"
        }
    }

    private func listTools(width: CGFloat) -> some View {
        let compact = width < 880
        return HStack(spacing: compact ? 7 : 10) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("目标列表").font(.system(size: compact ? 14 : 16, weight: .semibold))
                Text(String(store.filteredAndSortedItems.count)).font(.system(size: 14)).monospacedDigit()
                    .foregroundStyle(WorkbenchPalette.muted)
                Text(compact ? "· ms" : "·  延迟 / ms").foregroundStyle(WorkbenchPalette.muted)
            }.fixedSize()
            if let title = scopeTitle {
                Button { store.scopedIDs = nil } label: {
                    HStack(spacing: 4) {
                        Text(verbatim: title).lineLimit(1).truncationMode(.middle).minimumScaleFactor(0.85)
                        Image(systemName: "xmark.circle.fill")
                    }
                    .foregroundStyle(WorkbenchPalette.accent).padding(.horizontal, 7).frame(height: 25)
                    .background(WorkbenchPalette.selectionTint, in: Capsule())
                }
                .buttonStyle(.plain).frame(maxWidth: compact ? 155 : 190, alignment: .leading)
                .layoutPriority(1)
                .help("取消范围 · \(title)").accessibilityLabel("取消范围 \(title)")
            }
            Spacer(minLength: 0)
            chartButton
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass").foregroundStyle(WorkbenchPalette.muted)
                TextField("搜索 IP", text: $store.searchQuery).textFieldStyle(.plain).accessibilityLabel("搜索 IP、主机名或状态")
                if !store.searchQuery.isEmpty {
                    Button { store.searchQuery = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("清除搜索").foregroundStyle(WorkbenchPalette.muted)
                }
            }
            .frame(minWidth: 72, idealWidth: compact ? 102 : 174, maxWidth: compact ? 122 : 210)
            .pingControl(compact, fixed: false)
            sortMenu.pingControl(compact)
            Button { ui.showTargetGroups = true } label: { caption("存为组", "folder.badge.plus", icon: !compact) }
                .buttonStyle(PingControlStyle(compact: compact)).help("保存全部目标或管理常用目标组")
        }
        .font(.system(size: compact ? 12 : 13)).lineLimit(1)
    }

    private var chartButton: some View {
        Button { store.showChart.toggle() } label: {
            Label(store.showChart ? "收起图表" : "显示图表", systemImage: "chart.xyaxis.line")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(store.showChart ? ThemeColorRole.onAccent.swiftUI : WorkbenchPalette.accent)
                .padding(.horizontal, 10).frame(height: 29)
                .background(store.showChart ? WorkbenchPalette.accent : WorkbenchPalette.selectionTint,
                            in: RoundedRectangle(cornerRadius: 7))
                .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(WorkbenchPalette.accent).allowsHitTesting(false) }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).fixedSize()
        .accessibilityValue(store.showChart ? "已展开" : "已收起")
        .help("查看当前范围的实时趋势、延迟分布和逐台基线")
    }

    private var settingsButton: some View {
        Button { ui.showSettings.toggle() } label: {
            Image(systemName: "gearshape").font(.system(size: 15)).frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help("探测设置与出接口").accessibilityLabel("探测设置与出接口")
        .popover(isPresented: $ui.showSettings) {
            PingTopSettings(store: store, interfaceContext: interfaceContext)
        }
    }

    private func menuCaption(_ title: String) -> some View {
        HStack(spacing: 5) {
            Text(title)
            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).accessibilityHidden(true)
        }
        .foregroundStyle(WorkbenchPalette.ink)
    }

    private var sortMenu: some View {
        Menu {
            Picker("排序字段", selection: $store.sortColumn) {
                ForEach(PingSortColumn.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.inline)
            Divider()
            Picker("顺序", selection: $store.sortAscending) {
                Text("升序").tag(true)
                Text("降序").tag(false)
            }.pickerStyle(.inline)
        } label: { menuCaption("排序") }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("当前排序 · \(store.sortColumn.rawValue) · \(store.sortAscending ? "升序" : "降序")")
    }

    private var notice: some View {
        HStack(spacing: 8) {
            Text(ui.localNoticeMessage ?? (store.isScanningCIDR ? store.statusMessage : ""))
                .lineLimit(1).help(ui.localNoticeMessage ?? store.statusMessage)
            if !store.lastRejectedInputs.isEmpty {
                Button("未导入 \(store.lastRejectedInputs.count) 项") { ui.showRejectedPopover = true }
                    .buttonStyle(.link).popover(isPresented: $ui.showRejectedPopover) { rejectedInputsPopover }
            }
            Spacer()
            if store.isScanningCIDR {
                Button("停止发现") { store.cancelCIDRScan() }
            } else {
                Button {
                    ui.localNoticeMessage = nil
                    store.lastRejectedInputs = []
                } label: { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("关闭提示")
            }
        }
        .font(DiagnosticTypography.detail).padding(.horizontal, 10).frame(height: 28)
        .background(WorkbenchPalette.selectionTint, in: RoundedRectangle(cornerRadius: 6))
    }

    private func emptyImport(width: CGFloat, short: Bool) -> some View {
        let layout = PingEmptyImportLayout(width: width, short: short)
        return VStack(alignment: .leading, spacing: 14) {
            Text("添加探测目标").font(.system(size: 20, weight: .semibold)).accessibilityAddTraits(.isHeader)
            editor(height: layout.editorHeight)
        }
        .padding(layout.cardInset)
        .frame(width: layout.cardWidth)
        .background {
            RoundedRectangle(cornerRadius: 14).fill(WorkbenchPalette.surface)
                .shadow(color: WorkbenchPalette.ink.opacity(0.07), radius: 8, y: 3)
        }
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(WorkbenchPalette.line).allowsHitTesting(false) }
        .padding(.top, layout.topInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func editor(height: CGFloat) -> some View {
        let hasInput = !ui.rawTargetsText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return Group {
            Text("支持粘贴 IPv4、主机名、CIDR 网段（最大 /22），或直接从 Excel/表格复制多行多列自动提取。")
                .font(DiagnosticTypography.detail).foregroundStyle(WorkbenchPalette.muted)
                .fixedSize(horizontal: false, vertical: true)
            targetEditor(height: height)
            HStack(spacing: 8) {
                importOption("导入文件…", icon: "doc", action: importHostsFile)
                importOption(store.isScanningCIDR ? "发现中…" : "发现在线主机…", icon: "dot.radiowaves.left.and.right") {
                    prepareFpingCIDR()
                    ui.showFpingPopover = true
                }
                .popover(isPresented: $ui.showFpingPopover) { fpingSweepPopover }
                Spacer(minLength: 6)
                Button {
                    if hasInput { commitInputTargets() } else { importClipboardTargets() }
                } label: {
                    Label(hasInput ? "添加到列表" : "粘贴并加入", systemImage: hasInput ? "plus" : "doc.on.clipboard")
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 12).frame(height: 33)
                        .foregroundStyle(ThemeColorRole.onAccent.swiftUI)
                        .background(WorkbenchPalette.accent, in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).fixedSize()
            }
        }
    }

    private func importOption(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 10).frame(height: 31)
                .overlay { Capsule().strokeBorder(WorkbenchPalette.line).allowsHitTesting(false) }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain).fixedSize()
    }

    private func targetEditor(height: CGFloat) -> some View {
        PingTopTargetEditor(text: $ui.rawTargetsText)
            .frame(height: height)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .background(WorkbenchPalette.canvas, in: RoundedRectangle(cornerRadius: 10))
            .overlay(alignment: .topLeading) {
                if ui.rawTargetsText.isEmpty {
                    Text("10.10.0.1\ncore-sw.internal\n10.10.20.0/24")
                        .font(DiagnosticTypography.mono)
                        .foregroundStyle(WorkbenchPalette.muted)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(ui.targetEditorFocused ? WorkbenchPalette.accent : WorkbenchPalette.line,
                                  lineWidth: ui.targetEditorFocused ? 2 : 1)
                    .allowsHitTesting(false)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didUpdateNotification)) { notification in
                guard let window = notification.object as? NSWindow, window.isKeyWindow else { return }
                let editor = window.firstResponder as? NSTextView
                let focused = editor?.accessibilityLabel() == "监控目标，多行文本"
                if ui.targetEditorFocused != focused { ui.targetEditorFocused = focused }
            }
            .onDisappear {
                if ui.targetEditorFocused { ui.targetEditorFocused = false }
            }
    }

    private func importClipboardTargets() {
        if store.importClipboard() && ui.rawTargetsText.isEmpty { ui.importExpanded = false }
    }

    private var fpingSweepPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("发现在线主机")
                .font(DiagnosticTypography.section)

            Text(ToolLocator.find("fping") != nil
                 ? "使用 fping 扫描所填网段，并将响应的地址加入列表。"
                 : "使用内置 ICMP 探测所填网段，并将响应的地址加入列表。")
                .font(DiagnosticTypography.detail)
                .foregroundColor(WorkbenchPalette.muted)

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
                        .foregroundColor(WorkbenchPalette.muted)
                        .lineLimit(2)
                } else {
                    Text("出接口：\(store.selectedInterface ?? "系统自动选路")")
                        .font(DiagnosticTypography.detail)
                        .foregroundColor(WorkbenchPalette.muted)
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
                            .foregroundColor(WorkbenchPalette.muted)
                    }
                }
            }
            .frame(maxHeight: 160)
        }
        .padding(12)
        .frame(width: 320)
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
                                           disabled: store.isRunning || store.isScanningCIDR)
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

private struct PingControlStyle: ButtonStyle {
    let compact: Bool
    var horizontalPadding: CGFloat? = nil
    @Environment(\.isEnabled) private var enabled
    @Environment(\.workbenchTheme) private var theme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.pingControl(compact, horizontalPadding: horizontalPadding, theme: theme)
            .opacity(!enabled ? 0.5 : configuration.isPressed ? 0.7 : 1)
    }
}

private extension View {
    func pingControl(
        _ compact: Bool, fixed: Bool = true, horizontalPadding: CGFloat? = nil,
        theme: WorkbenchTheme = ThemePaletteState.shared.get()
    ) -> some View {
        self.fixedSize(horizontal: fixed, vertical: true)
            .padding(.horizontal, horizontalPadding ?? (compact ? 8 : 11)).frame(height: compact ? 29 : 31)
            .background(ThemeColorRole.panel.swiftUI(for: theme), in: RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(ThemeColorRole.border.swiftUI(for: theme)).allowsHitTesting(false) }
            .contentShape(Rectangle())
    }
}
