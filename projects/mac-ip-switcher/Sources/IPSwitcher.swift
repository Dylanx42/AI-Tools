import AppKit
import Carbon
import Combine

struct Preset: Codable, Equatable {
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

    func matches(_ configuration: IPv4Configuration, serviceID: String) -> Bool {
        guard self.serviceID == serviceID,
              let settings = ManualIPv4(address: address, mask: mask, gateway: router) else { return false }
        return configuration.matchesManual(settings)
    }
}

@MainActor
func copyIPv4Parameters(_ service: Service, to pasteboard: NSPasteboard) -> Bool {
    let pending = service.pendingStaticIPv4
    let parameters = pending ?? service.runningIPv4
    let addressLabel = pending == nil ? "IPv4 地址" : "已配置 IPv4（未生效）"
    let mask = parameters?.mask ?? ""
    let gateway = parameters?.router ?? ""
    var text = """
    网卡：\(service.name)（\(service.device)）
    配置方式：\(service.config.modeLabel)
    \(addressLabel)：\(parameters?.address ?? "暂无")
    子网掩码：\(mask.isEmpty ? "—" : mask)
    网关：\(parameters == nil ? "—" : (gateway.isEmpty ? "无" : gateway))
    """
    if pending != nil { text += "\n运行 IPv4：\(service.runtimeIPv4Text)" }
    pasteboard.prepareForNewContents(with: .currentHostOnly)
    return pasteboard.setString(text, forType: .string)
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    var defaults = UserDefaults.standard
    var listServices: () -> [Service] = services
    var monitor = SwitchMonitor()
    let bench = Workbench()
    let quick = QuickEntry()
    let popover = NSPopover()
    private var quickChanges: AnyCancellable?
    private var quickWindowActivation: AnyCancellable?
    private var quickOutsideLocal: Any?
    private var quickOutsideGlobal: Any?
    private var quickUpdateQueued = false
    private var awaitingReactivation = false
    private var readingCatalog = false
    private(set) var catalog: [Service] = []
    private var loading = false
    private var reloadCatalog = false
    private var lastLoad = -Double.infinity
    var selected: Service?
    private var selectedPreset: Preset?
    private var newPreset: Preset?
    private var generation = UUID()
    private var checking = false
    private var owned: OwnedRoute?
    private var routeStatus = "尚未核对"
    private var managedRouteLabel = "路由尚未核对"
    private var lastTerminal: UUID?
    private var archived: OperationSnapshot?
    private var unread = false
    private enum Screen { case editor, operation, history }
    private var screen: Screen = .editor
    var present: () -> Void = {}
    var returned: () -> Void = {}
    var confirmWiFiChange: (ChangePlan) -> Bool = { plan in
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "确认修改 Wi-Fi（\(plan.service.device)）的 IPv4？"
        alert.informativeText = ChangePlan.wifiImpact + "\n\n原配置：\(plan.service.config.summary)\n目标：\(plan.target.summary)"
        let cancel = alert.addButton(withTitle: "取消")
        cancel.keyEquivalent = "\r"
        let proceed = alert.addButton(withTitle: "继续并授权")
        proceed.keyEquivalent = ""
        return alert.runModal() == .alertSecondButtonReturn
    }
    var foregroundPermitsReturn: () -> Bool = {
        let front = NSWorkspace.shared.frontmostApplication
        return front?.processIdentifier == ProcessInfo.processInfo.processIdentifier || AppDelegate.isAuthAgent(front)
    }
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
        guard !RunningBuild.isLocalTrial else { return false }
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
            DispatchQueue.main.async { delegate.openQuick() }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &hotKeyHandler)
        hotKeyAvailable = installHotKey(shortcutChoice)
    }
    @objc func chooseShortcut(_ sender: NSMenuItem) {
        guard !RunningBuild.isLocalTrial, let choice = sender.representedObject as? Int,
              choice != shortcutChoice || !hotKeyAvailable else { return }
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
        let all = catalog
        var ids = Set(defaults.stringArray(forKey: visibilityKey) ?? all.filter { preferred($0) }.map { $0.id })
        if ids.contains(id) { ids.remove(id) } else { ids.insert(id) }
        defaults.set(Array(ids), forKey: visibilityKey)
    }



    static func isAuthAgent(_ app: NSRunningApplication?) -> Bool {
        guard let id = app?.bundleIdentifier, app?.bundleURL?.path.hasPrefix("/System/") == true else { return false }
        return ["com.apple.SecurityAgent", "com.apple.LocalAuthentication.UIAgent",
                "com.apple.CoreServices.SecurityAgent", "com.apple.authorizationhost"].contains(id)
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        configure()
        installMainMenu()
        mountStatusItem()
        present = { [weak self] in self?.bench.show() }
        returned = { [weak self] in self?.bench.show() }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(activated(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(accessibilityDisplayChanged(_:)),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
        if !RunningBuild.isLocalTrial { configureHotKey() }
        refreshCatalog()
        bench.refreshDiagnosticInterfaces()
        readRoute()
        updateBadge()
        let arguments = CommandLine.arguments
        let pingTab = preparePingTopLaunch(store: bench.pingTopStore, localTrial: RunningBuild.isLocalTrial, arguments: arguments)
        if RunningBuild.isLocalTrial {
            bench.window.title = RunningBuild.displayName
        }
        openWorkbench(tab: pingTab.rawValue)
    }

    func installMainMenu() {
        let mainMenu = NSMenu()
        let name = RunningBuild.displayName
        let appEntry = mainMenu.addItem(withTitle: name, action: nil, keyEquivalent: "")
        let appMenu = NSMenu(title: name)
        appMenu.addItem(themeMenuItem())
        appMenu.addItem(iconMenuItem())
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 " + name, action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "隐藏其他", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "显示全部", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 " + name, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appEntry.submenu = appMenu

        let editEntry = mainMenu.addItem(withTitle: "编辑", action: nil, keyEquivalent: "")
        let edit = NSMenu(title: "编辑")
        let undo = edit.addItem(withTitle: "撤销", action: #selector(undoTextEditing), keyEquivalent: "z")
        undo.target = self
        let redo = edit.addItem(withTitle: "重做", action: #selector(redoTextEditing), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        redo.target = self
        edit.addItem(.separator())
        for (title, action, key) in [("剪切", #selector(NSText.cut(_:)), "x"),
                                     ("复制", #selector(NSText.copy(_:)), "c")] {
            edit.addItem(withTitle: title, action: action, keyEquivalent: key)
        }
        edit.addItem(withTitle: "粘贴", action: #selector(pasteFromEditMenu(_:)), keyEquivalent: "v").target = self
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editEntry.submenu = edit

        let viewEntry = mainMenu.addItem(withTitle: "视图", action: nil, keyEquivalent: "")
        let view = NSMenu(title: "视图")
        for tab in WorkbenchTab.allCases {
            let item = view.addItem(withTitle: tab.title, action: #selector(selectMenuTab(_:)),
                                    keyEquivalent: String(tab.rawValue + 1))
            item.target = self
            item.tag = tab.rawValue
        }
        view.addItem(.separator())
        let fullScreen = view.addItem(withTitle: "进入全屏", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "")
        viewEntry.submenu = view

        let windowEntry = mainMenu.addItem(withTitle: "窗口", action: nil, keyEquivalent: "")
        let window = NSMenu(title: "窗口")
        let quickItem = window.addItem(withTitle: "打开菜单栏速览", action: #selector(openQuick), keyEquivalent: "i")
        quickItem.keyEquivalentModifierMask = [.command, .shift]
        quickItem.target = self
        window.addItem(.separator())
        window.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        window.addItem(.separator())
        window.addItem(withTitle: "前置全部窗口", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        windowEntry.submenu = window
        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = window
        // AppKit 挂载主菜单时可能将全屏快捷键改为 Fn-F，挂载后再完整绑定 ⌃⌘F。
        fullScreen.keyEquivalent = "f"
        fullScreen.keyEquivalentModifierMask = [.command, .control]
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(chooseTheme(_:)):
            menuItem.state = (menuItem.representedObject as? String) == WorkbenchThemeSelection.shared.current.rawValue ? .on : .off
            return true

        case #selector(chooseIcon(_:)):
            menuItem.state = (menuItem.representedObject as? String) == WorkbenchIconSelection.shared.current.rawValue ? .on : .off
            return true

        case #selector(undoTextEditing):
            return NSApp.keyWindow?.firstResponder?.undoManager?.canUndo == true
        case #selector(redoTextEditing):
            return NSApp.keyWindow?.firstResponder?.undoManager?.canRedo == true
        case #selector(pasteFromEditMenu(_:)):
            return bench.canPasteTargetsHere || (NSApp.keyWindow?.firstResponder as? NSTextView)?.isEditable == true
        case #selector(selectMenuTab(_:)):
            return canRestoreWorkbench(in: NSApp)
        case #selector(openQuick):
            return popover.isShown || canRestoreWorkbench(in: NSApp)
        default:
            return true
        }
    }

    @objc private func undoTextEditing() { NSApp.keyWindow?.firstResponder?.undoManager?.undo() }
    @objc private func redoTextEditing() { NSApp.keyWindow?.firstResponder?.undoManager?.redo() }

    @objc private func pasteFromEditMenu(_ sender: NSMenuItem) {
        if !bench.pasteInWorkbench() {
            NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: sender)
        }
    }

    @objc private func selectMenuTab(_ sender: NSMenuItem) {
        guard canRestoreWorkbench(in: NSApp) else { return }
        bench.selectTab(sender.tag)
        if workbenchNeedsRestore { restoreWorkbench() }
    }

    private func canRestoreWorkbench(in application: NSApplication) -> Bool {
        !popover.isShown && bench.window.attachedSheet == nil && application.modalWindow == nil
    }

    private var workbenchNeedsRestore: Bool { bench.window.isMiniaturized || !bench.window.isVisible }

    private func restoreWorkbench() {
        if bench.window.isMiniaturized { bench.window.deminiaturize(nil) }
        present()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard canRestoreWorkbench(in: sender) else { return false }
        guard workbenchNeedsRestore && (bench.window.isMiniaturized || !flag) else { return true }
        restoreWorkbench()
        return false
    }

    func applicationDidResignActive(_ notification: Notification) { awaitingReactivation = true }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard awaitingReactivation, let application = notification.object as? NSApplication else { return }
        awaitingReactivation = false
        // Let AppKit restore existing windows and let a status-item click start its popover first.
        DispatchQueue.main.async { [weak self] in
            guard let self, application.isActive, !application.isHidden, NSEvent.pressedMouseButtons == 0,
                  application.keyWindow == nil, self.canRestoreWorkbench(in: application),
                  self.workbenchNeedsRestore else { return }
            self.restoreWorkbench()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopQuickDismissalTracking()
        bench.pingTopStore.stop()
        bench.pingTopStore.cancelCIDRScan()
        bench.mtrStore.stop()
        bench.nmapStore.stopScan()
        bench.jointStore.stopDiagnosis()
        ProcessRegistry.shared.terminateAll()
    }
    func mountStatusItem(localTrial: Bool = RunningBuild.isLocalTrial) {
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.autosaveName = localTrial ? "IPSwitcherMinimalV2StatusItem" : "IPSwitcherStatusItem"
        status.behavior = []
        status.isVisible = true
        status.button?.image = WorkbenchIconSelection.shared.current.statusImage()
        status.button?.imagePosition = .imageLeading
        status.button?.setAccessibilityLabel(RunningBuild.displayName)
        status.button?.target = self; status.button?.action = #selector(openQuick)
        status.button?.toolTip = "\(RunningBuild.displayName) \(RunningBuild.version)\n\(RunningBuild.path)"
        popover.behavior = .transient
        popover.contentViewController = quick
        NotificationCenter.default.addObserver(self, selector: #selector(quickPopoverClosed(_:)),
            name: NSPopover.didCloseNotification, object: popover)
        updateBadge()
    }
    func configure() {
        WorkbenchThemeSelection.shared.restore(from: defaults)
        WorkbenchIconSelection.shared.restore(from: defaults)
        bench.onThemeSelected = { [weak self] theme in self?.setTheme(theme) }
        bench.onIconSelected = { [weak self] icon in self?.setIcon(icon) }
        refreshAppearance()
        refreshIcon()
        if let data = defaults.data(forKey: defaultsKey) {
            presets = (try? JSONDecoder().decode([Preset].self, from: data)) ?? []
        }
        if let data = defaults.data(forKey: "lastOperationV13") {
            archived = try? JSONDecoder().decode(OperationSnapshot.self, from: data)
            unread = defaults.bool(forKey: "unreadV13") || archived?.phase.busy == true
            if unread { screen = .history }
        }
        quick.open = { [weak self] in self?.openWorkbench() }
        quick.openTab = { [weak self] tab in self?.openWorkbench(tab: tab) }
        quick.openPingResults = { [weak self] filter in
            guard let self else { return }
            let ping = self.bench.pingTopStore
            ping.resetFilters()
            ping.resultFilter = filter
            self.openWorkbench(tab: WorkbenchTab.pingTop.rawValue)
        }
        quick.refreshNetwork = { [weak self] in
            guard let self, self.popover.isShown else { return }
            self.refreshCatalog(force: true)
            self.bench.refreshDiagnosticInterfaces()
            self.updateQuickOverview()
        }
        quick.pasteTargets = { [weak self] in
            guard let self else { return }
            self.popover.performClose(nil)
            self.bench.importPingTopClipboard()
            self.present()
        }
        quick.choose = { [weak self] preset in self?.pick(preset) }
        quick.restore = { [weak self] in guard let self else { return }; self.restorePlan(routeOnly: false, for: self.selected) }
        quick.settings = { [weak self] in self?.settings() }
        observeQuickChanges()
        bench.onQuickTransferToTab = { [weak self] tab in self?.transferActiveTarget(toTab: tab) }
        bench.action = { [weak self] in self?.primary() }
        bench.back = { [weak self] in self?.cancel() }
        bench.revise = { [weak self] in
            guard let self, let draft = self.monitor.report, draft.phase == .draft else { return }
            guard let selected = self.selected, selected.recoveryKey == draft.service.recoveryKey,
                  selected.device == draft.service.device, selected.hardwareAddress == draft.service.hardwareAddress else {
                self.monitor.invalidateDraft()
                self.edit()
                self.bench.showNote("所选网卡已变化，已清除原草稿。请核对网卡后重新填写。")
                return
            }
            self.screen = .editor; self.checking = false; self.generation = UUID()
            self.bench.showNote(""); self.update()
        }
        bench.new = { [weak self] in self?.edit() }
        bench.recent = { [weak self] in self?.showHistory() }
        bench.restore = { [weak self] in
            guard let self else { return }
            self.restorePlan(routeOnly: false, for: self.displayedService)
        }
        bench.undo = { [weak self] in guard let self else { return }; self.restorePlan(routeOnly: true, for: self.displayedService) }
        bench.probe = { [weak self] in self?.prepareProbe() }
        bench.onPreset = { [weak self] id in
            if let self, let preset = self.presets.first(where: { $0.id == id }) { self.pick(preset) }
        }
        bench.onDevice = { [weak self] key in
            guard let self, let s = self.catalog.first(where: { $0.recoveryKey == key }), !self.monitor.busy else { return }
            self.defaults.set(key, forKey: "selectedWireV13"); self.selected = s; self.edit()
        }
        bench.copy = { [weak self] in
            guard let self else { return }
            if self.screen != .editor, let text = (self.screen == .history ? self.archived : self.monitor.report?.snapshot)?.text {
                let board = NSPasteboard.general
                board.prepareForNewContents(with: .currentHostOnly); board.setString(text, forType: .string)
            } else if let service = self.selected { _ = copyIPv4Parameters(service, to: .general) }
        }
        bench.delete = { [weak self] in self?.removePreset() }
        bench.refresh = { [weak self] in
            guard let self else { return }
            self.refreshCatalog(force: true); self.readRoute()
            if self.screen == .operation { self.monitor.refresh() }
        }
        bench.onRead = { [weak self] in self?.markRead() }
        bench.onClosed = { [weak self] in self?.quickWindowActivation = nil }
        bench.onTabChanged = { [weak self] tab in
            if tab == 0 {
                self?.markRead()
            }
        }
        monitor.didUpdate = { [weak self] in self?.changed() }
        monitor.authorizationReturned = { [weak self] id in
            guard let self else { return }
            if self.bench.focus.consume(id, visible: self.bench.window.isVisible && !self.bench.window.isMiniaturized,
                                        foregroundAllowed: self.foregroundPermitsReturn()) { self.returned() }
        }
    }

    @objc private func activated(_ note: Notification) {
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier, !Self.isAuthAgent(app) {
            if popover.isShown { popover.performClose(nil) }
            bench.focus.relinquish()
        }
    }
    func refreshCatalog(force: Bool = false) {
        if readingCatalog {
            reloadCatalog = reloadCatalog || force
            return
        }
        guard force || ProcessInfo.processInfo.systemUptime - lastLoad > 1 else { return }
        readingCatalog = true
        loading = true
        let list = listServices
        Task {
            // End the busy indication at the UI deadline, but keep the single OS read alive.
            let deadline = Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled else { return }
                loading = false
                update()
            }
            let values = await Task.detached(priority: .utility) { list() }.value
            deadline.cancel()
            readingCatalog = false
            loading = false
            lastLoad = ProcessInfo.processInfo.systemUptime
            if reloadCatalog {
                reloadCatalog = false
                refreshCatalog(force: true)
            } else {
                setCatalog(values)
            }
        }
    }
    func setCatalog(_ list: [Service]) {
        let candidates = list.filter(\.supportsIPv4Configuration)
        catalog = candidates.filter(\.wired) + candidates.filter(\.isWiFi)
        if bench.selectedTabIndex != WorkbenchTab.network.rawValue { bench.refreshDiagnosticInterfaces() }
        if !monitor.busy, let pending = defaults.dictionary(forKey: "pendingRecoveryV13"),
           let key = pending["key"] as? String, let device = pending["device"] as? String,
           let service = catalog.first(where: { $0.recoveryKey == key && $0.device == device }),
           let target = pending["target"] as? [String:Any], let original = pending["original"] as? [String:Any],
           service.config == IPv4Configuration(values: target) {
            var records = defaults.dictionary(forKey: recoveryKey) ?? [:]
            records[key] = original; defaults.set(records, forKey: recoveryKey)
            defaults.removeObject(forKey: "pendingRecoveryV13")
        }
        let key = defaults.string(forKey: "selectedWireV13")
        let previous = selected?.recoveryKey
        selected = catalog.first { $0.recoveryKey == key && $0.devicePresent }
                   ?? catalog.first { $0.usb != nil && $0.devicePresent }
                   ?? catalog.first { $0.wired && $0.devicePresent }
                   ?? catalog.first { $0.devicePresent } ?? catalog.first { $0.recoveryKey == key } ?? catalog.first
        if screen == .editor && previous != selected?.recoveryKey {
            generation = UUID(); checking = false; selectedPreset = nil
            if let s = selected { bench.fill(s.config) }
        }
        update()
    }
    func readRoute() {
        if readingRoute { readRouteAgain = true; return }
        readingRoute = true
        let ledger = monitor.ledger
        Task {
            let (record, text, label) = await Task.detached(priority: .utility) {
                do {
                    guard let r = try ledger.record() else { return (nil as OwnedRoute?, "无受管路由", "无受管路由") }
                    do {
                        let state = try ledger.state(r)
                        return (r, "\(r.intent.summary) · \(state)", state)
                    } catch { return (r, "内核状态未知，请稍后重新核对。", "路由状态未知") }
                } catch { return (nil, "路由记录不可读，已阻止添加。", "路由记录不可读") }
            }.value
            readingRoute = false
            if readRouteAgain { readRouteAgain = false; readRoute(); return }
            owned = record
            routeStatus = text
            managedRouteLabel = label
            update()
        }
    }
    private var readingRoute = false, readRouteAgain = false
    private func ordered(for service: Service) -> [Preset] {
        let saved = presets.filter { $0.serviceID == service.id }
        var ids = (defaults.dictionary(forKey: "recentPresetsV13")?[service.recoveryKey] as? [String]) ?? []
        if let last = defaults.dictionary(forKey: "lastUsedIPv4Presets")?[service.recoveryKey] as? String { ids.append(last) }
        var seen = Set<String>()
        return (ids.compactMap { id in saved.first { $0.id == id } } + saved).filter { seen.insert($0.id).inserted }
    }
    private func currentPreset(for service: Service) -> String? {
        ordered(for: service).first { $0.matches(service.config, serviceID: service.id) }?.name
    }
    private func checkpoint(_ service: Service) -> IPv4Configuration? {
        guard let v = defaults.dictionary(forKey: recoveryKey)?[service.recoveryKey] as? [String:Any] else { return nil }
        return IPv4Configuration(values: v)
    }
    private func canRestore(_ service: Service?) -> Bool {
        guard let service, service.supportsIPv4Configuration, service.canConfigure, service.devicePresent else { return false }
        if service.wired, owned?.serviceKey == service.recoveryKey { return true }
        return checkpoint(service).map { $0 != service.config } ?? false
    }
    // visibleFrame 排除了整个菜单栏，因此用完整屏幕和摄像头两侧的可用区域检查锚点。
    static func canAnchorQuick(_ rect: NSRect, screen: NSRect, topLeft: NSRect?, topRight: NSRect?) -> Bool {
        guard !rect.isEmpty, screen.contains(rect) else { return false }
        guard let topLeft, let topRight else { return true }
        return topLeft.contains(rect) || topRight.contains(rect)
    }

    private var quickStatusAnchor: NSStatusBarButton? {
        guard let status, status.isVisible, let button = status.button, !button.isHiddenOrHasHiddenAncestor,
              let window = button.window, window.isVisible, window.alphaValue > 0,
              window.occlusionState.contains(.visible), let screen = window.screen else { return nil }
        let bounds = button.bounds.intersection(button.visibleRect)
        guard !bounds.isEmpty else { return nil }
        let rect = window.convertToScreen(button.convert(bounds, to: nil))
        return Self.canAnchorQuick(rect, screen: screen.frame, topLeft: screen.auxiliaryTopLeftArea,
                                   topRight: screen.auxiliaryTopRightArea) ? button : nil
    }

    @objc func openQuick() {
        quickWindowActivation = nil
        if popover.isShown { popover.performClose(nil); return }
        guard canRestoreWorkbench(in: NSApp) else {
            NSApp.activate(ignoringOtherApps: true)
            (NSApp.modalWindow ?? bench.window.attachedSheet)?.makeKeyAndOrderFront(nil)
            NSSound.beep()
            return
        }
        refreshCatalog()
        bench.refreshDiagnosticInterfaces()
        readRoute()
        update()
        popover.contentSize = quick.preferredContentSize
        if let button = quickStatusAnchor {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            if popover.isShown { trackQuickDismissal(); return }
        }
        restoreWorkbench()
        // 后台唤起时，等工作台获得焦点再展示瞬态弹窗。
        if bench.window.isVisible && !bench.window.isKeyWindow {
            quickWindowActivation = NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification,
                                                                          object: bench.window)
                .first().receive(on: RunLoop.main).sink { [weak self] _ in self?.showWorkbenchQuick() }
        } else {
            showWorkbenchQuick()
        }
    }

    private func showWorkbenchQuick() {
        guard canRestoreWorkbench(in: NSApp) else { return }
        if bench.window.isVisible, let view = bench.window.contentView {
            // 标题栏也可能计入 visibleRect，锚点必须落在实际内容区内。
            let area = view.visibleRect.intersection(view.convert(bench.window.contentLayoutRect, from: nil))
            if area.width >= 48, area.height >= 48 {
                let anchor = NSRect(x: area.maxX - 44, y: view.isFlipped ? area.minY + 12 : area.maxY - 36,
                                    width: 24, height: 24)
                popover.show(relativeTo: anchor, of: view, preferredEdge: view.isFlipped ? .maxY : .minY)
            }
        }
        if popover.isShown {
            trackQuickDismissal()
        } else {
            bench.showDiagnosticNotice("无法显示速览。请展开菜单栏折叠区域，或按住 ⌘ 将网络图标拖到右侧。")
        }
    }

    static func quickClickIsOutside(_ window: NSWindow?, panel: NSWindow?, anchor: NSWindow?) -> Bool {
        guard let panel else { return false }
        var candidate = window
        while let current = candidate {
            if current === panel || current === anchor { return false }
            candidate = current.parent
        }
        return true
    }

    private func trackQuickDismissal() {
        stopQuickDismissalTracking()
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        quickOutsideLocal = NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
            if let self, self.popover.isShown,
               Self.quickClickIsOutside(event.window, panel: self.quick.view.window, anchor: self.status?.button?.window) {
                self.popover.performClose(nil)
            }
            return event
        }
        quickOutsideGlobal = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            if let self, self.popover.isShown { self.popover.performClose(nil) }
        }
    }

    @objc private func quickPopoverClosed(_ note: Notification) { stopQuickDismissalTracking() }

    private func stopQuickDismissalTracking() {
        if let quickOutsideLocal { NSEvent.removeMonitor(quickOutsideLocal) }
        if let quickOutsideGlobal { NSEvent.removeMonitor(quickOutsideGlobal) }
        quickOutsideLocal = nil
        quickOutsideGlobal = nil
    }
    func openWorkbench(tab: Int? = nil) {
        popover.performClose(nil)
        if let tab {
            bench.selectTab(tab)
        } else {
            bench.selectTab(0)
            if monitor.busy || monitor.report?.phase == .draft { screen = .operation }
            else if unread { screen = monitor.report == nil ? .history : .operation }
        }
        update(); present(); if tab == nil || tab == 0 { markRead() }; refreshCatalog(); readRoute()
    }
    private func showHistory() {
        guard !monitor.busy else { return }
        screen = .history; generation = UUID(); checking = false
        update(); markRead()
    }
    private func markRead() {
        guard bench.selectedTabIndex == 0, screen != .editor, unread else { return }
        unread = false; defaults.set(false, forKey: "unreadV13"); updateBadge()
    }
    private func updateBadge() {
        guard let button = status?.button else { return }
        let title = quick.statusTitle(unread: unread)
        if button.title != title { button.title = title }
    }

    private func observeQuickChanges() {
        quickChanges = Publishers.MergeMany([
            bench.interfaceContext.objectWillChange,
            bench.pingTopStore.objectWillChange,
            bench.mtrStore.objectWillChange,
            bench.nmapStore.objectWillChange,
            bench.jointStore.objectWillChange
        ]).sink { [weak self] in
            guard let self, !self.quickUpdateQueued else { return }
            self.quickUpdateQueued = true
            // Combine publishes before the write. Read the settled stores once per burst.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.quickUpdateQueued = false
                self.updateQuickOverview()
            }
        }
    }

    private func updateQuickOverview() {
        var running: [WorkbenchTab: String] = [:]
        let mtr = bench.mtrStore
        if mtr.isRunning { running[.mtr] = mtr.currentRound > 0 ? "第 \(mtr.currentRound) 轮" : "追踪中" }
        if bench.nmapStore.isScanning { running[.nmap] = "检测中" }
        let joint = bench.jointStore
        if joint.isRunning {
            let steps: [(JointStepStatus, String)] = [
                (joint.step1PingStatus, "检查连通性中"),
                (joint.step2PathStatus, "检查路径中"),
                (joint.step3PortStatus, "检查端口中"),
                (joint.step4ConclusionStatus, "汇总结论中")
            ]
            running[.joint] = steps.first { $0.0 == .running }?.1 ?? "诊断中"
        }
        quick.updateNetwork(bench.interfaceContext, loadingServices: loading)
        quick.updateActivity(bench.pingTopStore, running: running)
        updateBadge()
        if popover.isShown, popover.contentSize != quick.preferredContentSize {
            popover.contentSize = quick.preferredContentSize
        }
    }
    func edit() {
        guard !monitor.busy else { return }
        generation = UUID(); checking = false; screen = .editor; selectedPreset = nil; newPreset = nil
        bench.fill(selected?.config ?? IPv4Configuration(values: [:]))
        bench.showNote(""); update()
    }
    private func cancel() {
        generation = UUID(); checking = false
        if monitor.report?.phase == .draft { monitor.cancelDraft() }
        else { edit() }
    }
    func pick(_ preset: Preset) {
        guard !monitor.busy, let service = selected, preset.serviceID == service.id else { return }
        popover.performClose(nil); bench.selectTab(0); edit(); present()
        guard let manual = ManualIPv4(address: preset.address, mask: preset.mask, gateway: preset.router) else {
            bench.showNote("该预设的地址或掩码无效，可新建方案。"); return
        }
        bench.fill(service.config.settingManual(manual)); selectedPreset = preset
        previewPlan()
    }
    private func freeze(_ plan: ChangePlan) {
        guard !monitor.busy else { return }
        var plan = plan
        if !plan.probe {
            let candidates = [newPreset, selectedPreset].compactMap { $0 } + ordered(for: plan.service)
            plan.presetName = candidates.first { $0.matches(plan.target, serviceID: plan.service.id) }?.name
        }
        generation = UUID(); checking = false; screen = .operation
        _ = monitor.prepare(plan)
    }
    private func previewPlan() {
        guard !monitor.busy, !checking, let service = selected, service.supportsIPv4Configuration, service.devicePresent, service.canConfigure else { return }
        bench.showNote("")
        do {
            let target: IPv4Configuration
            newPreset = nil
            if bench.mode.selectedSegment == 1 { target = service.config.settingDHCP() }
            else {
                guard let params = ManualIPv4(address: bench.address.stringValue, mask: bench.mask.stringValue, gateway: bench.gateway.stringValue)
                else { throw FieldError("请核对 IPv4 地址、连续掩码和可选网关。") }
                target = service.config.settingManual(params)
                let name = bench.saveName.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { newPreset = Preset(serviceID: service.id, name: name, address: params.address, mask: params.mask, router: params.gateway ?? "") }
            }
            if let p = selectedPreset, !p.matches(target, serviceID: service.id) {
                selectedPreset = nil
            }
            let dest = bench.destination.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let hop = bench.nextHop.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            var plan = ChangePlan(service: service, target: target)
            if dest.isEmpty && hop.isEmpty { freeze(plan); return }
            guard service.wired else { throw FieldError("临时路由仅可在有线网卡上添加。") }
            let intent = try RouteIntent(dest, hop, service)
            plan.route = .add(intent)
            let token = UUID(); generation = token; checking = true
            update()
            let ledger = monitor.ledger
            Task {
                let err = await Task.detached(priority: .utility) {
                    do {
                        guard try ledger.record() == nil else { throw FieldError("请先核对现有受管路由记录。") }
                        try RoutePolicy.validate(intent, service: service, target: target, entries: ledger.read(), live: false)
                        return nil as String?
                    } catch { return error.localizedDescription }
                }.value
                guard generation == token else { return }
                checking = false
                if let err { update(); bench.showNote(err) }
                else { freeze(plan) }
            }
        } catch { bench.showNote(error.localizedDescription) }
    }
    private var displayedService: Service? {
        if screen == .editor { return selected }
        let key = screen == .history ? archived?.serviceKey : monitor.report?.service.recoveryKey
        return catalog.first { $0.recoveryKey == key }
    }
    func restorePlan(routeOnly: Bool, for subject: Service?) {
        guard !monitor.busy, let service = subject, service.supportsIPv4Configuration,
              service.canConfigure, service.devicePresent, !routeOnly || service.wired else { return }
        popover.performClose(nil); bench.selectTab(0); present()
        let previous = routeOnly ? service.config : (checkpoint(service) ?? service.config)
        var plan = ChangePlan(service: service, target: previous, restoring: true)
        if service.wired, let owned, owned.serviceKey == service.recoveryKey { plan.route = .remove(owned) }
        guard previous != service.config || plan.route.needsPrivilege else { edit(); bench.showNote("当前已与恢复记录一致。"); return }
        selectedPreset = nil; newPreset = nil; bench.fill(previous); freeze(plan)
    }
    private func prepareProbe() {
        guard !monitor.busy else { return }
        let empty = IPv4Configuration(values: [:])
        let service = selected ?? Service(locationID: "", id: "", name: "仅验证系统授权", device: "本机", enabled: false,
                                          ipv4Enabled: false, config: empty, current: empty)
        selectedPreset = nil; newPreset = nil
        freeze(ChangePlan(service: service, target: service.config, probe: true))
    }
    private func primary() {
        guard !monitor.busy else { return }
        if screen == .editor { previewPlan(); return }
        guard screen == .operation, let report = monitor.report, report.phase == .draft else {
            if canOfferResultRestore { restorePlan(routeOnly: false, for: displayedService) } else { edit() }
            return
        }
        let needsWiFiConfirmation = report.plan.needsWiFiConfirmation
        if needsWiFiConfirmation {
            guard confirmWiFiChange(report.plan), monitor.report?.id == report.id,
                  monitor.report?.phase == .draft else { return }
        }
        let service = report.service, preset = newPreset ?? selectedPreset, saveNew = newPreset != nil
        bench.focus.arm(report.id, key: bench.window.isKeyWindow)
        _ = monitor.submit(confirmedWiFi: needsWiFiConfirmation) { [weak self] receipt in
            guard let self else { return }
            if receipt?.needsCheckpoint == true {
                var saved = self.defaults.dictionary(forKey: self.recoveryKey) ?? [:]
                saved[service.recoveryKey] = service.config.values
                self.defaults.set(saved, forKey: self.recoveryKey)
            }
            if receipt?.accepted == true, let preset, !report.plan.restoring, !report.plan.probe {
                if saveNew { self.presets.append(preset); self.savePresets() }
                var recent = self.defaults.dictionary(forKey: "recentPresetsV13") as? [String:[String]] ?? [:]
                recent[service.recoveryKey] = Array(([preset.id] + (recent[service.recoveryKey] ?? []).filter { $0 != preset.id }).prefix(2))
                self.defaults.set(recent, forKey: "recentPresetsV13")
            }
            self.refreshCatalog(force: true); self.readRoute()
        }
    }
    private func changed() {
        if let r = monitor.report, r.phase != .draft {
            if r.receipt?.accepted == true, let sampledAt = r.sampledAt, sampledAt != archived?.date {
                refreshCatalog(force: true)
            }
            if r.phase == .writing && !r.plan.probe && r.target != r.service.config {
                defaults.set(["key": r.service.recoveryKey, "original": r.service.config.values,
                              "target": r.target.values, "device": r.service.device], forKey: "pendingRecoveryV13")
                defaults.synchronize()
            }
            let snapshot = r.snapshot
            archived = snapshot
            if let data = try? JSONEncoder().encode(snapshot) { defaults.set(data, forKey: "lastOperationV13") }
            if !r.phase.busy && lastTerminal != r.id {
                defaults.removeObject(forKey: "pendingRecoveryV13")
                lastTerminal = r.id
                unread = !(bench.window.isKeyWindow && bench.window.isVisible && screen == .operation
                           && bench.selectedTabIndex == WorkbenchTab.network.rawValue)
                defaults.set(unread, forKey: "unreadV13"); updateBadge()
            }
        }
        update()
    }
    private var canOfferResultRestore: Bool {
        let saved = screen == .history ? archived : monitor.report?.snapshot
        guard let saved, !saved.probe, [.verified, .partial, .uncertain].contains(saved.phase),
              !(saved.restoring && saved.phase == .verified) else { return false }
        return canRestore(displayedService)
    }
    private func update() {
        let busy = monitor.busy
        let saved = selected.map(ordered) ?? []
        // Report live Wi-Fi independently of the configuration editor's selected interface.
        let wifi = catalog.first {
            $0.isWiFi && $0.device != selected?.device && $0.runningIPv4 != nil
        }
        quick.update(selected, wifiService: wifi, presets: busy ? [] : saved, matchingPreset: selected.flatMap(currentPreset),
                     unread: unread, canRestore: !busy && canRestore(selected))
        updateQuickOverview()
        bench.setCatalog(catalog, selected: selected, saved: saved)
        let subject = displayedService
        let otherInterface = owned.map { $0.serviceKey != subject?.recoveryKey } ?? false
        bench.showCurrent(subject, matchingPreset: subject.flatMap(currentPreset),
                          managedRoute: otherInterface ? "本接口无受管路由" : managedRouteLabel)
        bench.restoreButton.isEnabled = !busy && canRestore(subject)
        bench.routeUndo.isEnabled = !busy && subject?.wired == true && owned != nil && owned?.serviceKey == subject?.recoveryKey
        bench.detailText.stringValue = "\(RunningBuild.version) · \(RunningBuild.path)\n路由记录　\(routeStatus)"
        if let subject {
            let hardware = [subject.usb, subject.hardwareAddress].compactMap { $0 }.joined(separator: " · ")
            if !hardware.isEmpty { bench.detailText.stringValue += "\n设备　" + hardware }
        }
        let report = monitor.report
        if screen == .editor {
            bench.preview.stringValue = ""
            bench.timeline.stringValue = ""
            bench.state(editing: !checking, busy: checking, primary: checking ? "正在核对路由…" : "预览方案", back: checking)
            bench.primary.isEnabled = !checking && selected?.canConfigure == true && selected?.devicePresent == true
        } else if let data = screen == .history ? archived : report?.snapshot {
            let interrupted = screen == .history && data.phase.busy && !busy
            let phase = interrupted ? "操作中断 · 请核对系统与内核记录" : data.phase.rawValue
            if subject == nil { bench.current.stringValue = data.device }
            bench.current.stringValue += "\n原配置　\(data.original)"
            bench.targetText.stringValue = data.probe ? "仅请求系统授权" : data.target
            bench.preview.stringValue = data.route
            let trail = data.events.dropLast().map { $0.phase.rawValue }.joined(separator: " → ")
            let heading = trail.isEmpty ? phase : "\(trail) → \(phase)"
            let draft = screen == .operation && data.phase == .draft
            if screen == .operation, draft || busy, let name = report?.plan.presetName {
                bench.targetText.stringValue += "\n目标预设　\(name)"
            }
            if draft { bench.timeline.stringValue = "" }
            else if busy { bench.timeline.stringValue = heading }
            else {
                bench.timeline.stringValue = "\(heading)\n\n系统配置　\(data.configurationWithPreset)\n接口状态　\(data.runtime)\nIPv4 默认出口　\(data.exit)"
            }
            bench.showNote(draft && report?.plan.needsWiFiConfirmation == true
                           ? "应用后可能中断联网，可从网络配置恢复。" : data.routeResult)
            let times = data.events.map { "\($0.time.formatted(date: .omitted, time: .standard))  \($0.phase.rawValue)" }
            bench.detailText.stringValue += "\n" + times.joined(separator: "　")
            bench.detailText.stringValue += "\n操作 \(data.id.uuidString) · \(data.date.formatted())\n原配置　\(data.original)"
            let reviewTitle = screen == .history ? "最近一次结果" : (data.restoring ? "恢复方案" : draft ? "变更预览" : "变更方案")
            let action = draft ? (data.probe ? "验证授权" : "确认并授权")
                : (busy ? phase : (canOfferResultRestore ? "预览恢复" : "新建方案"))
            bench.state(editing: false, busy: busy, primary: action, back: draft, review: reviewTitle,
                        showsTimeline: !draft, canAdjust: draft && !data.probe && !data.restoring)
        } else {
            bench.targetText.stringValue = ""; bench.timeline.stringValue = ""; bench.preview.stringValue = ""
            bench.showNote("")
            bench.state(editing: false, busy: false, primary: "新建方案", back: false, review: "暂无历史结果")
        }
        bench.copyButton.title = screen == .editor ? "复制当前参数" : "复制诊断摘要"
        bench.refreshButton.isEnabled = !busy
        bench.history.isEnabled = !busy && archived != nil
        bench.deleteButton.isEnabled = !busy && selectedPreset != nil
    }
    private func savePresets() { if let data = try? JSONEncoder().encode(presets) { defaults.set(data, forKey: defaultsKey) } }
    private func removePreset() {
        guard let p = selectedPreset, !monitor.busy else { return }
        let a = NSAlert(); a.messageText = "删除“\(p.name)”？"; a.addButton(withTitle: "删除"); a.addButton(withTitle: "取消")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        presets.removeAll { $0.id == p.id }; savePresets(); edit()
    }
    func message(_ title: String, _ info: String) { bench.showNote("\(title)　\(info)"); present() }
    private func transferActiveTarget(toTab tabIndex: Int) {
        let currentReport = monitor.report
        let report: SwitchReport? = switch screen {
        case .editor: nil
        case .operation: currentReport
        case .history: currentReport.flatMap { $0.id == archived?.id ? $0 : nil }
        }
        if screen == .history, report == nil, let archived, archived.route != RouteChange.none.detail {
            bench.showNote("历史临时路由缺少原目的地址，已取消发送。请在诊断页手动输入目标。")
            return
        }
        let service = displayedService ?? (screen == .operation ? report?.service : nil)
        if screen == .history && service == nil {
            bench.showNote("原网卡已不可用。请在诊断页明确选择出接口。")
            return
        }
        let activeDevice = service?.device
        let route = report?.plan.route
        let dest: String
        let hopInput: String
        switch route {
        case .add(let intent):
            dest = intent.prefix.text
            hopInput = intent.gateway
        case .remove(let entry):
            dest = entry.intent.prefix.text
            hopInput = entry.intent.gateway
        default:
            dest = screen == .editor ? bench.destination.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) : ""
            hopInput = screen == .editor ? bench.nextHop.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        }
        let gwInput = screen == .editor && bench.mode.selectedSegment == 0
            ? bench.gateway.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) : (report?.target.router ?? "")
        let runtimeRouter = service.flatMap { $0.devicePresent && !$0.current.router.isEmpty ? $0.current.router : nil }
        let configRouter = service.flatMap { !$0.config.router.isEmpty ? $0.config.router : nil }
        let hasHistoryRoute = screen == .history && !dest.isEmpty
        let gateways = hasHistoryRoute ? [] : [gwInput, hopInput, runtimeRouter ?? "", configRouter ?? ""]
        let historyRouteWarning = hasHistoryRoute
            ? "历史临时路由的目的 \(dest) 无法直接发送到此诊断页。请在诊断页输入目标。"
            : nil

        func normalizedSingleTarget(_ raw: String) -> String? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if trimmed.hasSuffix("/32") {
                let ip = String(trimmed.dropLast(3))
                return (try? TargetValidator.validateHostOrIP(ip))
            }
            return try? TargetValidator.validateHostOrIP(trimmed)
        }

        if tabIndex == 1 {
            var candidates: [String] = []
            if !dest.isEmpty {
                if (try? CIDRExpander.parseCIDR(dest)) != nil {
                    candidates.append(dest)
                } else if let validDest = normalizedSingleTarget(dest) {
                    candidates.append(validDest)
                }
            }
            for raw in gateways {
                if let valid = normalizedSingleTarget(raw), !candidates.contains(valid) {
                    candidates.append(valid)
                }
            }
            guard !candidates.isEmpty else {
                bench.showNote(historyRouteWarning ?? "请先填写目的、网关或下一跳，或按 ⌘2 在\(WorkbenchTab.pingTop.title)输入。")
                return
            }
            bench.sendToPingTop(candidates.joined(separator: "\n"), interface: activeDevice)
            return
        }

        let target: String? = {
            if tabIndex == 3, !dest.isEmpty, (try? CIDRExpander.parseCIDR(dest)) != nil {
                return dest
            }
            for raw in [dest] + gateways {
                if let valid = normalizedSingleTarget(raw) {
                    return valid
                }
            }
            return nil
        }()

        guard let target else {
            bench.showNote(historyRouteWarning ?? "请先填写要发送的 IP 或主机名，或在诊断页直接输入。")
            return
        }
        switch tabIndex {
        case 2: bench.sendToMTR(target, interface: activeDevice)
        case 3: bench.sendToNmap(target, interface: activeDevice)
        case 4: bench.sendToJoint(target, interface: activeDevice)
        default: break
        }
    }
    private func themeMenuItem() -> NSMenuItem {
        let root = NSMenuItem(title: "外观主题", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: root.title)
        for theme in WorkbenchTheme.allCases {
            let item = menu.addItem(withTitle: theme.title, action: #selector(chooseTheme(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = theme.rawValue
            item.state = theme == WorkbenchThemeSelection.shared.current ? .on : .off
        }
        root.submenu = menu
        return root
    }

    private func iconMenuItem() -> NSMenuItem {
        let root = NSMenuItem(title: "应用图标", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: root.title)
        for icon in WorkbenchIcon.allCases {
            let item = menu.addItem(withTitle: icon.title, action: #selector(chooseIcon(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = icon.rawValue
            item.image = icon.previewImage()
            item.state = icon == WorkbenchIconSelection.shared.current ? .on : .off
        }
        root.submenu = menu
        return root
    }

    @objc private func chooseIcon(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let icon = WorkbenchIcon(rawValue: raw) else { return }
        setIcon(icon)
    }

    private func setIcon(_ icon: WorkbenchIcon) {
        WorkbenchIconSelection.shared.save(icon, to: defaults)
        refreshIcon()
    }

    private func refreshIcon() {
        let icon = WorkbenchIconSelection.shared.current
        NSApp.applicationIconImage = icon.applicationImage()
        status?.button?.image = icon.statusImage()
    }

    @objc private func chooseTheme(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let theme = WorkbenchTheme(rawValue: raw) else { return }
        setTheme(theme)
    }

    func setTheme(_ theme: WorkbenchTheme) {
        WorkbenchThemeSelection.shared.save(theme, to: defaults)
        refreshAppearance()
    }

    @objc private func accessibilityDisplayChanged(_ note: Notification) { refreshAppearance() }

    private func refreshAppearance() {
        bench.refreshAppearance()
        if quick.isViewLoaded { refreshTheme(in: quick.view) }
    }

    func settingsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(themeMenuItem())
        menu.addItem(iconMenuItem())
        if !RunningBuild.isLocalTrial {
            menu.addItem(.separator())
            for (index, entry) in shortcuts.enumerated() {
                let item = menu.addItem(withTitle: entry.0, action: #selector(chooseShortcut(_:)), keyEquivalent: "")
                item.target = self; item.representedObject = index; item.state = shortcutChoice == index && hotKeyAvailable ? .on : .off
            }
            let off = menu.addItem(withTitle: "关闭快捷键", action: #selector(chooseShortcut(_:)), keyEquivalent: "")
            off.target = self; off.representedObject = -1
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 " + RunningBuild.displayName, action: #selector(quit), keyEquivalent: "").target = self
        return menu
    }

    private func settings() {
        settingsMenu().popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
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
    do { print("已只读解析内核 IPv4 路由表，共 \(try KernelRoutes.snapshot().count) 条。") }
    catch { fputs("路由表读取失败：\(error.localizedDescription)\n", stderr); exit(1) }
    let context = LocalNetworkContext.capture()
    print("IPv4 默认出口：\(context.defaultExitDescription)")
    let tunnels = context.interfaces.filter { $0.serviceName == "隧道" || LocalNetworkContext.isTunnelDevice($0.device) }
    print("IPv4 隧道：\(tunnels.isEmpty ? "暂无" : tunnels.map(\.device).joined(separator: "、"))")
    for service in services() where service.isWiFi || service.usb != nil {
        print("\(service.displayName) · \(InterfaceRuntime.read(service, expiredWindow: false).text)")
    }
    print("校验通过；当前网络位置发现 \(services().count) 个网络服务。")
    do {
        let rtt = try ICMPProberSession.loopbackSelfTest()
        print(String(format: "无特权 ICMP 环回自检（127.0.0.1）通过，RTT %.3f ms。", rtt))
    } catch {
        fputs("无特权 ICMP 环回自检失败：\(error.localizedDescription)\n", stderr)
        exit(1)
    }
    print("外部工具探测状态：\(ToolInventory.scan().summaryLines.joined(separator: "；"))")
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
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}
#endif
