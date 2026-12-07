import AppKit
import SwiftUI

@MainActor final class QuickEntry: NSViewController {
    private let stack = NSStackView()
    private(set) var shortcuts: [NSButton] = []
    var choose: (Preset) -> Void = { _ in }
    var open: () -> Void = {}
    var openTab: (Int) -> Void = { _ in }
    var restore: () -> Void = {}
    var settings: () -> Void = {}
    private var presets: [Preset] = []
    private struct QuickSnapshot: Equatable {
        let label: String
        let address: String
        let presets: [Preset]
        let unread: Bool
        let canRestore: Bool
    }
    private var snapshot: QuickSnapshot?

    override func loadView() {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
        view = stack
    }

    func update(_ service: Service?, presets: [Preset], unread: Bool, canRestore: Bool) {
        _ = view
        let address = service.flatMap { $0.devicePresent && $0.linkActive != false ? $0.current.address : nil } ?? ""
        let display = QuickSnapshot(label: service?.displayName ?? "尚未选择有线网卡", address: address,
                                   presets: Array(presets.prefix(2)), unread: unread, canRestore: canRestore)
        guard display != snapshot else { return }
        snapshot = display
        for child in stack.arrangedSubviews { child.removeFromSuperview() }
        shortcuts = []; self.presets = display.presets

        let name = NSTextField(labelWithString: display.label)
        name.font = .systemFont(ofSize: 15, weight: .semibold)
        stack.addArrangedSubview(name)
        stack.addArrangedSubview(NSTextField(labelWithString: "运行 IPv4　\(address.isEmpty ? "暂无" : address)"))

        for (i, preset) in self.presets.enumerated() {
            let button = NSButton(title: "\(preset.name)　\(preset.address)  ›", target: self, action: #selector(pick(_:)))
            button.tag = i; button.bezelStyle = .recessed
            shortcuts.append(button); stack.addArrangedSubview(button)
        }

        let moduleButtons: [(String, Int)] = [
            ("PingTop", 1),
            ("MTR", 2),
            ("Nmap", 3),
            ("联合取证", 4)
        ]
        let moduleRow = NSStackView(views: moduleButtons.map { title, tab in
            let button = NSButton(title: title, target: self, action: #selector(openModuleTab(_:)))
            button.tag = tab
            button.bezelStyle = .recessed
            button.controlSize = .small
            return button
        })
        moduleRow.orientation = .horizontal
        moduleRow.spacing = 6
        stack.addArrangedSubview(moduleRow)

        let open = NSButton(title: unread ? "打开工作台 · 有新结果" : "打开工作台", target: self, action: #selector(openClicked))
        open.keyEquivalent = "\r"
        let actions = NSStackView(views: [open])
        if canRestore { actions.addArrangedSubview(NSButton(title: "恢复…", target: self, action: #selector(restoreClicked))) }
        actions.addArrangedSubview(NSButton(image: NSImage(systemSymbolName: "gearshape", accessibilityDescription: "设置")!,
                                           target: self, action: #selector(settingsClicked)))
        stack.addArrangedSubview(actions)
        preferredContentSize = NSSize(width: max(320, stack.fittingSize.width), height: stack.fittingSize.height)
    }

    @objc private func pick(_ sender: NSButton) { if presets.indices.contains(sender.tag) { choose(presets[sender.tag]) } }
    @objc private func openModuleTab(_ sender: NSButton) { openTab(sender.tag) }
    @objc private func openClicked() { open() }
    @objc private func restoreClicked() { restore() }
    @objc private func settingsClicked() { settings() }
}

struct ReturnFocus {
    private(set) var operation: UUID?
    mutating func arm(_ id: UUID, key: Bool) { operation = key ? id : nil }
    mutating func relinquish() { operation = nil }
    mutating func consume(_ id: UUID, visible: Bool, foregroundAllowed: Bool) -> Bool {
        guard operation == id else { return false }
        operation = nil
        return visible && foregroundAllowed
    }
}

@MainActor final class Workbench: NSObject, NSWindowDelegate {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 720),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
    let refreshButton = NSButton()
    var refresh: () -> Void = {}
    let devices = NSPopUpButton()
    let presets = NSStackView()
    let mode = NSSegmentedControl(labels: ["手动", "DHCP"], trackingMode: .selectOne, target: nil, action: nil)
    let address = NSTextField(), mask = NSTextField(), gateway = NSTextField(), saveName = NSTextField()
    let destination = NSTextField(), nextHop = NSTextField()
    let current = NSTextField(wrappingLabelWithString: "")
    let targetText = NSTextField(wrappingLabelWithString: "")
    private var editorRows: [NSView] = []
    let preview = NSTextField(wrappingLabelWithString: "")
    let timeline = NSTextField(wrappingLabelWithString: "")
    let note = NSTextField(wrappingLabelWithString: "")
    let primary = NSButton(), secondary = NSButton(), adjust = NSButton(), details = NSButton(checkboxWithTitle: "详细信息", target: nil, action: nil)
    let detailText = NSTextField(wrappingLabelWithString: "")
    private let advanced = NSStackView()
    let restoreButton = NSButton(), routeUndo = NSButton(), probeButton = NSButton(), history = NSButton(), newButton = NSButton()
    let copyButton = NSButton(), deleteButton = NSButton()
    var onDevice: (String) -> Void = { _ in }
    var onPreset: (String) -> Void = { _ in }
    var onClosed: () -> Void = {}, onRead: () -> Void = {}
    var revise: () -> Void = {}
    var action: () -> Void = {}, back: () -> Void = {}, restore: () -> Void = {}, undo: () -> Void = {}
    var probe: () -> Void = {}, recent: () -> Void = {}, new: () -> Void = {}, copy: () -> Void = {}, delete: () -> Void = {}
    var onQuickTransferToTab: (Int) -> Void = { _ in }
    var onTabChanged: (Int) -> Void = { _ in }

    private(set) var pingTopStore = PingTopStore()
    private(set) var mtrStore = MTRStore()
    private(set) var nmapStore = NmapStore()
    private(set) var jointStore = JointDiagnosisStore()
    private(set) var interfaceContext = DiagnosticInterfaceContext()
    private(set) var selectedTabIndex: Int = 0

    private var tabButtons: [NSButton] = []
    private var tabViews: [NSView] = []
    private var pingTopHost: NSHostingView<PingTopView>!
    private var mtrHost: NSHostingView<MTRView>!
    private var nmapHost: NSHostingView<NmapView>!
    private var jointHost: NSHostingView<JointDiagnosisView>!
    nonisolated(unsafe) private var keyMonitor: Any?

    private var serviceKeys: [String] = [], presetIDs: [String] = []
    private var fields: [NSControl] { [mode, address, mask, gateway, saveName, destination, nextHop] }
    private var editable = true
    var focus = ReturnFocus()

    override init() {
        super.init()
        window.title = "网络工程师综合工作台"
        window.subtitle = "IP 快捷设置 " + RunningBuild.version
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 676, height: 520)
        window.delegate = self

        let root = NSView()
        window.contentView = root

        // Top 5-Tab Bar
        let tabBarStack = NSStackView()
        tabBarStack.orientation = .horizontal
        tabBarStack.alignment = .centerY
        tabBarStack.spacing = 6
        tabBarStack.edgeInsets = NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)

        let tabTitles = ["⌘1 网卡与路由", "⌘2 PingTop", "⌘3 MTR 路径", "⌘4 Nmap 端口", "⌘5 联合取证"]
        for (idx, label) in tabTitles.enumerated() {
            let tabButton = NSButton(title: label, target: self, action: #selector(tabClicked(_:)))
            tabButton.tag = idx
            tabButton.bezelStyle = .recessed
            tabButton.setButtonType(.pushOnPushOff)
            tabButton.font = .systemFont(ofSize: 12.5, weight: .medium)
            tabButton.state = idx == 0 ? .on : .off
            tabButton.setContentCompressionResistancePriority(.required, for: .horizontal)
            tabButtons.append(tabButton)
            tabBarStack.addArrangedSubview(tabButton)
        }
        tabBarStack.addArrangedSubview(NSView())

        let topDivider = NSBox()
        topDivider.boxType = .separator

        let contentContainer = NSView()
        for view in [tabBarStack, topDivider, contentContainer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            tabBarStack.topAnchor.constraint(equalTo: root.topAnchor),
            tabBarStack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            tabBarStack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topDivider.topAnchor.constraint(equalTo: tabBarStack.bottomAnchor),
            topDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topDivider.heightAnchor.constraint(equalToConstant: 1),
            contentContainer.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
            contentContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        // Tab 0: 1.3.0 Wired IPv4 & Temporary Route Workbench
        let networkTab = NSView()
        let side = NSStackView(), body = NSStackView()
        for stack in [side, body, presets] {
            stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 9
        }
        func title(_ text: String, in stack: NSStackView) {
            let label = NSTextField(labelWithString: text)
            label.font = .systemFont(ofSize: 14, weight: .semibold)
            stack.addArrangedSubview(label)
        }
        func button(_ control: NSButton, _ title: String, _ selector: Selector) {
            control.title = title; control.bezelStyle = .rounded; control.target = self; control.action = selector
        }
        side.edgeInsets = NSEdgeInsets(top: 18, left: 12, bottom: 16, right: 12)
        title("有线网卡", in: side)
        devices.target = self; devices.action = #selector(selectDevice)
        devices.widthAnchor.constraint(equalToConstant: 166).isActive = true
        side.addArrangedSubview(devices)
        title("已存预设", in: side); side.addArrangedSubview(presets)
        for (control, label, selector) in [(newButton, "新建方案", #selector(newClick)), (history, "最近一次结果", #selector(historyClick)),
                                           (restoreButton, "恢复上次配置…", #selector(restoreClick))] {
            button(control, label, selector); side.addArrangedSubview(control)
        }

        body.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 14, right: 18)
        func wide(_ view: NSView, in stack: NSStackView) {
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -36).isActive = true
        }
        func row(_ name: String, _ field: NSTextField, _ placeholder: String) -> NSStackView {
            let label = NSTextField(labelWithString: name)
            label.widthAnchor.constraint(equalToConstant: 74).isActive = true
            field.placeholderString = placeholder
            field.setAccessibilityLabel(name)
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let stack = NSStackView(views: [label, field])
            stack.alignment = .firstBaseline
            return stack
        }
        title("当前配置", in: body); wide(current, in: body)

        let diagLabel = NSTextField(labelWithString: "快捷诊断")
        diagLabel.font = .systemFont(ofSize: 12)
        diagLabel.textColor = .secondaryLabelColor
        let diagButtons: [(String, Int)] = [
            ("送去 PingTop", 1),
            ("MTR", 2),
            ("Nmap", 3),
            ("联合取证", 4)
        ]
        let quickDiagStack = NSStackView(views: [diagLabel] + diagButtons.map { label, tabIdx in
            let btn = NSButton(title: label, target: self, action: #selector(quickDiagClick(_:)))
            btn.tag = tabIdx
            btn.bezelStyle = .recessed
            btn.controlSize = .small
            return btn
        })
        quickDiagStack.orientation = .horizontal
        quickDiagStack.alignment = .centerY
        quickDiagStack.spacing = 6
        body.addArrangedSubview(quickDiagStack)

        title("目标配置", in: body)
        mode.target = self; mode.action = #selector(modeChanged)
        body.addArrangedSubview(mode); editorRows.append(mode)
        wide(targetText, in: body)
        for (label, field, hint) in [("IP 地址", address, "IPv4"), ("掩码", mask, "255.255.255.0"),
                                     ("网关", gateway, "可留空"), ("保存为", saveName, "可选预设名称")] {
            let input = row(label, field, hint)
            wide(input, in: body); editorRows.append(input)
        }
        title("临时路由", in: body)
        for (label, field, hint) in [("目的", destination, "可选 · IPv4 或 CIDR"), ("下一跳", nextHop, "所选有线接口上的直连 IPv4")] {
            let input = row(label, field, hint); wide(input, in: body); editorRows.append(input)
        }
        wide(preview, in: body)
        title("操作时间线", in: body); wide(timeline, in: body); wide(note, in: body)
        note.textColor = .secondaryLabelColor
        button(refreshButton, "刷新状态", #selector(refreshClick))
        body.addArrangedSubview(refreshButton)
        details.target = self; details.action = #selector(toggleDetails); body.addArrangedSubview(details)
        advanced.orientation = .vertical; advanced.alignment = .leading; advanced.spacing = 6
        for (control, label, selector) in [(probeButton, "仅验证系统授权…", #selector(probeClick)),
                                            (routeUndo, "核对并撤销路由…", #selector(undoClick)),
                                            (copyButton, "复制诊断摘要", #selector(copyClick)),
                                            (deleteButton, "删除所选预设…", #selector(deleteClick))] {
            button(control, label, selector)
        }
        body.addArrangedSubview(advanced)
        wide(detailText, in: advanced)
        advanced.addArrangedSubview(NSStackView(views: [probeButton, routeUndo]))
        advanced.addArrangedSubview(NSStackView(views: [copyButton, deleteButton]))
        advanced.isHidden = true

        func scroller(_ stack: NSStackView) -> NSScrollView {
            let scroll = NSScrollView()
            scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
            let doc = FlippedView()
            scroll.documentView = doc
            doc.translatesAutoresizingMaskIntoConstraints = false
            stack.translatesAutoresizingMaskIntoConstraints = false
            doc.addSubview(stack)
            NSLayoutConstraint.activate([doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
                stack.topAnchor.constraint(equalTo: doc.topAnchor), stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor), stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor)])
            return scroll
        }
        let left = scroller(side), right = scroller(body)
        let divider = NSBox(); divider.boxType = .separator
        button(primary, "预览方案", #selector(primaryClick)); primary.keyEquivalent = "\r"
        button(adjust, "调整方案", #selector(reviseClick))
        button(secondary, "取消方案", #selector(backClick))
        let bar = NSStackView(views: [adjust, secondary, primary])
        for v in [left, divider, right, bar] { networkTab.addSubview(v); v.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: networkTab.leadingAnchor), left.widthAnchor.constraint(equalToConstant: 198),
            left.topAnchor.constraint(equalTo: networkTab.topAnchor), left.bottomAnchor.constraint(equalTo: networkTab.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: left.trailingAnchor), divider.widthAnchor.constraint(equalToConstant: 1),
            divider.topAnchor.constraint(equalTo: networkTab.topAnchor), divider.bottomAnchor.constraint(equalTo: networkTab.bottomAnchor),
            right.leadingAnchor.constraint(equalTo: divider.trailingAnchor), right.trailingAnchor.constraint(equalTo: networkTab.trailingAnchor),
            right.topAnchor.constraint(equalTo: networkTab.topAnchor), right.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -8),
            bar.trailingAnchor.constraint(equalTo: networkTab.trailingAnchor, constant: -18), bar.bottomAnchor.constraint(equalTo: networkTab.bottomAnchor, constant: -12)
        ])

        // Tabs 1..4: SwiftUI + Swift Charts Workbench Views
        pingTopHost = makeHostingView(makePingTopView())
        mtrHost = makeHostingView(makeMTRView())
        nmapHost = makeHostingView(makeNmapView())
        jointHost = makeHostingView(makeJointView())

        tabViews = [networkTab, pingTopHost, mtrHost, nmapHost, jointHost]
        for (idx, tabView) in tabViews.enumerated() {
            tabView.translatesAutoresizingMaskIntoConstraints = false
            tabView.isHidden = idx != 0
            contentContainer.addSubview(tabView)
            NSLayoutConstraint.activate([
                tabView.topAnchor.constraint(equalTo: contentContainer.topAnchor),
                tabView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
                tabView.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
                tabView.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor)
            ])
        }

        window.initialFirstResponder = devices
        let order: [NSView] = [devices, mode, address, mask, gateway, saveName, destination, nextHop, details, adjust, secondary, primary]
        for (view, next) in zip(order, order.dropFirst()) { view.nextKeyView = next }
        window.center()

        installKeyboardMonitor()
    }

    deinit {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    private func makeHostingView<V: View>(_ rootView: V) -> NSHostingView<V> {
        let host = NSHostingView(rootView: rootView)
        host.sizingOptions = []
        host.setContentHuggingPriority(.defaultLow, for: .horizontal)
        host.setContentHuggingPriority(.defaultLow, for: .vertical)
        host.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        host.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return host
    }

    private func makePingTopView() -> PingTopView {
        PingTopView(
            store: pingTopStore,
            interfaceContext: interfaceContext,
            onSendToMTR: { [weak self] target in
                guard let self else { return }
                self.sendToMTR(target, interface: self.pingTopStore.selectedInterface)
            },
            onSendToNmap: { [weak self] target in
                guard let self else { return }
                self.sendToNmap(target, interface: self.pingTopStore.selectedInterface)
            },
            onSendToJoint: { [weak self] target in
                guard let self else { return }
                self.sendToJoint(target, interface: self.pingTopStore.selectedInterface)
            }
        )
    }

    private func makeMTRView() -> MTRView {
        MTRView(
            store: mtrStore,
            interfaceContext: interfaceContext,
            onSendToPingTop: { [weak self] target in
                guard let self else { return }
                self.sendToPingTop(target, interface: self.mtrStore.selectedInterface)
            },
            onSendToNmap: { [weak self] target in
                guard let self else { return }
                self.sendToNmap(target, interface: self.mtrStore.selectedInterface)
            },
            onSendToJoint: { [weak self] target in
                guard let self else { return }
                self.sendToJoint(target, interface: self.mtrStore.selectedInterface)
            }
        )
    }

    private func makeNmapView() -> NmapView {
        NmapView(
            store: nmapStore,
            interfaceContext: interfaceContext,
            onSendToPingTop: { [weak self] target in
                guard let self else { return }
                self.sendToPingTop(target, interface: self.nmapStore.selectedInterface)
            },
            onSendToMTR: { [weak self] target in
                guard let self else { return }
                self.sendToMTR(target, interface: self.nmapStore.selectedInterface)
            },
            onSendToJoint: { [weak self] target in
                guard let self else { return }
                self.sendToJoint(target, interface: self.nmapStore.selectedInterface)
            }
        )
    }

    private func makeJointView() -> JointDiagnosisView {
        JointDiagnosisView(
            store: jointStore,
            interfaceContext: interfaceContext,
            onSendToPingTop: { [weak self] target in
                guard let self else { return }
                self.sendToPingTop(target, interface: self.jointStore.selectedInterface)
            },
            onSendToMTR: { [weak self] target in
                guard let self else { return }
                self.sendToMTR(target, interface: self.jointStore.selectedInterface)
            },
            onSendToNmap: { [weak self] target in
                guard let self else { return }
                self.sendToNmap(target, interface: self.jointStore.selectedInterface)
            }
        )
    }

    private func installKeyboardMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let winNumber = event.windowNumber
            let flagRaw = event.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue
            let chars = event.charactersIgnoringModifiers
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.window.windowNumber == winNumber else { return false }
                guard NSEvent.ModifierFlags(rawValue: flagRaw) == .command, let chars else { return false }
                switch chars {
                case "1": self.selectTab(0); return true
                case "2": self.selectTab(1); return true
                case "3": self.selectTab(2); return true
                case "4": self.selectTab(3); return true
                case "5": self.selectTab(4); return true
                default: return false
                }
            }
            return handled ? nil : event
        }
    }

    func selectTab(_ index: Int) {
        let clamped = max(0, min(tabViews.count - 1, index))
        selectedTabIndex = clamped
        for (i, button) in tabButtons.enumerated() {
            button.state = i == clamped ? .on : .off
        }
        for (i, view) in tabViews.enumerated() {
            view.isHidden = i != clamped
        }
        if clamped > 0 {
            interfaceContext.refresh()
        }
        if clamped == 3 {
            nmapStore.refreshBinaryAvailability()
        }
        onTabChanged(clamped)
    }

    func sendToPingTop(_ targetsRaw: String, interface: String? = nil) {
        let trimmed = targetsRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            _ = pingTopStore.addTargetsFromText(trimmed)
        }
        if let interface, pingTopStore.selectedInterface == nil {
            pingTopStore.selectedInterface = interface
        }
        selectTab(1)
    }

    func sendToMTR(_ target: String, interface: String? = nil) {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            mtrStore.targetInput = trimmed
            mtrStore.errorMessage = nil
        }
        if let interface, mtrStore.selectedInterface == nil {
            mtrStore.selectedInterface = interface
        }
        selectTab(2)
    }

    func sendToNmap(_ target: String, interface: String? = nil) {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            nmapStore.targetInput = trimmed
            nmapStore.pendingConfirmationWarning = nil
            nmapStore.errorMessage = nil
        }
        if let interface, nmapStore.selectedInterface == nil {
            nmapStore.selectedInterface = interface
        }
        selectTab(3)
    }

    func sendToJoint(_ target: String, interface: String? = nil) {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            jointStore.targetInput = trimmed
            jointStore.errorMessage = nil
        }
        if let interface, jointStore.selectedInterface == nil {
            jointStore.selectedInterface = interface
        }
        selectTab(4)
    }

    func loadSampleFixturesForPreview() {
        pingTopStore = PingTopStore.sampleFixture()
        mtrStore = MTRStore.sampleFixture()
        nmapStore = NmapStore.sampleFixture()
        jointStore = JointDiagnosisStore.sampleFixture()
        interfaceContext = DiagnosticInterfaceContext.sampleFixture()

        pingTopHost.rootView = makePingTopView()
        mtrHost.rootView = makeMTRView()
        nmapHost.rootView = makeNmapView()
        jointHost.rootView = makeJointView()
    }

    private var renderedDeviceNames: [String] = []
    private var renderedPresets: [Preset] = []

    func setCatalog(_ list: [Service], selected: Service?, saved: [Preset]) {
        let keys = list.map(\.recoveryKey)
        let names = list.map { "\($0.name) · \($0.device)" }
        if keys != serviceKeys || names != renderedDeviceNames {
            serviceKeys = keys; renderedDeviceNames = names
            devices.removeAllItems(); devices.addItems(withTitles: names)
        }
        if let selected, let index = serviceKeys.firstIndex(of: selected.recoveryKey) { devices.selectItem(at: index) }
        guard saved != renderedPresets else { return }
        renderedPresets = saved
        for v in presets.arrangedSubviews { v.removeFromSuperview() }
        presetIDs = saved.map(\.id)
        for (i, preset) in saved.enumerated() {
            let b = NSButton(title: preset.name, target: self, action: #selector(selectPreset(_:)))
            b.tag = i; b.bezelStyle = .recessed; b.toolTip = "\(preset.address) · \(preset.mask)"
            b.lineBreakMode = .byTruncatingTail
            b.widthAnchor.constraint(lessThanOrEqualToConstant: 164).isActive = true
            presets.addArrangedSubview(b)
        }
    }

    func fill(_ target: IPv4Configuration) {
        mode.selectedSegment = target.method == "DHCP" ? 1 : 0
        address.stringValue = target.address; mask.stringValue = target.mask; gateway.stringValue = target.router
        saveName.stringValue = ""; destination.stringValue = ""; nextHop.stringValue = ""
        modeChanged()
    }

    func state(editing: Bool, busy: Bool, primary title: String, back: Bool) {
        editable = editing
        fields.forEach { $0.isEnabled = editing }
        for row in editorRows { row.isHidden = !editing }
        targetText.isHidden = editing
        modeChanged()
        devices.isEnabled = !busy
        for case let b as NSButton in presets.arrangedSubviews { b.isEnabled = !busy }
        [newButton, probeButton, deleteButton, history].forEach { $0.isEnabled = !busy }
        primary.title = title; primary.isEnabled = !busy
        secondary.isHidden = !back
    }

    func show() { NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil) }
    func windowWillClose(_ notification: Notification) { focus.relinquish(); onClosed() }
    func windowDidMiniaturize(_ notification: Notification) { focus.relinquish() }
    func windowDidBecomeKey(_ notification: Notification) { onRead() }

    @objc private func tabClicked(_ sender: NSButton) { selectTab(sender.tag) }
    @objc private func quickDiagClick(_ sender: NSButton) { onQuickTransferToTab(sender.tag) }
    @objc private func refreshClick() { refresh() }
    @objc private func modeChanged() { for field in [address, mask, gateway, saveName] { field.isEnabled = editable && mode.selectedSegment == 0 } }
    @objc private func selectPreset(_ sender: NSButton) { onPreset(presetIDs[sender.tag]) }
    @objc private func selectDevice() { if serviceKeys.indices.contains(devices.indexOfSelectedItem) { onDevice(serviceKeys[devices.indexOfSelectedItem]) } }
    @objc private func toggleDetails() { advanced.isHidden = details.state != .on }
    @objc private func primaryClick() { action() }
    @objc private func reviseClick() { revise() }
    @objc private func backClick() { back() }
    @objc private func restoreClick() { restore() }
    @objc private func undoClick() { undo() }
    @objc private func probeClick() { probe() }
    @objc private func newClick() { new() }
    @objc private func historyClick() { recent() }
    @objc private func copyClick() { copy() }
    @objc private func deleteClick() { delete() }
}

private final class FlippedView: NSView { override var isFlipped: Bool { true } }
