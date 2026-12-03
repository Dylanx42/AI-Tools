import AppKit

struct SwitchReport {
    let id = UUID()
    let service: Service
    let target: IPv4Configuration
    var receipt: WriteReceipt?
    var before: DefaultExit = .unknown
    var after: DefaultExit?
    var runtime: InterfaceRuntime?
    var sampledAt: Date?

    var diagnostic: String {
        let observed = sampledAt.map { DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .medium) } ?? "尚未采样"
        return """
        \(service.displayName) · \(observed)
        \(comparison)
        系统配置　\(receipt?.text ?? "正在核对")
        接口状态　\(runtime?.text ?? "等待读取")
        IPv4 默认出口　\(after.map { before.comparison(to: $0) } ?? "等待读取")
        IP 快捷设置 \(RunningBuild.version) · \(RunningBuild.path)
        """
    }

    var comparison: String { "原配置　\(service.config.summary)\n目标　　\(target.summary)" }
}

@MainActor final class SwitchMonitor {
    typealias Writer = (IPv4Configuration, Service) throws -> Bool
    typealias RuntimeReader = (Service, Bool) -> InterfaceRuntime
    private let write: Writer
    private let route: () -> DefaultExit
    private let runtime: RuntimeReader
    private let routeGate = ReadGate<DefaultExit>()
    private let runtimeGate = ReadGate<InterfaceRuntime>()
    private let duration: TimeInterval
    private let interval: TimeInterval
    private var deadline: TimeInterval = 0
    private var observation: Task<Void, Never>?
    private(set) var report: SwitchReport?
    var didUpdate: () -> Void = {}
    var busy: Bool { report != nil && report?.receipt == nil }

    init(duration: TimeInterval = 12, interval: TimeInterval = 2,
         write: @escaping Writer = { try IPv4Writer().apply($0, to: $1) },
         route: @escaping () -> DefaultExit = DefaultExit.read,
         runtime: @escaping RuntimeReader = InterfaceRuntime.read) {
        self.duration = duration
        self.interval = interval
        self.write = write
        self.route = route
        self.runtime = runtime
    }

    @discardableResult
    func start(_ target: IPv4Configuration, on service: Service, completed: @escaping (WriteReceipt) -> Void) -> Bool {
        guard !busy else { return false }
        observation?.cancel()
        observation = nil
        report = SwitchReport(service: service, target: target)
        didUpdate()
        Task {
            let before = await routeGate.read(fallback: .unknown, route)
            let receipt = await Task.detached(priority: .userInitiated) { [write] in
                WriteReceipt.attempt { try write(target, service) }
            }.value
            report?.before = before
            report?.receipt = receipt
            deadline = ProcessInfo.processInfo.systemUptime + duration
            completed(receipt)
            didUpdate()
            refresh()
        }
        return true
    }

    func refresh() {
        guard let service = report?.service, !busy, observation == nil else { return }
        observation = Task {
            while !Task.isCancelled {
                let finalSample = ProcessInfo.processInfo.systemUptime >= deadline
                async let observedRuntime = runtimeGate.read(fallback: .unknown) { [runtime] in
                    runtime(service, finalSample)
                }
                async let observedExit = routeGate.read(fallback: .unknown, route)
                let (state, exit) = await (observedRuntime, observedExit)
                guard !Task.isCancelled else { return }
                report?.runtime = state
                report?.after = exit
                report?.sampledAt = Date()
                if finalSample { observation = nil }
                didUpdate()
                if finalSample { return }
                let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
                try? await Task.sleep(nanoseconds: UInt64(min(interval, remaining) * 1_000_000_000))
            }
        }
    }
}

@MainActor final class ResultPanel: NSObject {
    let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 510, height: 320),
                                styleMask: [.titled, .closable], backing: .buffered, defer: false)
    private let comparison = NSTextField(wrappingLabelWithString: "")
    private let receipt = NSTextField(wrappingLabelWithString: "")
    private let runtime = NSTextField(wrappingLabelWithString: "")
    private let route = NSTextField(wrappingLabelWithString: "")
    private let writeIcon = NSImageView()
    private let linkIcon = NSImageView()
    private let routeIcon = NSImageView()
    private let refreshButton = NSButton()
    private let copyButton = NSButton()
    private var diagnostic = ""
    private let restoreButton = NSButton()
    var refresh: () -> Void = {}
    var restore: () -> Void = {}

    override init() {
        super.init()
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        stack.addArrangedSubview(comparison)
        comparison.preferredMaxLayoutWidth = 470
        comparison.widthAnchor.constraint(equalToConstant: 470).isActive = true
        for (field, icon) in [(receipt, writeIcon), (runtime, linkIcon), (route, routeIcon)] {
            field.isSelectable = true
            field.preferredMaxLayoutWidth = 443
            let row = NSStackView(views: [icon, field])
            row.alignment = .top
            row.spacing = 8
            icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
            icon.heightAnchor.constraint(equalToConstant: 18).isActive = true
            field.widthAnchor.constraint(equalToConstant: 443).isActive = true
            stack.addArrangedSubview(row)
        }
        refreshButton.title = "刷新状态"
        refreshButton.keyEquivalent = "\r"
        refreshButton.target = self
        refreshButton.action = #selector(refreshClicked)
        restoreButton.title = "恢复上一次 IPv4 配置…"
        restoreButton.target = self
        restoreButton.action = #selector(restoreClicked)
        copyButton.title = "复制结果"
        copyButton.target = self
        copyButton.action = #selector(copyClicked)
        for button in [refreshButton, copyButton, restoreButton] { button.bezelStyle = .rounded }
        stack.addArrangedSubview(NSStackView(views: [refreshButton, copyButton, restoreButton]))
        panel.contentView = stack
        panel.center()
    }

    func update(_ result: SwitchReport, canRestore: Bool) {
        diagnostic = result.diagnostic
        copyButton.title = "复制结果"
        panel.title = "\(result.service.device) · \(result.service.name) · 切换结果"
        if let date = result.sampledAt {
            panel.subtitle = "最近采样 " + DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .medium)
        } else { panel.subtitle = "" }
        comparison.stringValue = result.comparison
        func icon(_ image: NSImageView, _ symbol: String, _ color: NSColor) {
            image.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            image.contentTintColor = color
        }
        if let outcome = result.receipt {
            icon(writeIcon, outcome.accepted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                 outcome.accepted ? .systemGreen : .systemOrange)
        } else { icon(writeIcon, "clock", .secondaryLabelColor) }
        switch result.runtime {
        case .ready: icon(linkIcon, "checkmark.circle.fill", .systemGreen)
        case .disconnected, .noLease: icon(linkIcon, "exclamationmark.triangle.fill", .systemOrange)
        case .waitingDHCP: icon(linkIcon, "clock", .systemBlue)
        default: icon(linkIcon, "questionmark.circle", .secondaryLabelColor)
        }
        icon(routeIcon, "arrow.left.arrow.right", .secondaryLabelColor)
        receipt.stringValue = "系统配置　\(result.receipt?.text ?? "正在核对或等待系统授权…")"
        runtime.stringValue = "接口状态　\(result.runtime?.text ?? "等待读取")"
        route.stringValue = "IPv4 默认出口　\(result.after.map { result.before.comparison(to: $0) } ?? "等待读取")"
        refreshButton.isEnabled = result.receipt != nil
        restoreButton.isEnabled = result.receipt != nil && canRestore
        restoreButton.toolTip = nil
        if let size = panel.contentView?.fittingSize { panel.setContentSize(size) }
    }

    func restoreHint(_ detail: String) {
        restoreButton.isEnabled = false
        restoreButton.toolTip = detail
        receipt.stringValue += "\n\(detail)"
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }
    @objc private func copyClicked() {
        let board = NSPasteboard.general
        board.prepareForNewContents(with: .currentHostOnly)
        copyButton.title = board.setString(diagnostic, forType: .string) ? "已复制" : "复制失败，请重试"
    }
    @objc private func refreshClicked() { refresh() }
    @objc private func restoreClicked() { restore() }
}
