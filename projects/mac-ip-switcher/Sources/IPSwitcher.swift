import AppKit
import Carbon

struct Preset: Codable {
    var id: String = UUID().uuidString
    var serviceID: String
    var name: String
    var address: String
    var mask: String
    var router: String

    init(serviceID: String, name: String, address: String, mask: String, router: String) {
        self.serviceID = serviceID
        self.name = name
        self.address = address
        self.mask = mask
        self.router = router
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        serviceID = try values.decode(String.self, forKey: .serviceID)
        name = try values.decode(String.self, forKey: .name)
        address = try values.decode(String.self, forKey: .address)
        mask = try values.decode(String.self, forKey: .mask)
        router = try values.decodeIfPresent(String.self, forKey: .router) ?? ""
    }
}

@MainActor
func copyIPv4Parameters(_ service: Service, to pasteboard: NSPasteboard) -> Bool {
    let active = service.enabled && service.linkActive != false && !service.current.address.isEmpty
    let hasManualAddress = service.config.isManual && !service.config.address.isEmpty
    let parameters = active ? service.current : (hasManualAddress ? service.config : nil)
    let addressLabel = !active && hasManualAddress ? "已配置 IPv4" : "IPv4 地址"
    let mask = parameters?.mask ?? ""
    let gateway = parameters?.router ?? ""
    let text = """
    网卡：\(service.name)（\(service.device)）
    配置方式：\(service.config.modeLabel)
    \(addressLabel)：\(parameters?.address ?? "暂无")
    子网掩码：\(mask.isEmpty ? "—" : mask)
    网关：\(parameters == nil ? "—" : (gateway.isEmpty ? "无" : gateway))
    """
    pasteboard.prepareForNewContents(with: .currentHostOnly)
    return pasteboard.setString(text, forType: .string)
}

struct ServiceAction {
    let service: Service
    let id: String
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var defaults = UserDefaults.standard
    var listServices: () -> [Service] = services
    private let selectionGate = ReadGate<Service?>()
    private let catalogGate = ReadGate<[Service]?>()
    private(set) var catalog: [Service]?
    private var catalogReadFailed = false
    private var catalogPending = false
    private var catalogTime: TimeInterval = -.infinity
    var confirm = AppDelegate.showConfirmation
    var runEditor: (NSAlert) -> NSApplication.ModalResponse = { alert in
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal()
    }
    var monitor = SwitchMonitor()
    lazy var presentResult: () -> Void = { [unowned self] in
        updatePanel()
        panel.show()
    }
    private lazy var panel: ResultPanel = {
        let panel = ResultPanel()
        panel.refresh = { [weak self] in self?.monitor.refresh() }
        panel.restore = { [weak self] in
            guard let self, let report = self.monitor.report else { return }
            Task {
                let current = await self.freshService(report.service)
                guard self.monitor.report?.id == report.id && !self.monitor.busy else { return }
                guard let current, current.canConfigure else {
                    self.panel.restoreHint("网卡或网络位置已变化，请重新选择网卡。")
                    return
                }
                guard let previous = self.previousConfiguration(for: current), previous != current.config else {
                    self.panel.restoreHint("当前配置已与恢复记录一致，或该网卡暂无恢复记录。")
                    return
                }
                self.confirmRestore(previous, on: current)
            }
        }
        return panel
    }()
    var status: NSStatusItem!
    var presets: [Preset] = []
    let defaultsKey = "savedIPv4Presets"
    let recoveryKey = "previousIPv4Configurations"
    let visibilityKey = "visibleNetworkServices"
    let shortcutKey = "globalShortcutChoice"
    var hotKey: EventHotKeyRef?
    var hotKeyHandler: EventHandlerRef?
    var hotKeyAvailable = false
    let shortcuts: [(String, UInt32)] = [("⌃⌥⌘ I", UInt32(kVK_ANSI_I)), ("⌃⌥⌘ J", UInt32(kVK_ANSI_J)), ("⌃⌥⌘ K", UInt32(kVK_ANSI_K))]

    func preferred(_ service: Service) -> Bool {
        if let ids = defaults.stringArray(forKey: visibilityKey) { return ids.contains(service.id) }
        return service.isWiFi || service.usb != nil || service.name == "Wi-Fi" || service.name == "USB 10/100/1000 LAN"
    }
    var shortcutChoice: Int {
        defaults.object(forKey: shortcutKey) == nil ? 0 : defaults.integer(forKey: shortcutKey)
    }
    func installHotKey(_ choice: Int) -> Bool {
        guard shortcuts.indices.contains(choice) else { return choice == -1 }
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: OSType(0x49505357), id: 1)
        let modifiers = UInt32(controlKey | optionKey | cmdKey)
        let result = RegisterEventHotKey(shortcuts[choice].1, modifiers, id, GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
        guard result == noErr, let ref = ref else { return false }
        hotKey = ref
        return true
    }
    func configureHotKey() {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event = event, let context = context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == OSType(0x49505357), id.id == 1 else { return OSStatus(eventNotHandledErr) }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async { delegate.status.button?.performClick(nil) }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &hotKeyHandler)
        hotKeyAvailable = installHotKey(shortcutChoice)
    }
    @objc func chooseShortcut(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? Int, choice != shortcutChoice || !hotKeyAvailable else { return }
        let old = shortcutChoice
        if let ref = hotKey { UnregisterEventHotKey(ref); hotKey = nil }
        if installHotKey(choice) {
            defaults.set(choice, forKey: shortcutKey)
            hotKeyAvailable = true
        } else {
            hotKeyAvailable = installHotKey(old)
            message("快捷键不可用", "该组合已被系统或其他程序占用，请选择其他组合。原设置保持不变。")
        }
    }
    @objc func toggleService(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        let all = catalog ?? []
        var ids = Set(defaults.stringArray(forKey: visibilityKey) ?? all.filter { preferred($0) }.map { $0.id })
        if ids.contains(id) { ids.remove(id) } else { ids.insert(id) }
        defaults.set(Array(ids), forKey: visibilityKey)
    }


    func applicationDidFinishLaunching(_ notification: Notification) {
        if let data = defaults.data(forKey: defaultsKey), let saved = try? JSONDecoder().decode([Preset].self, from: data) { presets = saved }
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.image = NSImage(systemSymbolName: "network", accessibilityDescription: "IP 快捷设置")
        status.button?.image?.isTemplate = true
        status.button?.toolTip = "IP 快捷设置 \(RunningBuild.version)\n\(RunningBuild.path)"
        monitor.didUpdate = { [weak self] in self?.updatePanel() }
        let menu = NSMenu()
        menu.delegate = self
        status.menu = menu
        configureHotKey()
        refreshCatalog(menu)
    }
    func savePresets() {
        if let data = try? JSONEncoder().encode(presets) { defaults.set(data, forKey: defaultsKey) }
    }
    func item(_ title: String, _ action: Selector? = nil, _ represented: Any? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = represented
        return item
    }
    private func refreshCatalog(_ menu: NSMenu) {
        let now = ProcessInfo.processInfo.systemUptime
        guard !catalogPending, now - catalogTime >= 1 else { return }
        catalogPending = true
        let load = listServices
        Task {
            let result = await catalogGate.read(fallback: nil) { load() }
            catalogPending = false
            catalogTime = ProcessInfo.processInfo.systemUptime
            catalogReadFailed = result == nil
            if let result { catalog = result }
            // Preserve the highlighted item while traversing a populated menu.
            if menu.highlightedItem == nil { renderMenu(menu, services: catalog ?? []) }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        renderMenu(menu, services: catalog ?? [])
        refreshCatalog(menu)
    }

    func renderMenu(_ menu: NSMenu, services list: [Service]) {
        menu.removeAllItems()
        let heading = item("IP 快捷设置")
        heading.isEnabled = false
        menu.addItem(heading)
        if catalogReadFailed {
            menu.addItem(item("网卡快照暂未更新 · 重试", #selector(reloadCatalog)))
        }
        if list.isEmpty && !catalogReadFailed { let empty = item(catalog == nil ? "正在读取网卡，请稍后再打开…" : "未找到当前网络位置中的网卡"); empty.isEnabled = false; menu.addItem(empty) }
        let selected = list.filter { preferred($0) }
        let visible = selected.filter { $0.usb != nil } + selected.filter { $0.usb == nil }
        let hidden = list.filter { !preferred($0) }
        if visible.isEmpty && !list.isEmpty {
            let empty = item("没有已显示的网卡，请在显示设置中选择")
            empty.isEnabled = false; menu.addItem(empty)
        }
        for service in visible { menu.addItem(serviceItem(service)) }
        if !hidden.isEmpty {
            let other = item("其他网卡（\(hidden.count)）")
            let sub = NSMenu()
            for service in hidden { sub.addItem(serviceItem(service)) }
            other.submenu = sub; menu.addItem(other)
        }
        menu.addItem(.separator())
        if monitor.report != nil {
            menu.addItem(item("最近一次切换结果…", #selector(showResult)))
        }
        let visibility = item("选择显示的网卡")
        let visibilityMenu = NSMenu()
        for service in list {
            let entry = item("\(service.name)  ·  \(service.device)", #selector(toggleService(_:)), service.id)
            entry.state = preferred(service) ? .on : .off
            visibilityMenu.addItem(entry)
        }
        visibility.submenu = visibilityMenu; menu.addItem(visibility)
        let shortcutsItem = item("全局快捷键")
        let shortcutMenu = NSMenu()
        for (index, shortcut) in shortcuts.enumerated() {
            let entry = item(shortcut.0, #selector(chooseShortcut(_:)), index)
            entry.state = shortcutChoice == index && hotKeyAvailable ? .on : .off
            shortcutMenu.addItem(entry)
        }
        let off = item("关闭快捷键", #selector(chooseShortcut(_:)), -1)
        off.state = shortcutChoice == -1 ? .on : .off
        shortcutMenu.addItem(.separator()); shortcutMenu.addItem(off)
        if !hotKeyAvailable {
            let unavailable = item("当前快捷键不可用，请选择其他组合")
            unavailable.isEnabled = false; shortcutMenu.addItem(unavailable)
        }
        shortcutsItem.submenu = shortcutMenu; menu.addItem(shortcutsItem)
        menu.addItem(.separator())
        menu.addItem(item("关于 IP 快捷设置 · \(RunningBuild.version)…", #selector(showBuild)))
        menu.addItem(item("退出 IP 快捷设置", #selector(quit)))
    }
    @objc func reloadCatalog() {
        catalogTime = -.infinity
        if let menu = status?.menu { refreshCatalog(menu) }
    }

    func serviceItem(_ service: Service) -> NSMenuItem {
        let address = service.current.address
        let configured = service.config.address
        let state: String
        if !service.enabled { state = "已停用" }
        else if !service.devicePresent { state = "设备未枚举" }
        else if service.linkActive == false { state = "链路断开" }
        else if !address.isEmpty { state = address }
        else if !configured.isEmpty { state = "已配置 \(configured)" }
        else { state = "暂无 IPv4" }
        let root = item("\(service.displayName) · \(state)")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        func addDetail(_ text: String) {
            let detail = item(text)
            detail.isEnabled = false
            submenu.addItem(detail)
        }
        func addAction(_ title: String, _ action: Selector, id: String, in menu: NSMenu? = nil) {
            let entry = item(title, action, ServiceAction(service: service, id: id))
            entry.isEnabled = service.canConfigure && !monitor.busy
            (menu ?? submenu).addItem(entry)
        }
        let last = defaults.dictionary(forKey: "lastUsedIPv4Presets")?[service.recoveryKey] as? String
        let saved = presets.filter { $0.serviceID == service.id }
        let ordered = saved.filter { $0.id == last } + saved.filter { $0.id != last }
        if !saved.isEmpty {
            addDetail("常用预设")
            let more = NSMenu()
            more.autoenablesItems = false
            for (index, preset) in ordered.enumerated() {
                let prefix = preset.id == last ? "上次使用" : "使用"
                addAction("\(prefix)：\(preset.name)（\(preset.address)）…", #selector(applyPreset(_:)), id: preset.id, in: index < 3 ? submenu : more)
            }
            if !more.items.isEmpty {
                let entry = item("更多预设（\(more.items.count)）")
                entry.submenu = more
                submenu.addItem(entry)
            }
            submenu.addItem(.separator())
        }
        if !service.devicePresent { addDetail("设备未枚举，请检查转接器连接。") }
        if let product = service.usb {
            addDetail("USB 设备：\(product)")
            if let mac = service.hardwareAddress { addDetail("硬件地址：\(mac)") }
        }
        addDetail("运行地址：\(service.linkActive == false ? "链路断开" : (address.isEmpty ? "暂无" : address))")
        addDetail("配置方式：\(service.config.modeLabel)")
        if service.config.isManual {
            addDetail("已配置：\(service.config.address) · \(service.config.mask)")
            addDetail("网关：\(service.config.router.isEmpty ? "无" : service.config.router)")
        }
        submenu.addItem(.separator())
        submenu.addItem(item("复制当前参数", #selector(copyCurrentParameters(_:)), service))
        addAction("设置静态 IPv4…", #selector(editManual(_:)), id: service.id)
        addAction("切换到 DHCP…", #selector(setDHCP(_:)), id: service.id)
        if let previous = previousConfiguration(for: service), previous != service.config {
            addAction("恢复上一次 IPv4 配置…", #selector(restorePrevious(_:)), id: service.id)
        }
        if !saved.isEmpty {
            let remove = item("删除已保存配置")
            let removeMenu = NSMenu()
            for preset in saved { removeMenu.addItem(item(preset.name, #selector(deletePreset(_:)), preset.id)) }
            remove.submenu = removeMenu
            submenu.addItem(remove)
        }
        root.submenu = submenu
        return root
    }

    @MainActor @objc func copyCurrentParameters(_ sender: NSMenuItem) {
        guard let selected = sender.representedObject as? Service else { return }
        Task {
            guard let service = await freshService(selected) else {
                message("找不到网卡", "请重新打开菜单并选择网卡。")
                return
            }
            if !copyIPv4Parameters(service, to: .general) {
                message("复制失败", "无法写入剪贴板，请重试。")
            }
        }
    }

    private func freshService(_ selected: Service) async -> Service? {
        await selectionGate.read(fallback: nil) {
            services(only: selected.id).first { $0.recoveryKey == selected.recoveryKey && $0.device == selected.device }
        }
    }

    func previousConfiguration(for service: Service) -> IPv4Configuration? {
        guard let values = defaults.dictionary(forKey: recoveryKey)?[service.recoveryKey] as? [String: Any]
        else { return nil }
        return IPv4Configuration(values: values)
    }

    func rememberConfiguration(of service: Service) {
        var records = defaults.dictionary(forKey: recoveryKey) ?? [:]
        records[service.recoveryKey] = service.config.values
        defaults.set(records, forKey: recoveryKey)
    }

    func message(_ title: String, _ info: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = info; alert.runModal()
    }
    static func showConfirmation(_ title: String, _ info: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = info
        alert.addButton(withTitle: "继续"); alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }
    @objc func showBuild() {
        message("IP 快捷设置 \(RunningBuild.version)", "正在运行的位置\n\(RunningBuild.path)")
    }

    private func updatePanel() {
        guard let report = monitor.report else { return }
        let previous = previousConfiguration(for: report.service)
        panel.update(report, canRestore: previous != nil)
    }

    @objc func showResult() {
        presentResult()
        monitor.refresh()
    }

    private func apply(_ configuration: IPv4Configuration, to service: Service,
                       preset: Preset? = nil, saveNew: Bool = false) {
        guard monitor.start(configuration, on: service, completed: { [weak self] receipt in
            guard let self else { return }
            switch receipt {
            case .verified, .uncertain: self.rememberConfiguration(of: service)
            default: break
            }
            self.catalogTime = -.infinity
            if let menu = self.status?.menu { self.refreshCatalog(menu) }
            if receipt.accepted, let preset {
                if saveNew { self.presets.append(preset); self.savePresets() }
                var last = self.defaults.dictionary(forKey: "lastUsedIPv4Presets") as? [String: String] ?? [:]
                last[service.recoveryKey] = preset.id
                self.defaults.set(last, forKey: "lastUsedIPv4Presets")
            }
        }) else { showResult(); return }
        showResult()
    }

    private func comparison(_ service: Service, _ target: IPv4Configuration) -> String {
        "\(service.displayName)\n当前　\(service.config.summary)\n目标　\(target.summary)\n\n当前连接可能暂时中断。"
    }

    @objc func setDHCP(_ sender: NSMenuItem) {
        guard let service = (sender.representedObject as? ServiceAction)?.service, service.canConfigure else { return }
        let target = service.config.settingDHCP()
        guard confirm("切换到 DHCP？", comparison(service, target)) else { return }
        apply(target, to: service)
    }

    @objc func restorePrevious(_ sender: NSMenuItem) {
        guard let service = (sender.representedObject as? ServiceAction)?.service, service.canConfigure,
              let previous = previousConfiguration(for: service), previous != service.config else { return }
        confirmRestore(previous, on: service)
    }

    private func confirmRestore(_ previous: IPv4Configuration, on service: Service) {
        guard confirm("恢复上一次 IPv4 配置？", comparison(service, previous)) else { return }
        apply(previous, to: service)
    }

    @objc func editManual(_ sender: NSMenuItem) {
        guard let service = (sender.representedObject as? ServiceAction)?.service, service.canConfigure else { return }
        let alert = NSAlert(); alert.messageText = "设置静态 IPv4"; alert.informativeText = "\(service.displayName)\n当前　\(service.config.summary)\n修改后网络可能暂时中断。"
        alert.addButton(withTitle: "应用"); alert.addButton(withTitle: "取消")
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 344, height: 151))
        func field(_ title: String, _ y: CGFloat, _ value: String, placeholder: String? = nil) -> NSTextField {
            let label = NSTextField(labelWithString: title)
            label.frame = NSRect(x: 0, y: y + 3, width: 108, height: 20)
            view.addSubview(label)
            let text = NSTextField(string: value)
            text.placeholderString = placeholder
            text.setAccessibilityLabel(title)
            text.frame = NSRect(x: 110, y: y, width: 230, height: 24)
            view.addSubview(text)
            return text
        }
        let initial = service.config.isManual ? service.config : service.current
        let ip = field("IP 地址", 121, initial.address)
        let mask = field("子网掩码", 90, initial.mask)
        let router = field("网关（可选）", 59, service.config.isManual ? service.config.router : "",
                           placeholder: "留空则不设置网关")
        let name = field("保存名称", 28, "", placeholder: "可选，用于下次快速切换")
        ip.nextKeyView = mask
        mask.nextKeyView = router
        router.nextKeyView = name
        alert.accessoryView = view
        alert.window.initialFirstResponder = ip
        while runEditor(alert) == .alertFirstButtonReturn {
            guard let settings = ManualIPv4(address: ip.stringValue, mask: mask.stringValue, gateway: router.stringValue)
            else {
                message("地址格式不正确", "请填写有效的 IPv4 地址和连续的子网掩码。网关可以留空，填写时须为 IPv4 地址。")
                continue
            }
            let title = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let preset = title.isEmpty ? nil : Preset(serviceID: service.id, name: title, address: settings.address,
                                                        mask: settings.mask, router: settings.gateway ?? "")
            apply(service.config.settingManual(settings), to: service, preset: preset, saveNew: true)
            return
        }
    }

    @objc func applyPreset(_ sender: NSMenuItem) {
        guard let selection = sender.representedObject as? ServiceAction, selection.service.canConfigure,
              let preset = presets.first(where: { $0.id == selection.id && $0.serviceID == selection.service.id })
        else { return }
        let service = selection.service
        guard let settings = ManualIPv4(address: preset.address, mask: preset.mask, gateway: preset.router) else {
            message("保存的配置无效", "请删除并重新创建该配置。")
            return
        }
        let target = service.config.settingManual(settings)
        guard confirm("应用“\(preset.name)”？", comparison(service, target)) else { return }
        apply(target, to: service, preset: preset)
    }

    @objc func deletePreset(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let p = presets.first(where: { $0.id == id }), confirm("删除“\(p.name)”？", "只删除本地保存的快捷配置，不修改当前网络设置。") else { return }
        presets.removeAll { $0.id == id }; savePresets()
    }
    @objc func quit() { NSApp.terminate(nil) }
}

func selfCheck() {
    precondition(validIP("192.168.1.20") && !validIP("999.1.2.3") && !validIP("192.168.1.20\0"))
    precondition(validMask("255.255.255.0") && validMask("255.255.255.255"))
    precondition(!validMask("255.0.255.0") && !validMask("0.0.0.0"))
    let existing = IPv4Configuration(values: ["ConfigMethod": "Manual",
                                              "Addresses": ["192.0.2.20"], "SubnetMasks": ["255.255.255.0"],
                                              "Router": "192.0.2.1", "DHCPClientID": "example"])
    let noGateway = ManualIPv4(address: "192.0.2.20", mask: "255.255.255.0", gateway: "  ")!
    let changed = existing.settingManual(noGateway)
    precondition(changed.isManual && changed.values["Router"] == nil)
    precondition(changed.settingDHCP().values["DHCPClientID"] as? String == "example")
    precondition(changed.settingDHCP().settingManual(noGateway) == changed)
    precondition(ManualIPv4(address: "192.0.2.20", mask: "255.255.255.0", gateway: "invalid") == nil)
    print("版本 \(RunningBuild.version) · \(RunningBuild.path)")
    print("IPv4 默认出口：\(DefaultExit.read().label)")
    for service in services() where service.isWiFi || service.usb != nil {
        print("\(service.displayName) · \(InterfaceRuntime.read(service, expiredWindow: false).text)")
    }
    print("校验通过；当前网络位置发现 \(services().count) 个网络服务。")
}

#if !REGRESSION
@main
enum IPSwitcher {
    @MainActor
    static func main() {
        if CommandLine.arguments.contains("--self-check") {
            selfCheck()
            return
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}
#endif
