import Foundation
import SwiftUI

// MARK: - Shared diagnostic controls

@MainActor
final class DiagnosisPageState: ObservableObject {
    @Published var exportError: String?
}

@MainActor
private final class DiagnosisPopoverState: ObservableObject {
    @Published var showing = false
}

extension View {
    func diagnosisPanel() -> some View {
        self.background(WorkbenchPalette.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(WorkbenchPalette.line)
                    .allowsHitTesting(false)
            }
    }

    func diagnosisPage() -> some View {
        self.padding(.horizontal, 20)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .font(DiagnosticTypography.body)
            .background(WorkbenchPalette.canvas)
            .foregroundStyle(WorkbenchPalette.ink)
            .tint(WorkbenchPalette.accent)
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
        .frame(height: 34)
        .diagnosisPanel()
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(isEnabled && focused ? WorkbenchPalette.accent : .clear, lineWidth: 1.5)
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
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
        .buttonStyle(DiagnosticPrimaryButtonStyle(neutral: running, height: 34))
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
        .buttonStyle(.borderless)
        .fixedSize()
        .popover(isPresented: $popover.showing) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("出接口")
                    InterfacePickerControl(selectedInterface: $selectedInterface,
                                           interfaceContext: interfaceContext, disabled: running)
                }
                options()
            }
            .disabled(running)
            .font(DiagnosticTypography.body)
            .padding(16)
            .frame(width: 330, alignment: .leading)
            .background(WorkbenchPalette.canvas)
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
        .buttonStyle(.borderless)
        .fixedSize()
        .popover(isPresented: $popover.showing) {
            VStack(alignment: .leading, spacing: 12) {
                DiagnosticExportButtons(baseFilename: filename, makePayload: payload) { message in
                    error = message
                    popover.showing = false
                }
                let preview = command()
                if !preview.isEmpty {
                    Divider()
                    HStack {
                        Text("复核命令").font(DiagnosticTypography.section)
                        Spacer()
                        Button(feedback.copied ? "已复制" : "复制命令") {
                            if DiagnosticExporterUI.copyText(preview) { feedback.trigger() }
                        }
                        .controlSize(.small)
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
                Image(systemName: "exclamationmark.circle").foregroundStyle(.red)
                Text(message)
                    .font(DiagnosticTypography.body)
                    .lineLimit(3)
                    .help(message)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("关闭") {
                    if exportError != nil { exportError = nil } else { storeError = nil }
                }
                .controlSize(.small)
            }
            .padding(8)
            .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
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
        .padding()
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
    @Published var clashResult: String?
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

    @StateObject private var ui = MTRPageState()
    @FocusState private var roundsFocused: Bool

    private enum Column {
        static let hop: CGFloat = 38
        static let loss: CGFloat = 62
        static let sent: CGFloat = 50
        static let latency: CGFloat = 55
        static let range: CGFloat = 126
        static let spacing: CGFloat = 8
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                DiagnosticPageTitle(tab: .mtr)
                Spacer(minLength: 4)
                settings
                Menu("发送到") {
                    if activeTargetForTransfer != nil {
                        Button(WorkbenchTab.pingTop.title) { sendHeaderTarget(to: .pingTop) }
                        Button(WorkbenchTab.nmap.title) { sendHeaderTarget(to: .nmap) }
                        Button(WorkbenchTab.joint.title) { sendHeaderTarget(to: .joint) }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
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
                    .foregroundStyle(.red)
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
            if let domain = activeTargetForTransfer, !validIP(domain) {
                GeometryReader { geometry in
                    if geometry.size.width >= 935 {
                        HStack(alignment: .top, spacing: 12) {
                            pathEvidence
                            clashEvidence(domain).frame(width: 250)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 9) {
                            clashEvidence(domain)
                            pathEvidence
                        }
                    }
                }
            } else {
                pathEvidence
            }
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
            ui.clashResult = message
            ui.checkingDomain = nil
        }
    }

    private var pathEvidence: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Label("IP 路径 · 逐跳证据", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                    .font(DiagnosticTypography.section)
                    .accessibilityAddTraits(.isHeader)
                if let target = store.sampledTargetInput, !store.hops.isEmpty || store.diagnosis != nil {
                    let stale = target != activeTargetForTransfer
                    DiagnosticPill(text: (stale ? "上次目标 " : "采集目标 ") + target,
                                   tint: stale ? .orange : WorkbenchPalette.muted)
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
        DiagnosticCard {
            VStack(alignment: .leading, spacing: 7) {
                Label("Clash 域名分流", systemImage: "arrow.triangle.branch")
                    .font(DiagnosticTypography.section)
                    .accessibilityAddTraits(.isHeader)
                Text(domain).font(DiagnosticTypography.monoDetail).lineLimit(1)
                    .truncationMode(.middle).textSelection(.enabled)
                Text("TLS 443 单独核对，不是 IP 跳点。")
                    .font(DiagnosticTypography.detail).foregroundStyle(WorkbenchPalette.muted)
                if let result = ui.clashResult {
                    Text(result).font(DiagnosticTypography.detail).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(ui.checkingDomain == nil ? "核对分流" : "取消核对") {
                    ui.clashResult = nil
                    ui.checkingDomain = ui.checkingDomain == nil ? domain : nil
                }
                .buttonStyle(DiagnosticPrimaryButtonStyle(neutral: true))
                .help("按系统路由发起 TLS 握手，读取本机 Clash Verge 的命中策略和节点。")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var statusRow: some View {
        HStack(spacing: 10) {
            if store.isRunning { ProgressView().controlSize(.small) }
            Text(phaseLabel).monospacedDigit().lineLimit(1).help(store.phaseDescription)
            if store.isRunning, store.currentRound > 0 {
                Text(store.roundLimit.map { "\(store.currentRound)/\($0) 轮" } ?? "\(store.currentRound) 轮")
                    .monospacedDigit().fixedSize().foregroundStyle(WorkbenchPalette.accent)
            }
            Spacer(minLength: 0)
            if let device = store.samplingInterface ?? store.estimatedInterface {
                Text((store.samplingInterface == nil ? "预计 " : "绑定 ") + device)
                    .font(DiagnosticTypography.monoDetail)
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
                .buttonStyle(.borderless)
                .disabled(store.isRunning)
        }
        .font(DiagnosticTypography.detail)
        .foregroundStyle(WorkbenchPalette.muted)
    }

    private var phaseLabel: String {
        switch store.phaseDescription {
        case "正在运行 mtr --json…": return "正在采集逐跳样本…"
        case "mtr --json 采样完成": return "路径采样完成"
        case let phase where phase.hasPrefix("已启用原生免密双阶段引擎"): return "待命"
        default: return store.phaseDescription.replacingOccurrences(of: "（原生免密双阶段引擎）", with: "")
        }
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
        let mode = Binding(get: { ui.roundMode(for: store.roundLimit) }, set: { ui.setRoundMode($0, store: store) })
        let text = Binding(get: { ui.roundText(for: store.roundLimit) }, set: { ui.setRoundText($0, store: store) })
        return HStack(spacing: 8) {
            Picker("探测轮次", selection: mode) {
                Text("100 轮").monospacedDigit().tag(MTRPageState.RoundMode.hundred)
                Text("持续").tag(MTRPageState.RoundMode.continuous)
                Text("自定义").tag(MTRPageState.RoundMode.custom)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 180)
            if mode.wrappedValue == .custom {
                TextField("1–1000", text: text)
                    .accessibilityLabel("自定义轮数")
                    .font(DiagnosticTypography.mono)
                    .textFieldStyle(.roundedBorder)
                    .focused($roundsFocused)
                    .frame(width: 72)
            }
        }
        .disabled(store.isRunning)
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
            let compact = geometry.size.width < 874
            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                    if let result = store.diagnosis { diagnosis(result) }
                    Section {
                        ForEach(store.hops) { hop in
                            hopRow(hop, scaleMax: scaleMax, compact: compact)
                            Divider()
                        }
                    } header: {
                        hopHeader(compact: compact)
                    }
                }
            }
        }
        .diagnosisPanel()
    }

    private func hopHeader(compact: Bool) -> some View {
        HStack(alignment: .bottom, spacing: Column.spacing) {
            Text("跳数").frame(width: Column.hop, alignment: .leading)
            Text("地址 / 主机名").frame(maxWidth: .infinity, alignment: .leading)
            Text("应答丢包").frame(width: Column.loss, alignment: .trailing)
                .help("原生采样为各跳点 ICMP Echo 应答，不等于业务转发丢包")
            Text("发送").frame(width: Column.sent, alignment: .trailing)
            VStack(spacing: 4) {
                Text("延迟（ms）").font(DiagnosticTypography.detail)
                HStack(spacing: Column.spacing) {
                    Text("发现").frame(width: Column.latency, alignment: .trailing)
                        .help("traceroute 发现时延")
                    ForEach(compact ? ["最近", "平均", "最大"] : ["最近", "平均", "最小", "最大", "抖动"], id: \.self) { name in
                        Text(name).frame(width: Column.latency, alignment: .trailing)
                    }
                }
            }
            if !compact {
                Text("延迟区间").frame(width: Column.range, alignment: .center)
                    .help("线段为最小至最大延迟，圆点为平均延迟。")
            }
        }
        .font(DiagnosticTypography.label)
        .foregroundStyle(WorkbenchPalette.muted)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(WorkbenchPalette.canvas)
    }

    private func hopRow(_ hop: MTRHopItem, scaleMax: Double, compact: Bool) -> some View {
        let suspect = store.diagnosis?.suspectHop == hop.hop
        let ip = hop.ip == "*" ? nil : hop.ip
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
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).help("关注跳点")
                }
            }
            .frame(width: Column.hop, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                if let ip {
                    Text(ip).font(DiagnosticTypography.mono.weight(.medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .textSelection(.enabled)
                    HStack(spacing: 6) {
                        DiagnosticPill(text: IPv4Scope.label(for: ip), tint: WorkbenchPalette.accent)
                            .fixedSize()
                        if store.resolvePTR, let host = hop.hostname, !host.isEmpty, host != ip {
                            Text(host)
                                .font(DiagnosticTypography.monoDetail)
                                .foregroundStyle(WorkbenchPalette.muted)
                                .truncationMode(.middle)
                                .help(host)
                        }
                    }
                } else {
                    Text("\(Text("*").font(DiagnosticTypography.mono)) 未响应")
                        .foregroundStyle(WorkbenchPalette.muted)
                        .help("此跳未返回路径探测响应。")
                }
                if compact, average != nil { bar.frame(height: 8) }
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
            if !compact { hopRTTCell(best) }
            hopRTTCell(worst)
            if !compact { hopRTTCell(jitter) }
            if !compact { bar.frame(width: Column.range, height: 16) }
        }
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(suspect ? Color.orange.opacity(0.08) : Color.clear)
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
                let barColor: Color = lossPercent >= 10 ? .red : (avg >= 50 ? .orange : .green)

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
        case .healthy: return .green
        case .rateLimitedIntermediate: return WorkbenchPalette.accent
        case .pathDegraded, .partialBlind: return .orange
        case .targetUnreachable: return .red
        }
    }
}
