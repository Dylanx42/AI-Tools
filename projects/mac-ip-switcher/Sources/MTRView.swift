import Foundation
import SwiftUI

// MARK: - Shared diagnostic controls

@MainActor
final class DiagnosisPageState: ObservableObject {
    @Published var exportError: String?
    @Published var stopped = false
}

@MainActor
private final class DiagnosisPopoverState: ObservableObject {
    @Published var showing = false
}

extension View {
    func diagnosisPanel(fill: Color = WorkbenchPalette.surface) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        return self.background(fill, in: shape)
            .overlay {
                shape.strokeBorder(WorkbenchPalette.line, lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }

    func diagnosisPage() -> some View {
        self.padding(.horizontal, 20)
            .padding(.vertical, 16)
            .frame(maxWidth: 1120, maxHeight: .infinity, alignment: .topLeading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .font(DiagnosticTypography.body)
            .background(WorkbenchPalette.canvas)
            .foregroundStyle(WorkbenchPalette.ink)
            .tint(WorkbenchPalette.accent)
    }

    func diagnosisTableHeader() -> some View {
        self.font(DiagnosticTypography.label)
            .foregroundStyle(WorkbenchPalette.muted)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(ThemeColorRole.sidebar.swiftUI, in: RoundedRectangle(cornerRadius: 7))
            .accessibilityAddTraits(.isHeader)
    }

    func diagnosisTableRow(separator: Bool) -> some View {
        self.padding(.horizontal, 12)
            .frame(height: 40)
            .overlay(alignment: .bottom) {
                if separator { DiagnosisTableRule() }
            }
    }
}

enum DiagnosisRunStatus: String {
    case idle = "未开始"
    case running = "探测中"
    case confirming = "待确认"
    case completed = "已完成"
    case stopped = "已停止"
    case cancelled = "已取消"
    case failed = "探测失败"

    var pill: some View {
        DiagnosticPill(text: rawValue, tint: tint, showDot: true)
            .fixedSize()
    }

    private var tint: Color {
        switch self {
        case .idle: WorkbenchPalette.muted
        case .running: WorkbenchPalette.accent
        case .confirming, .stopped, .cancelled: WorkbenchPalette.warning
        case .completed: WorkbenchPalette.healthy
        case .failed: WorkbenchPalette.failure
        }
    }
}

struct DiagnosisControlStyle: ButtonStyle {
    var prominent = false
    var height: CGFloat = 31
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .diagnosisControl(prominent: prominent, height: height)
            .opacity(!isEnabled ? 0.5 : configuration.isPressed ? 0.72 : 1)
    }
}

private extension View {
    func diagnosisInput(focused: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7)
        return self.frame(height: 34)
            .background(WorkbenchPalette.surface, in: shape)
            .overlay {
                shape.strokeBorder(focused ? WorkbenchPalette.accent : WorkbenchPalette.line, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
    }

    func diagnosisControl(prominent: Bool = false, height: CGFloat = 31) -> some View {
        self.font(prominent ? DiagnosticTypography.body.weight(.semibold) : DiagnosticTypography.label)
            .foregroundStyle(prominent ? ThemeColorRole.onAccent.swiftUI : WorkbenchPalette.ink)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 11)
            .frame(height: height)
            .background(prominent ? WorkbenchPalette.accent : WorkbenchPalette.surface,
                        in: RoundedRectangle(cornerRadius: 7))
            .overlay {
                if !prominent {
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(WorkbenchPalette.line)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 7))
    }
}

struct DiagnosisMenu<Options: View>: View {
    let title: String
    @ViewBuilder var options: () -> Options

    var body: some View {
        Menu(content: options) {
            HStack(spacing: 5) {
                Text(title)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .accessibilityHidden(true)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .diagnosisControl()
    }
}

private struct DiagnosisTableRule: View {
    var body: some View {
        WorkbenchPalette.line.opacity(0.65)
            .frame(height: 1)
            .padding(.horizontal, 12)
            .accessibilityHidden(true)
    }
}

struct DiagnosisField: View {
    let label: String
    let prompt: String
    @Binding var text: String
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 10) {
            Text(label)
                .foregroundStyle(WorkbenchPalette.muted)
                .fixedSize()
            TextField(prompt, text: $text)
                .accessibilityLabel(label)
                .font(DiagnosticTypography.mono)
                .textFieldStyle(.plain)
                .focused($focused)
                .frame(minWidth: 100, maxWidth: .infinity)
        }
        .padding(.horizontal, 12)
        .diagnosisInput(focused: isEnabled && focused)
        .onTapGesture { if isEnabled { focused = true } }
        .onChange(of: isEnabled) { enabled in
            if !enabled { focused = false }
        }
    }
}

struct DiagnosisAction: View {
    let title: String
    let running: Bool
    let target: String
    let start: () -> Void
    let stop: () -> Void

    var body: some View {
        Button(action: running ? stop : start) {
            Label(running ? "停止" : title, systemImage: running ? "stop.fill" : "play.fill")
        }
        .buttonStyle(DiagnosisControlStyle(prominent: !running, height: 34))
        .disabled(!running && target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

struct DiagnosisOptions<Options: View>: View {
    @Binding var selectedInterface: String?
    @ObservedObject var interfaceContext: DiagnosticInterfaceContext
    let running: Bool
    @ViewBuilder var options: () -> Options
    @StateObject private var popover = DiagnosisPopoverState()

    var body: some View {
        Button {
            popover.showing.toggle()
        } label: {
            Label {
                if let selectedInterface {
                    Text("参数 · \(Text(selectedInterface).font(DiagnosticTypography.monoDetail))")
                } else {
                    Text("参数")
                }
            } icon: {
                Image(systemName: "slider.horizontal.3")
            }
        }
        .buttonStyle(DiagnosisControlStyle())
        .popover(isPresented: $popover.showing) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("出接口")
                    InterfacePickerControl(selectedInterface: $selectedInterface,
                                           interfaceContext: interfaceContext, disabled: running)
                        .menuStyle(.borderlessButton)
                }
                options()
            }
            .disabled(running)
            .font(DiagnosticTypography.body)
            .padding(16)
            .frame(width: 330, alignment: .leading)
            .background(WorkbenchPalette.canvas)
            .tint(WorkbenchPalette.accent)
        }
    }
}

struct DiagnosisReportTools: View {
    let filename: String
    let payload: @MainActor () -> DiagnosticReportPayload
    let command: () -> String
    @Binding var error: String?
    @StateObject private var popover = DiagnosisPopoverState()
    @StateObject private var feedback = CopyFeedbackState()

    var body: some View {
        Button {
            popover.showing.toggle()
        } label: {
            Label("导出与复核", systemImage: "square.and.arrow.up")
        }
        .buttonStyle(DiagnosisControlStyle())
        .popover(isPresented: $popover.showing) {
            VStack(alignment: .leading, spacing: 12) {
                DiagnosticExportButtons(baseFilename: filename, makePayload: payload) { message in
                    error = message
                    popover.showing = false
                }
                .menuStyle(.borderlessButton)
                .diagnosisControl()
                let preview = command()
                if !preview.isEmpty {
                    WorkbenchPalette.line.frame(height: 1)
                    HStack {
                        Text("复核命令").font(DiagnosticTypography.section)
                        Spacer()
                        Button(feedback.copied ? "已复制" : "复制命令") {
                            if DiagnosticExporterUI.copyText(preview) { feedback.trigger() }
                        }
                        .buttonStyle(DiagnosisControlStyle(height: 27))
                    }
                    ScrollView {
                        Text(preview)
                            .font(DiagnosticTypography.mono)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 156)
                }
            }
            .font(DiagnosticTypography.body)
            .padding(16)
            .frame(width: 440)
            .background(WorkbenchPalette.canvas)
        }
    }
}

struct DiagnosisError: View {
    @Binding var exportError: String?
    @Binding var storeError: String?

    var body: some View {
        if let message = exportError ?? storeError {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.circle").foregroundStyle(WorkbenchPalette.failure)
                Text(message)
                    .font(DiagnosticTypography.body)
                    .lineLimit(3)
                    .help(message)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("关闭") {
                    if exportError != nil { exportError = nil } else { storeError = nil }
                }
                .buttonStyle(DiagnosisControlStyle(height: 27))
            }
            .padding(12)
            .diagnosisPanel(fill: WorkbenchPalette.failure.opacity(0.08))
        }
    }
}

struct DiagnosisPlaceholder: View {
    let icon: String
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 20))
                .foregroundStyle(WorkbenchPalette.muted)
                .accessibilityHidden(true)
            Text(title).font(DiagnosticTypography.section)
            Text(detail)
                .font(DiagnosticTypography.body)
                .foregroundStyle(WorkbenchPalette.muted)
                .multilineTextAlignment(.center)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .diagnosisPanel()
    }
}

// MARK: - Path tracing

@MainActor
final class MTRPageState: ObservableObject {
    enum RoundMode: Hashable { case hundred, continuous, custom }

    @Published var exportError: String?
    @Published var checkingDomain: String?
    @Published var clashResult: (domain: String, message: String)?
    @Published var checkingEngine = false
    @Published var engineCheckFailed = false
    @Published private var customRoundText: String?

    func roundMode(for limit: Int?) -> RoundMode {
        guard let limit else { return .continuous }
        return limit == 100 && customRoundText == nil ? .hundred : .custom
    }

    func roundText(for limit: Int?) -> String {
        customRoundText ?? String(limit ?? 100)
    }

    func setRoundMode(_ mode: RoundMode, store: MTRStore) {
        guard !store.isRunning, mode != roundMode(for: store.roundLimit) else { return }
        switch mode {
        case .hundred:
            customRoundText = nil
            store.roundLimit = 100
        case .continuous:
            customRoundText = nil
            store.roundLimit = nil
        case .custom:
            let limit = store.roundLimit ?? 100
            customRoundText = String(limit)
            store.roundLimit = limit
        }
    }

    func setRoundText(_ text: String, store: MTRStore) {
        guard !store.isRunning, roundMode(for: store.roundLimit) == .custom else { return }
        customRoundText = text
        if let limit = roundLimit(from: text), store.roundLimit != limit {
            store.roundLimit = limit
        }
    }

    func hasInvalidRounds(for limit: Int?) -> Bool {
        roundMode(for: limit) == .custom && roundLimit(from: roundText(for: limit)) == nil
    }

    func startTracing(_ store: MTRStore) {
        guard !store.isRunning, !checkingEngine, !hasInvalidRounds(for: store.roundLimit),
              !store.targetInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        store.start()
    }

    func equivalentCommand(for store: MTRStore) -> String {
        store.samplingCommand ?? (hasInvalidRounds(for: store.roundLimit) ? "" : store.equivalentCommandPreview)
    }

    private func roundLimit(from text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.allSatisfy({ (48...57).contains($0) }),
              let limit = Int(trimmed), (1...1000).contains(limit) else { return nil }
        return limit
    }
}

struct MTRView: View {
    @ObservedObject private var theme = WorkbenchThemeSelection.shared
    @ObservedObject var store: MTRStore
    @ObservedObject var interfaceContext: DiagnosticInterfaceContext
    var onTransfer: (WorkbenchTab, String, String?) -> Void = { _, _, _ in }

    @StateObject private var ui: MTRPageState
    @FocusState private var roundsFocused: Bool

    @MainActor
    init(
        store: MTRStore,
        interfaceContext: DiagnosticInterfaceContext,
        ui: MTRPageState? = nil,
        onTransfer: @escaping (WorkbenchTab, String, String?) -> Void = { _, _, _ in }
    ) {
        self.store = store
        self.interfaceContext = interfaceContext
        self.onTransfer = onTransfer
        _ui = StateObject(wrappedValue: ui ?? MTRPageState())
    }

    private enum Column {
        static let hop: CGFloat = 36
        static let loss: CGFloat = 55
        static let sent: CGFloat = 38
        static let latency: CGFloat = 51
        static let range: CGFloat = 116
        static let spacing: CGFloat = 8
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                DiagnosticPageTitle(tab: .mtr)
                runStatus.pill.help(phaseLabel)
                Spacer(minLength: 4)
                settings
                DiagnosisMenu(title: "发送到") {
                    if activeTargetForTransfer != nil {
                        Button(WorkbenchTab.pingTop.title) { sendHeaderTarget(to: .pingTop) }
                        Button(WorkbenchTab.nmap.title) { sendHeaderTarget(to: .nmap) }
                        Button(WorkbenchTab.joint.title) { sendHeaderTarget(to: .joint) }
                    }
                }
                .disabled(activeTargetForTransfer == nil)
                DiagnosisReportTools(filename: "mtr-report", payload: { ReportExporter.payload(from: store) },
                                     command: { ui.equivalentCommand(for: store) }, error: $ui.exportError)
            }
            HStack(spacing: 10) {
                DiagnosisField(label: "目标", prompt: "IPv4 或域名", text: $store.targetInput)
                    .disabled(store.isRunning)
                roundControls
                DiagnosisAction(title: "开始追踪", running: store.isRunning, target: store.targetInput,
                                start: { ui.startTracing(store) }, stop: { store.stop() })
                    .disabled(ui.checkingEngine || (!store.isRunning && invalidRounds))
            }
            .onSubmit { ui.startTracing(store) }
            .onChange(of: store.isRunning) { running in
                if running { roundsFocused = false }
            }
            if invalidRounds {
                Text("轮数须为 1～1000 的整数。")
                    .font(DiagnosticTypography.detail)
                    .foregroundStyle(WorkbenchPalette.failure)
            }
            DiagnosisError(exportError: $ui.exportError, storeError: $store.errorMessage)
            statusRow
            if let device = store.selectedInterface, !LocalNetworkContext.isTunnelDevice(device), !store.isRunning {
                Text("逐跳探测已指定 " + device + "，可能绕过隧道。要沿用系统分流，请在参数中选择自动选路。")
                    .font(DiagnosticTypography.detail).foregroundStyle(WorkbenchPalette.accent)
            }
            if let device = store.samplingInterface ?? store.estimatedInterface, LocalNetworkContext.isTunnelDevice(device) {
                Text("隧道可能隐藏中间跳。逐跳探测使用 IP，无法还原按域名分流的代理路径。")
                    .font(DiagnosticTypography.detail).foregroundStyle(WorkbenchPalette.muted)
            }
            if let domain = activeTargetForTransfer, (try? ClashRouteCheck.validateDomain(domain)) != nil {
                clashEvidence(domain)
            }
            pathEvidence
        }
        .diagnosisPage()
        .environment(\.workbenchTheme, theme.current)
        .onChange(of: store.targetInput) { _ in
            ui.checkingDomain = nil
            ui.clashResult = nil
        }
        .task(id: ui.checkingDomain) {
            guard let domain = ui.checkingDomain else { return }
            let message: String
            do { message = try await ClashRouteCheck.check(domain: domain) }
            catch { message = error.localizedDescription }
            guard !Task.isCancelled, ui.checkingDomain == domain, activeTargetForTransfer == domain else { return }
            ui.clashResult = (domain, message)
            ui.checkingDomain = nil
        }
    }

    private var pathEvidence: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Label("IP 路径 · 逐跳证据", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                    .font(DiagnosticTypography.section)
                    .accessibilityAddTraits(.isHeader)
                if let target = store.sampledTargetInput, target != activeTargetForTransfer,
                   !store.hops.isEmpty || store.diagnosis != nil {
                    DiagnosticPill(text: "上次目标 " + target, tint: WorkbenchPalette.warning)
                        .help(target)
                }
            }
            if !store.hops.isEmpty || store.diagnosis != nil {
                hopTable
            } else {
                DiagnosisPlaceholder(icon: "point.topleft.down.curvedto.point.bottomright.up",
                                     title: store.isRunning ? "正在发现路径…" : "等待追踪",
                                     detail: "查看跳点应答和延迟，不把单跳应答异常当成转发故障。")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func clashEvidence(_ domain: String) -> some View {
        MTRClashEvidenceCard(domain: domain,
                             result: ui.clashResult?.domain == domain ? ui.clashResult?.message : nil,
                             isChecking: ui.checkingDomain == domain) {
            ui.clashResult = nil
            ui.checkingDomain = ui.checkingDomain == nil ? domain : nil
        }
    }

    private var statusRow: some View {
        HStack(spacing: 10) {
            if phaseLabel != "待命", phaseLabel != runStatus.rawValue {
                Text(phaseLabel)
                    .monospacedDigit()
                    .lineLimit(1)
                    .help(store.phaseDescription)
            }
            Spacer(minLength: 0)
            if let device = store.samplingInterface ?? store.estimatedInterface {
                Text((store.samplingInterface == nil ? "预计 " : "绑定 ") + device)
                    .font(DiagnosticTypography.monoDetail)
                    .fixedSize()
                    .help("自动选路按本机源地址推断。手选网卡会将探测绑定到指定接口。")
            }
            if let ip = store.resolvedIP, ip != store.targetInput.trimmingCharacters(in: .whitespacesAndNewlines) {
                Text(ip).font(DiagnosticTypography.monoDetail).fixedSize().textSelection(.enabled)
            }
            Button("清空") {
                ui.checkingDomain = nil
                ui.clashResult = nil
                store.clear()
            }
            .buttonStyle(DiagnosisControlStyle(height: 27))
            .disabled(store.isRunning)
        }
        .font(DiagnosticTypography.detail)
        .foregroundStyle(WorkbenchPalette.muted)
    }

    private var runStatus: DiagnosisRunStatus {
        if store.isRunning { return .running }
        switch store.phaseDescription {
        case "已停止": return .stopped
        case "已取消": return .cancelled
        case "探测失败": return .failed
        default: return store.hops.isEmpty && store.diagnosis == nil ? .idle : .completed
        }
    }

    private var phaseLabel: String {
        let phase: String
        switch store.phaseDescription {
        case "正在运行 mtr --json…": phase = "正在采集逐跳样本…"
        case "mtr --json 采样完成": phase = "路径采样完成"
        case let text where text.hasPrefix("已启用原生免密双阶段引擎"): phase = "待命"
        default: phase = store.phaseDescription.replacingOccurrences(of: "（原生免密双阶段引擎）", with: "")
        }
        if store.isRunning, store.currentRound > 0 {
            let rounds = store.roundLimit.map { "\(store.currentRound)/\($0)" } ?? String(store.currentRound)
            return "\(phase) · \(rounds) 轮"
        }
        return phase
    }

    private var settings: some View {
        DiagnosisOptions(selectedInterface: $store.selectedInterface, interfaceContext: interfaceContext,
                         running: store.isRunning) {
            Toggle("反查主机名（PTR）", isOn: $store.resolvePTR)
            if store.mtrCapable {
                Picker("引擎", selection: Binding(get: { store.activeEngineMode },
                                               set: { store.selectEngineMode($0) })) {
                    Text("原生 traceroute + ICMP").tag(MTREngineMode.nativeTwoPhase)
                    Text("mtr --json").tag(MTREngineMode.mtrJSON)
                }
                .menuStyle(.borderlessButton)
            } else {
                Text("引擎为原生 traceroute + ICMP。")
                    .font(DiagnosticTypography.detail)
                    .foregroundStyle(WorkbenchPalette.muted)
                if ToolLocator.find("mtr") != nil {
                    Button(ui.checkingEngine ? "正在检查…" : "检查 mtr 可用性") {
                        guard !store.isRunning, !ui.checkingEngine else { return }
                        ui.checkingEngine = true
                        Task {
                            await store.checkMtrCapability()
                            ui.checkingEngine = false
                            ui.engineCheckFailed = !store.mtrCapable
                        }
                    }
                    .buttonStyle(DiagnosisControlStyle())
                    .disabled(ui.checkingEngine)
                    if ui.engineCheckFailed && !ui.checkingEngine {
                        Text("mtr 可用性检查未通过。")
                            .font(DiagnosticTypography.detail)
                            .foregroundStyle(WorkbenchPalette.muted)
                    }
                }
            }
        }
    }

    private var invalidRounds: Bool { ui.hasInvalidRounds(for: store.roundLimit) }

    private var roundControls: some View {
        let mode = ui.roundMode(for: store.roundLimit)
        let text = Binding(get: { ui.roundText(for: store.roundLimit) }, set: { ui.setRoundText($0, store: store) })
        return HStack(spacing: 8) {
            HStack(spacing: 2) {
                roundSegment("100 轮", mode: .hundred, selected: mode)
                roundSegment("持续", mode: .continuous, selected: mode)
                roundSegment("自定义", mode: .custom, selected: mode)
            }
            .padding(3)
            .background(WorkbenchPalette.surface, in: Capsule())
            .overlay { Capsule().strokeBorder(WorkbenchPalette.line).allowsHitTesting(false) }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("探测轮次")
            if mode == .custom {
                TextField("1–1000", text: text)
                    .accessibilityLabel("自定义轮数")
                    .font(DiagnosticTypography.mono)
                    .textFieldStyle(.plain)
                    .focused($roundsFocused)
                    .padding(.horizontal, 8)
                    .frame(width: 70)
                    .diagnosisInput(focused: roundsFocused)
            }
        }
        .disabled(store.isRunning)
    }

    private func roundSegment(
        _ title: String, mode: MTRPageState.RoundMode, selected: MTRPageState.RoundMode
    ) -> some View {
        let isSelected = mode == selected
        return Button {
            ui.setRoundMode(mode, store: store)
        } label: {
            Text(title)
                .font(DiagnosticTypography.label)
                .monospacedDigit()
                .foregroundStyle(isSelected ? WorkbenchPalette.accent : WorkbenchPalette.muted)
                .fixedSize()
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background(isSelected ? WorkbenchPalette.selectionTint : .clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func diagnosis(_ result: MTRDiagnosis) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(result.title).font(DiagnosticTypography.section).monospacedDigit()
                Spacer(minLength: 8)
                DiagnosticPill(text: result.severity.label, tint: result.severity.tint, showDot: true).fixedSize()
            }
            Text(result.detail).monospacedDigit().foregroundStyle(WorkbenchPalette.muted)
        }
        .textSelection(.enabled)
        .padding(12)
    }

    private var hopTable: some View {
        let scaleMax = max(store.hops.compactMap { hop in
            hop.sampledLossPercent == nil ? nil : hop.maxMs
        }.max() ?? 10, 5)
        return GeometryReader { geometry in
            let compact = geometry.size.width < 864
            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                    if let result = store.diagnosis { diagnosis(result) }
                    Section {
                        ForEach(store.hops) { hop in
                            hopRow(hop, scaleMax: scaleMax, compact: compact)
                        }
                    } header: {
                        hopHeader(compact: compact)
                            .background(WorkbenchPalette.surface)
                    }
                }
                .padding(12)
                .diagnosisPanel()
            }
        }
    }

    private func hopHeader(compact: Bool) -> some View {
        HStack(spacing: Column.spacing) {
            Text("跳数").frame(width: Column.hop, alignment: .leading)
            Text("地址与主机名").frame(maxWidth: .infinity, alignment: .leading)
            Text("应答丢包").frame(width: Column.loss, alignment: .trailing)
                .help("原生采样为各跳点 ICMP Echo 应答，不等于业务转发丢包")
            Text("发送").frame(width: Column.sent, alignment: .trailing)
            hopLatencyHeader("发现 ms").help("traceroute 发现时延")
            hopLatencyHeader("最近 ms")
            hopLatencyHeader("平均 ms")
            hopLatencyHeader("峰值 ms")
            if !compact {
                hopLatencyHeader("最小 ms")
                hopLatencyHeader("抖动 ms")
                Text("延迟区间").frame(width: Column.range, alignment: .center)
                    .help("线段为最小至最大延迟，圆点为平均延迟。")
            }
        }
        .diagnosisTableHeader()
    }

    private func hopLatencyHeader(_ title: String) -> some View {
        Text(title)
            .font(DiagnosticTypography.detail.weight(.medium))
            .frame(width: Column.latency, alignment: .trailing)
    }

    private func hopRow(_ hop: MTRHopItem, scaleMax: Double, compact: Bool) -> some View {
        let suspect = store.diagnosis?.suspectHop == hop.hop
        let ip = hop.ip == "*" ? nil : hop.ip
        let host = hop.hostname.flatMap { $0.isEmpty || $0 == "*" || $0 == ip ? nil : $0 }
        let loss = ip == nil ? nil : hop.sampledLossPercent
        let last = loss == nil ? nil : hop.lastMs
        let average = loss == nil ? nil : hop.avgMs
        let best = loss == nil ? nil : hop.minMs
        let worst = loss == nil ? nil : hop.maxMs
        let jitter = loss == nil ? nil : hop.stdDevMs
        let bar = MTRLatencyRangeBar(best: best, avg: average, worst: worst,
                                     lossPercent: loss, scaleMax: scaleMax)
        return HStack(spacing: Column.spacing) {
            HStack(spacing: 3) {
                Text("\(hop.hop)").monospacedDigit().fontWeight(.semibold)
                if hop.isTarget {
                    Image(systemName: "flag.fill").foregroundStyle(WorkbenchPalette.accent).help("目标终点")
                } else if suspect {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(WorkbenchPalette.warning).help("关注跳点")
                }
            }
            .frame(width: Column.hop, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                if let ip {
                    Text(ip).font(DiagnosticTypography.mono.weight(.medium))
                        .truncationMode(.middle)
                        .help(ip)
                        .textSelection(.enabled)
                    HStack(spacing: 6) {
                        DiagnosticPill(text: IPv4Scope.label(for: ip), tint: WorkbenchPalette.accent)
                            .fixedSize()
                        if store.resolvePTR, let host {
                            Text(host)
                                .font(DiagnosticTypography.monoDetail)
                                .foregroundStyle(WorkbenchPalette.muted)
                                .truncationMode(.middle)
                                .help(host)
                                .textSelection(.enabled)
                        }
                    }
                } else if let host {
                    Text(host).font(DiagnosticTypography.mono)
                        .truncationMode(.middle).help(host).textSelection(.enabled)
                } else {
                    Text("\(Text("*").font(DiagnosticTypography.mono)) 未响应")
                        .foregroundStyle(WorkbenchPalette.muted)
                        .help("此跳未返回路径探测响应。")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            DiagnosticLossText(percent: loss)
                .frame(width: Column.loss, alignment: .trailing)
            Text(loss.map { _ in String(hop.stats.sent) } ?? "—")
                .monospacedDigit()
                .foregroundStyle(loss == nil ? WorkbenchPalette.muted : WorkbenchPalette.ink)
                .frame(width: Column.sent, alignment: .trailing)
            hopRTTCell(ip == nil ? nil : hop.discoveryRTT, format: "%.2f")
            hopRTTCell(last)
            hopRTTCell(average)
            if compact {
                VStack(alignment: .trailing, spacing: 3) {
                    hopRTTCell(worst)
                    if best != nil, average != nil, worst != nil {
                        bar.frame(width: Column.latency - 5, height: 7)
                    }
                }
            } else {
                hopRTTCell(worst)
                hopRTTCell(best)
                hopRTTCell(jitter)
                bar.frame(width: Column.range, height: 16)
            }
        }
        .lineLimit(1)
        .diagnosisTableRow(separator: hop.id != store.hops.last?.id)
        .background(suspect ? WorkbenchPalette.warning.opacity(0.08) : .clear)
        .contentShape(Rectangle())
        .contextMenu {
            if let ip {
                let sendHop = hopTransferAction(for: ip)
                Button("复制跳点 IP") { _ = DiagnosticExporterUI.copyText(ip) }
                Divider()
                Button("发送到\(WorkbenchTab.pingTop.title)") { sendHop(.pingTop) }
                Button("发送到\(WorkbenchTab.nmap.title)") { sendHop(.nmap) }
                Button("发送到\(WorkbenchTab.joint.title)") { sendHop(.joint) }
            }
        }
    }

    private func hopRTTCell(_ value: Double?, format: String = "%.1f") -> some View {
        Text(value.map { String(format: format, $0) } ?? "—")
            .monospacedDigit()
            .foregroundStyle(value == nil ? WorkbenchPalette.muted : WorkbenchPalette.ink)
            .frame(width: Column.latency, alignment: .trailing)
    }

    func sendHeaderTarget(to tab: WorkbenchTab) {
        guard let target = activeTargetForTransfer else { return }
        onTransfer(tab, target, store.selectedInterface)
    }

    func hopTransferAction(for ip: String) -> (WorkbenchTab) -> Void {
        let interface = store.samplingInterface
        return { [onTransfer] tab in onTransfer(tab, ip, interface) }
    }

    private var activeTargetForTransfer: String? {
        let trimmed = store.targetInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

struct MTRClashEvidenceCard: View {
    let domain: String
    let result: String?
    let isChecking: Bool
    let onToggleCheck: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Label("Clash 域名分流", systemImage: "arrow.triangle.branch")
                    .font(DiagnosticTypography.section)
                    .fixedSize()
                    .accessibilityAddTraits(.isHeader)
                Text(domain)
                    .font(DiagnosticTypography.monoDetail)
                    .foregroundStyle(WorkbenchPalette.muted)
                    .lineLimit(1).truncationMode(.middle).help(domain).textSelection(.enabled)
                Spacer(minLength: 4)
                if !isChecking && result == nil {
                    Text("TLS 443 单独核对").font(DiagnosticTypography.detail)
                        .foregroundStyle(WorkbenchPalette.muted).fixedSize()
                }
                if isChecking { ProgressView().controlSize(.small) }
                Button(isChecking ? "取消核对" : "核对分流", action: onToggleCheck)
                    .buttonStyle(DiagnosisControlStyle())
                    .help("按系统路由发起 TLS 握手，读取本机 Clash Verge 的命中策略和节点。")
            }
            if let result {
                ViewThatFits(in: .vertical) {
                    resultText(result)
                    ScrollView { resultText(result) }
                }
                .frame(maxHeight: 94)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .diagnosisPanel()
    }

    private func resultText(_ result: String) -> some View {
        Text(verbatim: result)
            .font(DiagnosticTypography.detail)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MTRLatencyRangeBar: View {
    let best: Double?
    let avg: Double?
    let worst: Double?
    let lossPercent: Double?
    let scaleMax: Double

    var body: some View {
        if let best, let avg, let worst, let lossPercent {
            GeometryReader { geo in
                let width = max(geo.size.width, 10)
                let safeScale = max(scaleMax, 1.0)
                let startRatio = min(max(best / safeScale, 0), 1)
                let endRatio = min(max(worst / safeScale, startRatio), 1)
                let avgRatio = min(max(avg / safeScale, startRatio), endRatio)
                let xStart = min(CGFloat(startRatio) * width, width - 4)
                let barWidth = max(4, CGFloat(endRatio) * width - xStart)
                let xAvg = min(max(CGFloat(avgRatio) * width, 3), width - 3)
                let barColor = lossPercent >= 10 ? WorkbenchPalette.failure :
                    (avg >= 50 ? WorkbenchPalette.warning : WorkbenchPalette.healthy)

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(WorkbenchPalette.line)
                        .frame(height: 4)
                    Capsule()
                        .fill(barColor.opacity(0.75))
                        .frame(width: min(barWidth, width - xStart), height: 4)
                        .offset(x: xStart)
                    Circle()
                        .fill(WorkbenchPalette.ink)
                        .frame(width: 6, height: 6)
                        .overlay(Circle().strokeBorder(WorkbenchPalette.surface, lineWidth: 1))
                        .offset(x: xAvg - 3)
                }
                .frame(maxHeight: .infinity)
            }
            .help(String(format: "最小 %.2f ms · 平均 %.2f ms · 最大 %.2f ms", best, avg, worst))
        } else {
            Text("—").foregroundStyle(WorkbenchPalette.muted).help("暂无有效延迟样本")
        }
    }
}

extension MTRDiagnosis.Severity {
    var tint: Color {
        switch self {
        case .healthy: return WorkbenchPalette.healthy
        case .rateLimitedIntermediate: return WorkbenchPalette.accent
        case .pathDegraded, .partialBlind: return WorkbenchPalette.warning
        case .targetUnreachable: return WorkbenchPalette.failure
        }
    }
}
