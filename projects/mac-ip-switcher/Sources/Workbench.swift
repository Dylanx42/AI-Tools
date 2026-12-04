import AppKit

@MainActor final class QuickEntry: NSViewController {
    private let stack = NSStackView()
    private(set) var shortcuts: [NSButton] = []
    var choose: (Preset) -> Void = { _ in }
    var open: () -> Void = {}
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
        let open = NSButton(title: unread ? "打开工作台 · 有新结果" : "打开工作台", target: self, action: #selector(openClicked))
        open.keyEquivalent = "\r"
        let actions = NSStackView(views: [open])
        if canRestore { actions.addArrangedSubview(NSButton(title: "恢复…", target: self, action: #selector(restoreClicked))) }
        actions.addArrangedSubview(NSButton(image: NSImage(systemSymbolName: "gearshape", accessibilityDescription: "设置")!,
                                           target: self, action: #selector(settingsClicked)))
        stack.addArrangedSubview(actions)
        preferredContentSize = NSSize(width: max(300, stack.fittingSize.width), height: stack.fittingSize.height)
    }
    @objc private func pick(_ sender: NSButton) { if presets.indices.contains(sender.tag) { choose(presets[sender.tag]) } }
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
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 850, height: 650),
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
    private var serviceKeys: [String] = [], presetIDs: [String] = []
    private var fields: [NSControl] { [mode, address, mask, gateway, saveName, destination, nextHop] }
    private var editable = true
    var focus = ReturnFocus()

    override init() {
        super.init()
        window.title = "有线 IPv4 工作台"
        window.subtitle = "IP 快捷设置 " + RunningBuild.version
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 676, height: 490)
        window.delegate = self
        let root = NSView(); window.contentView = root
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
        title("目标配置", in: body)
        mode.target = self; mode.action = #selector(modeChanged)
        body.addArrangedSubview(mode); editorRows.append(mode)
        wide(targetText, in: body)
        for (label, field, hint) in [("IP 地址",address,"IPv4"),("掩码",mask,"255.255.255.0"),
                                     ("网关",gateway,"可留空"),("保存为",saveName,"可选预设名称")] {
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
        for v in [left, divider, right, bar] { root.addSubview(v); v.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: root.leadingAnchor), left.widthAnchor.constraint(equalToConstant: 198),
            left.topAnchor.constraint(equalTo: root.topAnchor), left.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: left.trailingAnchor), divider.widthAnchor.constraint(equalToConstant: 1),
            divider.topAnchor.constraint(equalTo: root.topAnchor), divider.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            right.leadingAnchor.constraint(equalTo: divider.trailingAnchor), right.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            right.topAnchor.constraint(equalTo: root.topAnchor), right.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -8),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18), bar.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12)])
        window.initialFirstResponder = devices
        let order: [NSView] = [devices, mode, address, mask, gateway, saveName, destination, nextHop, details, adjust, secondary, primary]
        for (view, next) in zip(order, order.dropFirst()) { view.nextKeyView = next }
        window.center()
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
