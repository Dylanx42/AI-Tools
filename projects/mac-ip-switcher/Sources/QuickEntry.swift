import AppKit
import Combine

@MainActor final class QuickEntry: NSViewController {
    private let width: CGFloat = 376
    private let inset: CGFloat = 16
    private let stack = NSStackView()
    private let exit = label("尚未采样")
    private let tunnelRows = NSStackView()
    private let noTunnel = label("尚未采样", color: WorkbenchPalette.secondary)
    private let wireTitle = label("有线网卡", color: WorkbenchPalette.secondary)
    private let wireName = label("未选择", color: WorkbenchPalette.secondary)
    private let wireIP = NSButton()
    private let noWireIP = label("暂无 IPv4", color: WorkbenchPalette.secondary)
    private let configuredWireIP = NSButton()
    private let wirePreset = label("")
    private let wifiIP = NSButton()
    private let wifiTitle = label("无线 IPv4", color: WorkbenchPalette.secondary)
    private var wifiRow: NSStackView!
    private var wireRuntimeRow: NSStackView!
    private var wireConfiguredRow: NSStackView!
    private var wirePresetRow: NSStackView!
    private let pingStatus = label("", color: WorkbenchPalette.secondary)
    private let pingTotal = label("")
    private let pingOnline = NSButton()
    private let pingAbnormal = NSButton()
    private let pingRemaining = label("", color: WorkbenchPalette.secondary)
    private let activityRows = NSStackView()
    private let recent = NSStackView()
    private let restoreButton = NSButton()
    private let openButton = WorkbenchPrimaryButton()
    private var pingCard: NSView!
    private var presetButtons: [NSButton] = []
    private var activityButtons: [WorkbenchTab: NSButton] = [:]
    private var tunnelButtons: [String: NSButton] = [:]
    private var tunnels: [Tunnel] = []
    private var configuration: Configuration?
    private let aliasStore: InterfaceAliasStore
    private var aliasChanges: AnyCancellable?
    private var shownService: Service?
    private var shownWiFi: Service?
    private var refreshSubscription: AnyCancellable?
    var refreshNetwork: () -> Void = {}
    private var pingSummary: PingSummary?
    private var activeStatuses: [WorkbenchTab: String] = [:]

    var shortcuts: [NSButton] { presetButtons.filter { !$0.isHidden } }
    var choose: (Preset) -> Void = { _ in }
    var open: () -> Void = {}
    var openTab: (Int) -> Void = { _ in }
    var openPingResults: (PingResultFilter) -> Void = { _ in }
    var pasteTargets: () -> Void = {}
    var restore: () -> Void = {}
    var settings: () -> Void = {}
    var copyIPv4: (String) -> Void = { address in
        let board = NSPasteboard.general
        board.prepareForNewContents(with: .currentHostOnly)
        board.setString(address, forType: .string)
    }

    private struct Configuration: Equatable {
        let serviceKey: String?
        let isWiFi: Bool
        let independentWiFiDevice: String?
        let independentWiFiAddress: String?
        let runningIP: String?
        let configuredIP: String?
        let runtimeText: String?
        let presetName: String?
        let presets: [Preset]
        let unread: Bool
        let canRestore: Bool
    }

    init(aliasStore: InterfaceAliasStore? = nil) {
        self.aliasStore = aliasStore ?? .shared
        super.init(nibName: nil, bundle: nil)
        aliasChanges = self.aliasStore.changes.sink { [weak self] id in
            guard let self, id == self.shownService?.id || id == self.shownWiFi?.id else { return }
            self.updateInterfaceNames()
        }
    }

    required init?(coder: NSCoder) { nil }

    private struct Tunnel: Equatable {
        let device: String
        let address: String

        init?(_ snapshot: LocalInterfaceSnapshot) {
            guard snapshot.linkActive == true, !snapshot.isWired, !snapshot.isWiFi,
                  snapshot.ipv4Address != "0.0.0.0", validIP(snapshot.ipv4Address) else { return nil }
            guard snapshot.serviceName == "隧道" || LocalNetworkContext.isTunnelDevice(snapshot.device) else { return nil }
            device = snapshot.device
            address = snapshot.ipv4Address
        }
    }

    private struct PingSummary: Equatable {
        let total: Int
        var online = 0
        var abnormal = 0
        var pending = 0
        var paused = 0
        let status: String
        let isMonitoring: Bool

        @MainActor init(_ store: PingTopStore) {
            total = store.totalCount
            for item in store.items {
                if store.matches(item, filter: .online) { online += 1 }
                if store.matches(item, filter: .abnormal) { abnormal += 1 }
                switch item.state {
                case .pending: pending += 1
                case .paused: paused += 1
                default: break
                }
            }

            isMonitoring = store.isRunning && !store.isPausedAll
            if store.isPausedAll { status = "已暂停" }
            else if isMonitoring { status = "监控中" }
            else if store.isScanningCIDR { status = "发现主机中" }
            else { status = "" }
        }
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        refreshSubscription = Timer.publish(every: 4, on: .main, in: .common)
            .autoconnect().sink { [weak self] _ in self?.refreshNetwork() }
    }

    override func viewDidDisappear() {
        refreshSubscription = nil
        super.viewDidDisappear()
    }

    override func loadView() {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.edgeInsets = NSEdgeInsets(top: 12, left: inset, bottom: 12, right: inset)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view = WorkbenchSurface(fill: WorkbenchPalette.paper)
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stack.widthAnchor.constraint(equalToConstant: width)
        ])

        let heading = Self.label("网络工作台", weight: .semibold)
        heading.font = .systemFont(ofSize: 14, weight: .semibold)
        let gear = NSButton(title: "", target: self, action: #selector(settingsClicked))
        gear.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "设置")
        gear.isBordered = false
        gear.contentTintColor = WorkbenchPalette.secondary
        gear.toolTip = "设置主题、应用图标和全局快捷键"
        gear.setAccessibilityLabel("设置")
        gear.widthAnchor.constraint(equalToConstant: 28).isActive = true
        addRow(NSStackView(views: [heading, NSView(), gear]))

        tunnelRows.orientation = .vertical
        tunnelRows.alignment = .trailing
        tunnelRows.spacing = 2
        tunnelRows.addArrangedSubview(noTunnel)
        let tunnelRow = networkRow("IPv4 隧道", value: tunnelRows)
        tunnelRow.alignment = .top
        for label in [wireName, wirePreset] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        configureCopyButton(wireIP)
        configureCopyButton(configuredWireIP)
        configureCopyButton(wifiIP)
        wifiRow = networkRow("无线 IPv4", value: wifiIP, label: wifiTitle)
        wifiTitle.lineBreakMode = .byTruncatingTail
        wifiTitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        wifiRow.isHidden = true
        wireRuntimeRow = networkRow("运行地址", value: NSStackView(views: [wireIP, noWireIP]))
        wireConfiguredRow = networkRow("已配置 IPv4 · 未生效", value: configuredWireIP)
        wirePresetRow = networkRow("匹配预设", value: wirePreset)
        addRow(card([
            networkRow("默认出口", value: exit),
            tunnelRow,
            wifiRow,
            networkRow("有线网卡", value: wireName, label: wireTitle),
            wireRuntimeRow,
            wireConfiguredRow,
            wirePresetRow
        ], spacing: 5))
        for row in [wireRuntimeRow, wireConfiguredRow, wirePresetRow] { row?.isHidden = true }

        configurePingCount(pingOnline, action: #selector(onlineClicked), toolTip: "最近一次有回包，可能同时有历史丢包。点击查看连通目标")
        configurePingCount(pingAbnormal, action: #selector(abnormalClicked), toolTip: "打开批量 Ping 并只看异常")
        let counts = NSStackView(views: [pingTotal, pingOnline, pingAbnormal])
        counts.distribution = .equalSpacing
        counts.spacing = 4
        for label in [pingTotal, pingRemaining] {
            label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        }
        pingCard = card([
            NSStackView(views: [Self.label(WorkbenchTab.pingTop.title, weight: .semibold), NSView(), pingStatus]),
            counts,
            pingRemaining
        ], spacing: 4)
        addRow(pingCard)
        pingCard.isHidden = true

        activityRows.orientation = .vertical
        activityRows.alignment = .leading
        activityRows.spacing = 1
        for tab in [WorkbenchTab.mtr, .nmap, .joint] {
            let button = rowButton(action: #selector(openModuleTab(_:)))
            button.tag = tab.rawValue
            button.toolTip = "打开\(tab.title)"
            activityButtons[tab] = button
            addRow(button, to: activityRows)
            button.isHidden = true
        }
        addRow(activityRows)
        activityRows.isHidden = true

        recent.orientation = .vertical
        recent.alignment = .leading
        recent.spacing = 1
        recent.addArrangedSubview(Self.label("最近预设", color: WorkbenchPalette.secondary, weight: .medium))
        addRow(recent)
        recent.isHidden = true

        let separator = NSBox()
        separator.boxType = .separator
        addRow(separator)
        let modules = NSStackView(views: WorkbenchTab.diagnostics.map { tab in
            let button = NSButton(title: tab.title, target: self, action: #selector(openModuleTab(_:)))
            button.tag = tab.rawValue
            button.bezelStyle = .recessed
            button.font = .systemFont(ofSize: 13, weight: .medium)
            button.toolTip = "打开\(tab.title)"
            return button
        })
        modules.distribution = .fillEqually
        modules.spacing = 6
        addRow(modules)

        let paste = NSButton(title: "粘贴到\(WorkbenchTab.pingTop.title)", target: self, action: #selector(pasteClicked))
        paste.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
        paste.imagePosition = .imageLeading
        paste.bezelStyle = .rounded
        paste.font = .systemFont(ofSize: 13)
        paste.toolTip = "将剪贴板目标加入\(WorkbenchTab.pingTop.title)列表"
        addRow(paste)

        restoreButton.title = "恢复上次配置…"
        restoreButton.target = self
        restoreButton.action = #selector(restoreClicked)
        restoreButton.font = .systemFont(ofSize: 13)
        openButton.title = WorkbenchTab.network.title
        openButton.target = self
        openButton.action = #selector(openClicked)
        openButton.keyEquivalent = "\r"
        addRow(NSStackView(views: [NSView(), restoreButton, openButton]))
        restoreButton.isHidden = true
        updateSize()
    }

    func update(_ service: Service?, wifiService: Service? = nil, presets: [Preset], matchingPreset: String? = nil, unread: Bool, canRestore: Bool) {
        _ = view
        shownService = service
        shownWiFi = wifiService
        updateInterfaceNames()
        let display = Configuration(serviceKey: service?.recoveryKey,
                                    isWiFi: service?.isWiFi == true,
                                    independentWiFiDevice: wifiService?.device,
                                    independentWiFiAddress: wifiService?.runningIPv4?.address,
                                    runningIP: service?.runningIPv4?.address, configuredIP: service?.pendingStaticIPv4?.address,
                                    runtimeText: service?.runtimeIPv4Text, presetName: matchingPreset, presets: Array(presets.prefix(2)),
                                    unread: unread, canRestore: canRestore)
        guard configuration != display else { return }
        wireTitle.stringValue = display.isWiFi ? "无线网卡" : "有线网卡"
        if configuration?.runningIP != display.runningIP, let address = display.runningIP {
            setCopyTitle(wireIP, text: address, address: address)
        }
        if configuration?.configuredIP != display.configuredIP, let address = display.configuredIP {
            setCopyTitle(configuredWireIP, text: address, address: address)
        }
        wireIP.isHidden = display.runningIP == nil
        noWireIP.isHidden = display.runningIP != nil
        noWireIP.toolTip = display.runtimeText == "暂无" ? nil : display.runtimeText
        wireRuntimeRow.isHidden = service == nil
        wireConfiguredRow.isHidden = display.configuredIP == nil
        wirePreset.stringValue = display.presetName ?? ""
        wirePreset.toolTip = display.presetName
        wirePresetRow.isHidden = display.presetName == nil

        if configuration?.serviceKey != display.serviceKey || configuration?.presets != display.presets {
            for button in presetButtons {
                button.isEnabled = false
                button.removeFromSuperview()
            }
            presetButtons = display.presets.map { preset in
                let button = rowButton(action: #selector(pick(_:)))
                button.title = "\(preset.name)　\(preset.address)"
                button.toolTip = "预览\(preset.name) · \(preset.address)"
                addRow(button, to: recent)
                return button
            }
            recent.isHidden = display.presets.isEmpty
        }
        restoreButton.isHidden = !canRestore
        if configuration?.unread != unread {
            openButton.title = unread ? "\(WorkbenchTab.network.title) · 有新结果" : WorkbenchTab.network.title
        }
        configuration = display
        if let device = display.independentWiFiDevice, let address = display.independentWiFiAddress {
            setCopyTitle(wifiIP, text: "\(device)  \(address)", address: address)
            wifiRow.isHidden = false
        } else {
            wifiRow.isHidden = true
        }
        updateSize()
    }

    private func updateInterfaceNames() {
        let name = shownService.map { "\($0.device) · \(aliasStore.displayName(for: $0))" } ?? "未选择"
        let wifiAlias = shownWiFi.flatMap { aliasStore.alias(for: $0.id) }
        if wireName.stringValue != name {
            wireName.stringValue = name
            wireName.toolTip = name
        }
        let wifiName = wifiAlias ?? "无线 IPv4"
        if wifiTitle.stringValue != wifiName {
            wifiTitle.stringValue = wifiName
            wifiTitle.toolTip = wifiAlias
        }
    }

    func updateNetwork(_ context: DiagnosticInterfaceContext, loadingServices: Bool = false) {
        wireIP.isEnabled = !loadingServices
        defer {
            for button in tunnelButtons.values { button.isEnabled = !context.isRefreshing }
        }
        _ = view
        wifiIP.isEnabled = !loadingServices
        let next = context.interfaces.compactMap(Tunnel.init)
            .sorted { $0.device.localizedStandardCompare($1.device) == .orderedAscending }
        let exitLabel: String
        if let device = context.defaultExitDevice, next.contains(where: { $0.device == device }) {
            exitLabel = "隧道（\(device)）"
        } else {
            exitLabel = context.defaultExitLabel
        }
        if exit.stringValue != exitLabel { exit.stringValue = exitLabel }
        let tunnelPlaceholder = context.defaultExitLabel == "尚未采样" ? "尚未采样" : "暂无"
        if noTunnel.stringValue != tunnelPlaceholder { noTunnel.stringValue = tunnelPlaceholder }
        guard next != tunnels else { return }

        let devices = Set(next.map(\.device))
        for (device, button) in tunnelButtons where !devices.contains(device) {
            tunnelRows.removeArrangedSubview(button)
            button.removeFromSuperview()
            tunnelButtons.removeValue(forKey: device)
        }
        for tunnel in next {
            let button = tunnelButtons[tunnel.device] ?? NSButton()
            if tunnelButtons[tunnel.device] == nil {
                configureCopyButton(button)
                button.identifier = NSUserInterfaceItemIdentifier(tunnel.device)
                tunnelRows.addArrangedSubview(button)
                tunnelButtons[tunnel.device] = button
            }
            setCopyTitle(button, text: "\(tunnel.device)  \(tunnel.address)", address: tunnel.address)
        }
        noTunnel.isHidden = !next.isEmpty
        tunnels = next
        updateSize()
    }

    func updateActivity(_ ping: PingTopStore, running: [WorkbenchTab: String]) {
        _ = view
        let summary = PingSummary(ping)
        guard pingSummary != summary || activeStatuses != running else { return }
        if pingSummary != summary {
            pingSummary = summary
            pingTotal.stringValue = "总数 \(summary.total)"
            pingOnline.title = "连通 \(summary.online)"
            pingAbnormal.attributedTitle = NSAttributedString(string: "异常 \(summary.abnormal)", attributes: [
                .font: pingAbnormal.font!,
                .foregroundColor: summary.abnormal > 0 ? WorkbenchPalette.terracotta : WorkbenchPalette.text
            ])
            pingAbnormal.contentTintColor = summary.abnormal > 0 ? WorkbenchPalette.terracotta : WorkbenchPalette.secondary
            pingRemaining.stringValue = "未测 \(summary.pending)　暂停 \(summary.paused)"
            pingStatus.stringValue = summary.status
            pingCard.isHidden = summary.total == 0
        }
        if activeStatuses != running {
            for (tab, button) in activityButtons {
                if let status = running[tab] {
                    button.title = "\(tab.title)　\(status)"
                    button.isHidden = false
                } else {
                    button.isHidden = true
                }
            }
            activityRows.isHidden = running.isEmpty
            activeStatuses = running
        }
        updateSize()
    }

    func statusTitle(unread: Bool) -> String {
        let count = pingSummary?.isMonitoring == true ? pingSummary?.abnormal ?? 0 : 0
        return (count > 0 ? " \(count)" : "") + (unread ? " •" : "")
    }

    private static func label(_ title: String, color: NSColor = WorkbenchPalette.text,
                              weight: NSFont.Weight = .regular) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 13, weight: weight)
        label.textColor = color
        return label
    }

    private func addRow(_ row: NSView, to parent: NSStackView? = nil) {
        (parent ?? stack).addArrangedSubview(row)
        row.widthAnchor.constraint(equalToConstant: width - inset * 2).isActive = true
    }

    private func networkRow(_ title: String, value: NSView, label existingLabel: NSTextField? = nil) -> NSStackView {
        let label = existingLabel ?? Self.label(title, color: WorkbenchPalette.secondary)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = NSStackView(views: [label, NSView(), value])
        row.spacing = 6
        return row
    }

    private func card(_ rows: [NSView], spacing: CGFloat) -> NSView {
        let panel = WorkbenchSurface(fill: WorkbenchPalette.panel, stroke: WorkbenchPalette.border, radius: 9)
        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = spacing
        content.edgeInsets = NSEdgeInsets(top: 8, left: 11, bottom: 8, right: 11)
        rows.forEach { content.addFullWidth($0) }
        content.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: panel.topAnchor),
            content.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: panel.bottomAnchor)
        ])
        return panel
    }

    private func rowButton(action: Selector) -> NSButton {
        let button = NSButton(title: "", target: self, action: action)
        button.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        button.imagePosition = .imageTrailing
        button.bezelStyle = .recessed
        button.alignment = .left
        button.font = .systemFont(ofSize: 13)
        button.lineBreakMode = .byTruncatingTail
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 22).isActive = true
        return button
    }

    private func configurePingCount(_ button: NSButton, action: Selector, toolTip: String) {
        button.target = self
        button.action = action
        button.bezelStyle = .recessed
        button.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        button.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        button.imagePosition = .imageTrailing
        button.contentTintColor = WorkbenchPalette.secondary
        button.toolTip = toolTip
    }

    private func configureCopyButton(_ button: NSButton) {
        button.target = self
        button.action = #selector(copyClicked(_:))
        button.isBordered = false
        button.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        button.imagePosition = .imageTrailing
        button.contentTintColor = WorkbenchPalette.terracotta
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    private func setCopyTitle(_ button: NSButton, text: String, address: String) {
        button.attributedTitle = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .medium),
            .foregroundColor: WorkbenchPalette.text
        ])
        button.toolTip = "复制 IPv4 \(address)"
        button.setAccessibilityLabel("复制 IPv4 \(text)")
    }

    private func updateSize() {
        let size = NSSize(width: width, height: ceil(stack.fittingSize.height))
        if preferredContentSize != size { preferredContentSize = size }
    }

    @objc private func copyClicked(_ sender: NSButton) {
        let address: String?
        if sender === wireIP { address = configuration?.runningIP }
        else if sender === configuredWireIP { address = configuration?.configuredIP }
        else if sender === wifiIP { address = configuration?.independentWiFiAddress }
        else { address = tunnels.first { $0.device == sender.identifier?.rawValue }?.address }
        if let address { copyIPv4(address) }
    }
    @objc private func pick(_ sender: NSButton) {
        guard let index = presetButtons.firstIndex(where: { $0 === sender }),
              let presets = configuration?.presets, presets.indices.contains(index) else { return }
        choose(presets[index])
    }
    @objc private func openModuleTab(_ sender: NSButton) { openTab(sender.tag) }
    @objc private func onlineClicked() { openPingResults(.online) }
    @objc private func abnormalClicked() { openPingResults(.abnormal) }
    @objc private func openClicked() { open() }
    @objc private func pasteClicked() { pasteTargets() }
    @objc private func restoreClicked() { restore() }
    @objc private func settingsClicked() { settings() }
}
