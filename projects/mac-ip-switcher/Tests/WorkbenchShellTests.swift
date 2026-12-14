import AppKit
import Carbon.HIToolbox

@MainActor
func runWorkbenchShellTests() {
    let preview = Workbench()
    preview.loadSampleFixturesForPreview()
    verifyClipboardAndTransfers()
    verifyDiagnosticInterfaceSnapshots()
    verifyStaleSelection(preview)
    verifyQuickEntry()
    verifyInterfaceAliases()
    verifyResultTransfers(preview)
    verifyHistoryRouteTransfers()
    print("PASS 工作台外壳：剪贴板导入、批量 Ping 出接口冲突、采集结果与历史路由转发")
}

@MainActor
private func verifyQuickEntry() {
    let app = AppDelegate()
    let fixture = Fixture()
    let wire = fixture.service
    let suite = "local.ip-switcher.quick." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set([wire.recoveryKey: fixture.manual.values], forKey: app.recoveryKey)
    app.defaults = defaults
    app.listServices = { [wire] }
    app.monitor = SwitchMonitor(ledger: fixture.ledger)
    app.presets = [Preset(serviceID: wire.id, name: "设备直连", address: "192.0.2.42", mask: "255.255.255.0", router: "")]

    let bench = app.bench
    bench.loadSampleFixturesForPreview()
    let tunnel = LocalInterfaceSnapshot(serviceName: "测试服务名称", device: "utun8", ipv4Address: "198.51.100.7",
                                        subnetMask: "255.255.255.255", router: "", isWiFi: false, isWired: false, linkActive: true)
    let down = LocalInterfaceSnapshot(serviceName: "隧道", device: "utun9", ipv4Address: "198.51.100.8",
                                      subnetMask: "", router: "", isWiFi: false, isWired: false, linkActive: false)
    bench.interfaceContext.apply(LocalNetworkContext(capturedAt: Date(), defaultExitDescription: "Wi-Fi（en0）",
                                                      defaultExitDevice: "en0", primaryIPv4: "203.0.113.9", interfaces: [tunnel, down]))
    let ping = bench.pingTopStore
    precondition(ping.addTargetsFromText("192.0.2.71\n192.0.2.72").added == 2)
    ping.togglePause(id: ping.items.last!.id)
    ping.isRunning = true
    let syntheticPackets = ping.totalSent

    var opens = 0
    app.present = { opens += 1 }
    app.configure()
    app.setCatalog([wire])
    let quick = app.quick
    func visibleViews() -> [NSView] {
        func flatten(_ view: NSView) -> [NSView] {
            guard !view.isHidden else { return [] }
            return [view] + view.subviews.flatMap(flatten)
        }
        return flatten(quick.view)
    }
    func button(_ title: String) -> NSButton? {
        visibleViews().compactMap { $0 as? NSButton }.first { $0.title == title }
    }
    func labels() -> Set<String> {
        Set(visibleViews().compactMap { ($0 as? NSTextField)?.stringValue })
    }
    precondition(labels().isSuperset(of: ["默认出口", "Wi-Fi（en0）", "IPv4 隧道", "有线网卡",
                                        "总数 6", "未测 1　暂停 1", "监控中"]))
    precondition(visibleViews().compactMap { $0 as? NSButton }.filter { $0.identifier?.rawValue.hasPrefix("utun") == true }.count == 1)
    precondition(button("恢复上次配置…") != nil && button("粘贴到批量 Ping") != nil)
    precondition(visibleViews().compactMap { $0 as? NSButton }.contains { $0.toolTip == "设置主题、应用图标和全局快捷键" })
    precondition(WorkbenchTab.diagnostics.allSatisfy { button($0.title) != nil })
    precondition(button("路径追踪　追踪中") == nil)
    let preset = quick.shortcuts[0]
    let online = button("连通 \(ping.filterCounts[.online, default: 0])")!
    let abnormal = button("异常 2")!
    precondition(quick.statusTitle(unread: true) == " 2 •")

    var copied: [String] = []
    quick.copyIPv4 = { copied.append($0) }
    button("192.0.2.30")!.performClick(nil)
    button("utun8  198.51.100.7")!.performClick(nil)
    precondition(copied == ["192.0.2.30", "198.51.100.7"])
    let wifi = Service(locationID: wire.locationID, id: "quick-wifi", name: "Wi-Fi", device: "en0",
                       enabled: true, ipv4Enabled: true,
                       config: IPv4Configuration(values: ["ConfigMethod": "DHCP"]),
                       current: IPv4Configuration(values: ["ConfigMethod": "Manual", "Addresses": ["203.0.113.9"],
                                                          "SubnetMasks": ["255.255.255.0"]]),
                       isWiFi: true, isEthernet: false)
    app.setCatalog([wire, wifi])
    precondition(app.selected?.id == wire.id && labels().contains("无线 IPv4"))
    button("en0  203.0.113.9")!.performClick(nil)
    precondition(copied.last == "203.0.113.9")
    app.setCatalog([wire])
    precondition(button("en0  203.0.113.9") == nil && !labels().contains("无线 IPv4"))

    let panel = NSWindow(), statusWindow = NSWindow(), outside = NSWindow(), child = NSWindow()
    panel.addChildWindow(child, ordered: .above)
    precondition(!AppDelegate.quickClickIsOutside(panel, panel: panel, anchor: statusWindow))
    precondition(!AppDelegate.quickClickIsOutside(child, panel: panel, anchor: statusWindow))
    precondition(!AppDelegate.quickClickIsOutside(statusWindow, panel: panel, anchor: statusWindow))
    precondition(AppDelegate.quickClickIsOutside(outside, panel: panel, anchor: statusWindow))
    precondition(AppDelegate.quickClickIsOutside(nil, panel: panel, anchor: statusWindow))
    precondition(!AppDelegate.quickClickIsOutside(outside, panel: nil, anchor: statusWindow))
    panel.removeChildWindow(child)

    var unplugged = wire
    unplugged.linkActive = false
    app.setCatalog([unplugged])
    precondition(button("192.0.2.30") != nil && labels().isSuperset(of: ["暂无 IPv4", "已配置 IPv4 · 未生效"]))
    app.setCatalog([wire])

    let running: [WorkbenchTab: String] = [.mtr: "第 3 轮", .nmap: "检测中", .joint: "检查路径中"]
    quick.updateActivity(ping, running: running)
    precondition(quick.shortcuts[0] === preset && button("异常 2") === abnormal)
    precondition(button("端口检测　检测中") != nil && button("综合诊断　检查路径中") != nil)
    if let index = CommandLine.arguments.firstIndex(of: "--previews"), index + 1 < CommandLine.arguments.count {
        let output = URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let root = quick.view
            root.appearance = NSAppearance(named: .aqua)
            root.setFrameSize(quick.preferredContentSize)
            root.layoutSubtreeIfNeeded()
            precondition((360...390).contains(root.bounds.width))
            precondition(root.bounds.contains(abnormal.convert(abnormal.bounds, to: root)))
            let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds)!
            root.cacheDisplay(in: root.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent("菜单栏速览-模拟异常.png"))
        } catch {
            preconditionFailure("菜单栏速览截图生成失败 \(error)")
        }
    }

    button("路径追踪　第 3 轮")!.performClick(nil)
    precondition(bench.selectedTabIndex == WorkbenchTab.mtr.rawValue && opens == 1)
    precondition(button("端口检测　检测中") == nil)
    ping.scopedIDs = []
    ping.searchQuery = "无关搜索"
    online.performClick(nil)
    precondition(ping.scopedIDs == nil && ping.searchQuery.isEmpty && ping.resultFilter == .online)
    precondition(!ping.filteredAndSortedItems.isEmpty && ping.filteredAndSortedItems.allSatisfy { ping.matches($0, filter: .online) })
    ping.searchQuery = "无关搜索"
    abnormal.performClick(nil)
    precondition(bench.selectedTabIndex == WorkbenchTab.pingTop.rawValue && opens == 3)
    precondition(ping.searchQuery.isEmpty && ping.abnormalOnly && ping.filteredAndSortedItems.count == 2)
    precondition(ping.totalSent == syntheticPackets)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.setString("203.0.113.73", forType: .string)
    bench.importPingTopClipboard(board)
    precondition(ping.abnormalOnly && ping.filteredAndSortedItems.count == 2)
    precondition(ping.items.last?.targetInput == "203.0.113.73" && ping.matches(ping.items.last!, filter: .review))
    ping.removeItem(id: ping.items.last!.id)
    button("网络配置")!.performClick(nil)
    precondition(bench.selectedTabIndex == WorkbenchTab.network.rawValue && opens == 4)

    ping.pauseAll()
    app.setCatalog([wire])
    precondition(labels().isSuperset(of: ["已暂停", "未测 0　暂停 6"]) && quick.statusTitle(unread: true) == " •")
    ping.removeAllTargets()
    app.setCatalog([wire])
    precondition(button("异常 0") == nil && quick.statusTitle(unread: false).isEmpty)
    quick.update(nil, presets: [], unread: false, canRestore: false)
    precondition(!preset.isEnabled && quick.shortcuts.isEmpty)
    let previousOpens = opens
    preset.performClick(nil)
    precondition(opens == previousOpens && app.monitor.report == nil)
    print("PASS 菜单栏速览：本机状态快照、复制 IPv4、异常筛选、运行状态和默认入口")
}

@MainActor
private func verifyInterfaceAliases() {
    let fixture = Fixture()
    let wire = fixture.service
    let wifi = Service(locationID: wire.locationID, id: "alias-wifi", name: "系统 Wi-Fi", device: "en0",
                       enabled: true, ipv4Enabled: true, config: fixture.original, current: fixture.original,
                       isWiFi: true, linkActive: true)
    let suite = "local.ip-switcher.aliases." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let aliases = InterfaceAliasStore(defaults: defaults)
    let bench = Workbench(aliasStore: aliases)
    let quick = QuickEntry(aliasStore: aliases)
    bench.setCatalog([wire, wifi], selected: wire, saved: [])
    bench.showCurrent(wire, matchingPreset: "测试预设")
    bench.current.stringValue += "\n原配置　\(fixture.original.summary)"
    quick.update(wire, wifiService: wifi, presets: [], unread: false, canRestore: false)

    let row = bench.interfaceRows[0]
    let wifiRow = bench.interfaceRows[1]
    let reset = row.menu!.items[1]
    precondition(row.isSelected && !wifiRow.isSelected && wifiRow.title == "Wi-Fi")
    precondition(row.menu!.items.map(\.title) == ["重命名网卡…", "恢复默认名称"] && !reset.isEnabled)
    aliases.setAlias("  现场维护口  ", for: wire.id)
    precondition(row.title == "现场维护口" && reset.isEnabled)
    precondition(bench.current.interfaceName.stringValue == row.title
                 && bench.current.stringValue.contains("匹配预设　测试预设") && bench.current.stringValue.contains("原配置"))
    precondition(containsVisibleLabel("\(wire.device) · 现场维护口", in: quick.view))
    precondition(InterfaceAliasStore(defaults: UserDefaults(suiteName: suite)!).alias(for: wire.id) == "现场维护口")
    precondition(row.service.name == wire.name && row.service.id == wire.id)

    aliases.setAlias("办公无线", for: wifi.id)
    precondition(wifiRow.title == "办公无线" && containsVisibleLabel("办公无线", in: quick.view))
    aliases.setAlias(" \n ", for: wifi.id)
    precondition(wifiRow.title == "Wi-Fi" && containsVisibleLabel("无线 IPv4", in: quick.view))
    precondition(NSApp.sendAction(reset.action!, to: reset.target, from: reset))
    precondition(row.title == wire.workbenchName && !reset.isEnabled && aliases.alias(for: wire.id) == nil)
    precondition(bench.current.interfaceName.stringValue == wire.workbenchName
                 && containsVisibleLabel("\(wire.device) · \(wire.workbenchName)", in: quick.view))
    precondition(InterfaceAliasStore(defaults: UserDefaults(suiteName: suite)!).alias(for: wire.id) == nil)
    precondition(!bench.window.isVisible && !bench.window.isKeyWindow)
    print("PASS 网卡别名持久化、清空和恢复默认，常驻行、状态卡和速览同步")
}

@MainActor
private func verifyClipboardAndTransfers() {
    let bench = Workbench()
    let ping = bench.pingTopStore
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }

    board.clearContents()
    board.setString("192.0.2.10", forType: .string)
    board.setString("192.0.2.11\t192.0.2.12\n192.0.2.13", forType: .tabularText)
    bench.importPingTopClipboard(board)
    precondition(bench.selectedTabIndex == WorkbenchTab.pingTop.rawValue && !bench.window.isVisible)
    precondition(ping.items.map(\.targetInput) == ["192.0.2.11", "192.0.2.12", "192.0.2.13"])
    precondition(!ping.isRunning && ping.totalSent == 0)

    board.clearContents()
    board.setString(" \t\n ", forType: .tabularText)
    board.setString("192.0.2.14", forType: .string)
    ping.selectedInterface = "lo0"
    ping.isRunning = true
    bench.importPingTopClipboard(board)
    precondition(ping.items.contains { $0.targetInput == "192.0.2.14" })
    precondition(ping.isRunning && ping.selectedInterface == "lo0")
    bench.sendToPingTop("192.0.2.15")
    precondition(!ping.items.contains { $0.targetInput == "192.0.2.15" } && ping.selectedInterface == "lo0")
    bench.sendToPingTop("192.0.2.15", interface: "lo0")
    precondition(ping.items.contains { $0.targetInput == "192.0.2.15" } && ping.selectedInterface == "lo0")
    ping.isRunning = false

    let existingItems = ping.items
    let sourceExits: [(String?, String)] = [(nil, "系统自动选路"), ("en8", "en8")]
    for (interface, exitLabel) in sourceExits {
        bench.selectTab(WorkbenchTab.mtr.rawValue)
        bench.sendToPingTop("192.0.2.16", interface: interface)
        precondition(bench.selectedTabIndex == WorkbenchTab.pingTop.rawValue)
        precondition(ping.items == existingItems && ping.selectedInterface == "lo0")
        let notice = "出接口冲突。批量 Ping 使用 lo0，来源页使用 \(exitLabel)"
        precondition(containsVisibleLabel(notice, in: bench.window.contentView!))
    }
    bench.sendToPingTop("192.0.2.16", interface: "lo0")
    precondition(ping.items.map(\.targetInput) == existingItems.map(\.targetInput) + ["192.0.2.16"])
    precondition(!containsVisibleLabel("出接口冲突", in: bench.window.contentView!))

    ping.removeAllTargets()
    bench.sendToPingTop("192.0.2.17")
    let automaticItems = ping.items
    precondition(automaticItems.map(\.targetInput) == ["192.0.2.17"] && ping.selectedInterface == nil)
    bench.sendToPingTop("192.0.2.18", interface: "lo0")
    precondition(ping.items == automaticItems && ping.selectedInterface == nil)
    precondition(containsVisibleLabel("批量 Ping 使用 系统自动选路，来源页使用 lo0", in: bench.window.contentView!))

    board.clearContents()
    board.setString(" \n ", forType: .string)
    precondition(!ping.importClipboard(board) && ping.statusMessage.contains("没有目标文本"))

    let mtr = bench.mtrStore
    mtr.targetInput = "-"
    mtr.selectedInterface = "lo0"
    mtr.start()
    bench.sendToMTR("192.0.2.21")
    precondition(mtr.isRunning && mtr.targetInput == "-" && mtr.selectedInterface == "lo0")
    mtr.stop()
    bench.sendToMTR("192.0.2.21")
    precondition(mtr.targetInput == "192.0.2.21" && mtr.selectedInterface == nil)
    bench.sendToMTR("192.0.2.22", interface: "lo0")
    precondition(mtr.targetInput == "192.0.2.22" && mtr.selectedInterface == "lo0")

    let nmap = bench.nmapStore
    nmap.targetInput = "127.0.0.1"
    nmap.selectedInterface = "lo0"
    nmap.startScan()
    bench.sendToNmap("192.0.2.23")
    precondition(nmap.isScanning && nmap.targetInput == "127.0.0.1" && nmap.selectedInterface == "lo0")
    nmap.stopScan()

    let joint = bench.jointStore
    joint.targetInput = "-"
    joint.selectedInterface = "lo0"
    joint.startDiagnosis()
    bench.sendToJoint("192.0.2.24")
    precondition(joint.isRunning && joint.targetInput == "-" && joint.selectedInterface == "lo0")
    joint.stopDiagnosis()
}

private func verifyDiagnosticInterfaceSnapshots() {
    let empty = IPv4Configuration(values: [:])
    let live = IPv4Configuration(values: ["Addresses": ["192.0.2.80"], "SubnetMasks": ["255.255.255.0"]])
    let duplicate = Service(locationID: "test", id: "a", name: "别名", device: "en65536",
                            enabled: true, ipv4Enabled: true, config: empty, current: empty)
    let active = Service(locationID: "test", id: "b", name: "有地址的服务", device: "en65536",
                         enabled: true, ipv4Enabled: true, config: empty, current: live)
    let expired = Service(locationID: "test", id: "old", name: "过期隧道", device: "utun65536",
                          enabled: true, ipv4Enabled: true, config: live, current: live)
    let choices = LocalNetworkContext.diagnosticInterfaces([duplicate, active, expired], defaultDevice: active.device)
    precondition(choices.first?.serviceName == active.name && choices.first?.ipv4Address == "192.0.2.80")
    precondition(Set(choices.map(\.device)).count == choices.count)
    precondition(!choices.contains { $0.device == expired.device })
}

@MainActor
private func verifyStaleSelection(_ bench: Workbench) {
    let joint = bench.jointStore
    let previous = (joint.targetInput, joint.selectedInterface, joint.errorMessage, bench.selectedTabIndex)
    defer {
        (joint.targetInput, joint.selectedInterface, joint.errorMessage) = (previous.0, previous.1, previous.2)
        bench.selectTab(previous.3)
    }
    bench.sendToJoint("192.0.2.25", interface: "utun65536")
    precondition(joint.selectedInterface == "utun65536" && !joint.isRunning)
    precondition(containsVisibleLabel("请重新选择出接口", in: bench.window.contentView!))
    bench.sendToJoint("192.0.2.25")
    precondition(joint.selectedInterface == nil && !containsVisibleLabel("请重新选择出接口", in: bench.window.contentView!))
}

@MainActor
private func verifyResultTransfers(_ bench: Workbench) {
    let joint = bench.jointStore
    let snapshot = joint.snapshot!
    joint.targetInput = "192.0.2.30"
    joint.selectedInterface = "lo0"
    bench.makeJointView().onSendToNmap(joint.targetInput)
    precondition(bench.nmapStore.targetInput == snapshot.targetInput
                 && bench.nmapStore.selectedInterface == snapshot.interface)

    let mtr = bench.mtrStore
    let nmap = bench.nmapStore
    let hopIP = mtr.hops.first!.ip!
    let sampledTargetIP = mtr.hops.last!.ip!
    let samplingInterface = mtr.samplingInterface!
    precondition(mtr.resolvedIP == sampledTargetIP && samplingInterface != "lo0")

    let mtrView = bench.makeMTRView()
    mtr.selectedInterface = "lo0"
    mtr.targetInput = "  "
    nmap.targetInput = "192.0.2.77"
    mtrView.sendHeaderTarget(to: .nmap)
    precondition(nmap.targetInput == "192.0.2.77",
                 "页头清空后不能将上次采样 IP 发送至当前接口")
    mtr.targetInput = sampledTargetIP
    mtrView.sendHeaderTarget(to: .nmap)
    precondition(nmap.targetInput == sampledTargetIP && nmap.selectedInterface == "lo0",
                 "页头目标与采样终点同 IP 时应使用当前出接口")

    for resultIP in [hopIP, sampledTargetIP] {
        let sendHop = mtrView.hopTransferAction(for: resultIP)
        sendHop(.nmap)
        precondition(nmap.targetInput == resultIP && nmap.selectedInterface == samplingInterface,
                     "跳点转发应使用采样出接口")
    }

    mtr.clear()
    let sendAutomaticHop = mtrView.hopTransferAction(for: hopIP)
    sendAutomaticHop(.nmap)
    precondition(nmap.targetInput == hopIP && nmap.selectedInterface == nil, "自动选路采样应传递 nil")
}

@MainActor
private func verifyHistoryRouteTransfers() {
    let fixture = Fixture()
    let router = "192.0.2.254"
    let service = fixture.make(IPv4Configuration(values: fixture.original.values.merging(["Router": router]) { _, new in new }))
    let domain = "local.ip-switcher.test.history." + UUID().uuidString
    let defaults = UserDefaults(suiteName: domain)!
    defer { defaults.removePersistentDomain(forName: domain) }

    let app = AppDelegate()
    app.defaults = defaults
    app.monitor = SwitchMonitor(authorize: { _ in fatalError("历史转发无需授权") }, ledger: fixture.ledger)
    app.configure()
    app.setCatalog([service])
    let bench = app.bench

    func openHistoryAndSend(to tab: WorkbenchTab) {
        bench.selectTab(WorkbenchTab.network.rawValue)
        bench.recent()
        bench.onQuickTransferToTab(tab.rawValue)
    }

    let host = try! RouteIntent("198.51.100.30", "192.0.2.1", service)
    precondition(app.monitor.prepare(ChangePlan(service: service, target: service.config, route: .add(host))))
    app.monitor.cancelDraft()
    openHistoryAndSend(to: .mtr)
    precondition(bench.mtrStore.targetInput == "198.51.100.30" && bench.mtrStore.selectedInterface == service.device)
    openHistoryAndSend(to: .pingTop)
    precondition(bench.pingTopStore.items.map(\.targetInput) == ["198.51.100.30"])

    let subnet = try! RouteIntent("203.0.113.0/24", "192.0.2.1", service)
    precondition(app.monitor.prepare(ChangePlan(service: service, target: service.config, route: .add(subnet))))
    openHistoryAndSend(to: .mtr)
    precondition(bench.selectedTabIndex == WorkbenchTab.network.rawValue &&
                 bench.mtrStore.targetInput == "198.51.100.30" && bench.note.stringValue.contains("已取消发送"),
                 "历史页丢失原方案后应拦截转发，避免误用其他草稿或当前网关")
    app.monitor.cancelDraft()
    openHistoryAndSend(to: .nmap)
    precondition(bench.nmapStore.targetInput == subnet.prefix.text && bench.nmapStore.selectedInterface == service.device)
    openHistoryAndSend(to: .mtr)
    precondition(bench.selectedTabIndex == WorkbenchTab.network.rawValue && bench.note.stringValue.contains(subnet.prefix.text))
}

@MainActor
private func containsVisibleLabel(_ text: String, in view: NSView) -> Bool {
    guard !view.isHidden else { return false }
    if let label = view as? NSTextField, label.stringValue.contains(text) { return true }
    return view.subviews.contains { containsVisibleLabel(text, in: $0) }
}

@MainActor
private func verifyNetworkKeyboard(wire: Service, wifi: Service, saved: Preset, fixture: Fixture) {
    let app = AppDelegate()
    let suite = "local.ip-switcher.layout.keyboard." + UUID().uuidString
    app.defaults = UserDefaults(suiteName: suite)!
    defer { app.defaults.removePersistentDomain(forName: suite) }
    app.presets = [saved]
    app.listServices = { [wire, wifi] }
    app.monitor = SwitchMonitor(authorize: { _ in fatalError("键盘测试不应请求系统授权") },
                                ledger: fixture.ledger, route: { .unknown })
    var wifiConfirmations = 0
    app.confirmWiFiChange = { _ in wifiConfirmations += 1; return false }
    app.configure()
    app.setCatalog(app.listServices())

    let bench = app.bench
    let window = bench.window
    let root = window.contentView!
    let clip = bench.current.enclosingScrollView!.contentView
    window.setContentSize(window.contentMinSize)
    precondition(!window.isVisible && !window.isKeyWindow && root.bounds.size == window.contentMinSize)

    func key(_ text: String, _ code: Int, shift: Bool = false, repeatKey: Bool = false) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? .shift : [],
                                     timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                     characters: text, charactersIgnoringModifiers: shift ? "\t" : text,
                                     isARepeat: repeatKey, keyCode: UInt16(code))!
        window.sendEvent(event)
    }
    func expectFocus(_ control: NSControl) {
        let responder = window.firstResponder
        let name = control.accessibilityLabel() ?? (control as? NSButton)?.title ?? String(describing: type(of: control))
        precondition(responder === control || control.currentEditor().map { $0 === responder } == true,
                     "应聚焦 \(name)，实际为 \(String(describing: responder))")
        let viewport = control.enclosingScrollView?.contentView ?? root
        precondition(control.window === window && control.isEnabled && !control.isHiddenOrHasHiddenAncestor
                     && viewport.bounds.insetBy(dx: -1, dy: -1).contains(control.convert(control.bounds, to: viewport)),
                     "键盘聚焦后应完整显示 \(name)")
    }
    func tab(_ control: NSControl, backwards: Bool = false) {
        key(backwards ? "\u{19}" : "\t", kVK_Tab, shift: backwards)
        expectFocus(control)
    }

    let preset = bench.presets.arrangedSubviews.first as! NSButton
    let sendTo = bench.refreshButton.superview!.subviews.first { $0 is NSPopUpButton } as! NSPopUpButton
    let wireRow = bench.interfaceRows[0]
    let wifiRow = bench.interfaceRows[1]
    let manual: [NSControl] = [bench.address, bench.mask, bench.gateway, bench.saveName]
    let wiredFields = manual + [bench.destination, bench.nextHop]
    bench.fill(fixture.manual)
    bench.current.stringValue += String(repeating: "\n离线网卡状态", count: 12)
    root.layoutSubtreeIfNeeded()
    precondition(!clip.bounds.intersects(bench.primary.convert(bench.primary.bounds, to: clip)))
    precondition(window.makeFirstResponder(wireRow))
    let editorOrder: [NSControl] = [wifiRow, preset, bench.newButton, bench.refreshButton, bench.copyParameters, sendTo]
        + bench.mode.segments + wiredFields + [bench.primary]
    for control in editorOrder { tab(control) }
    let previewOffset = clip.bounds.minY
    precondition(previewOffset > 0, "Tab 到预览时应滚动表单")
    for control in editorOrder.dropLast().reversed() { tab(control, backwards: true) }
    precondition(clip.bounds.minY < previewOffset, "Shift-Tab 返回上方输入时应向上滚动")
    for control in editorOrder.dropFirst() { tab(control) }
    tab(bench.details)
    tab(wireRow)
    tab(bench.details, backwards: true)
    key(" ", kVK_Space)
    precondition(bench.details.state == .on)
    bench.detailText.stringValue = String(repeating: "离线测试状态\n", count: 32)
    tab(bench.probeButton)
    tab(bench.copyButton)
    tab(bench.probeButton, backwards: true)
    tab(bench.details, backwards: true)
    tab(bench.primary, backwards: true)

    key(" ", kVK_Space)
    guard let firstDraft = app.monitor.report, firstDraft.phase == .draft else { fatalError("预览应生成草稿") }
    expectFocus(bench.adjust)
    precondition(clip.bounds.minY <= 1)
    tab(bench.copyButton, backwards: true)
    precondition(clip.bounds.minY > 0, "Shift-Tab 应滚到固定操作栏之前的详细信息")
    key("\r", kVK_Return)
    precondition(app.monitor.report?.id == firstDraft.id && app.monitor.report?.phase == .draft)
    tab(bench.adjust)
    tab(bench.secondary)
    tab(bench.primary)
    key("\r", kVK_Return, repeatKey: true)
    precondition(app.monitor.report?.phase == .draft, "重复回车不能提交草稿")
    tab(wireRow)
    tab(bench.primary, backwards: true)
    tab(bench.secondary, backwards: true)
    tab(bench.adjust, backwards: true)
    key("\r", kVK_Return)

    expectFocus(bench.mode.segments[0])
    precondition(clip.bounds.minY <= 1 && bench.address.stringValue == fixture.manual.address)
    key("\u{F703}", kVK_RightArrow)
    expectFocus(bench.mode.segments[1])
    precondition(bench.mode.selectedSegment == 1 && bench.address.isHiddenOrHasHiddenAncestor)
    key("\u{F702}", kVK_LeftArrow)
    expectFocus(bench.mode.segments[0])
    precondition(bench.mode.selectedSegment == 0 && bench.address.stringValue == fixture.manual.address)
    for control in [bench.mode.segments[1]] + wiredFields + [bench.primary, bench.details] { tab(control) }
    tab(bench.primary, backwards: true)
    key(" ", kVK_Space)
    expectFocus(bench.adjust)
    precondition(app.monitor.report?.phase == .draft && app.monitor.report?.id != firstDraft.id)
    tab(bench.copyButton, backwards: true)
    tab(bench.adjust)
    tab(bench.secondary)
    key("\r", kVK_Return)
    precondition(app.monitor.report?.phase == .cancelled)
    expectFocus(bench.primary)

    wifiRow.performClick(nil)
    expectFocus(bench.mode.segments[0])
    precondition(app.selected?.recoveryKey == wifi.recoveryKey && wifiRow.isSelected && !wireRow.isSelected)
    bench.fill(fixture.manual)
    for control in [bench.mode.segments[1]] + manual + [bench.primary] { tab(control) }
    key(" ", kVK_Space)
    expectFocus(bench.adjust)
    tab(bench.secondary)
    tab(bench.primary)
    key("\r", kVK_Return)
    precondition(wifiConfirmations == 1 && app.monitor.report?.phase == .draft,
                 "只有明确选择确认才进入 Wi-Fi 二次确认，拒绝后保留草稿")
    expectFocus(bench.primary)
    tab(bench.secondary, backwards: true)
    key(" ", kVK_Space)
    precondition(wifiConfirmations == 1 && app.monitor.report?.phase == .cancelled)

    tab(bench.copyButton, backwards: true)
    tab(bench.probeButton, backwards: true)
    key(" ", kVK_Space)
    precondition(app.monitor.report?.plan.probe == true && bench.adjust.isHiddenOrHasHiddenAncestor)
    expectFocus(bench.secondary)
    tab(bench.primary)
    tab(bench.secondary, backwards: true)
    key("\r", kVK_Return)
    precondition(app.monitor.report?.phase == .cancelled && !window.isVisible)
    print("PASS 隐藏最小窗口的实际 Tab／Shift-Tab、双向滚动、预览调整往返、键盘确认与取消")
}

@MainActor
func checkShellLayouts(output: URL?) throws {
    let suite = "local.ip-switcher.layout.aliases." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let aliases = InterfaceAliasStore(defaults: defaults)
    let bench = Workbench(aliasStore: aliases)
    let fixture = Fixture()
    let wire = Service(locationID: fixture.service.locationID, id: fixture.service.id, name: "以太网转换器",
                       device: "en3", enabled: true, ipv4Enabled: true, config: fixture.original,
                       current: fixture.original, linkActive: true, isEthernet: true)
    let wifi = Service(locationID: wire.locationID, id: "wifi", name: "Wi-Fi", device: "en0",
                       enabled: true, ipv4Enabled: true, config: fixture.original, current: fixture.original,
                       isWiFi: true, linkActive: true)
    let saved = Preset(serviceID: wire.id, name: "交换机维护", address: fixture.manual.address,
                       mask: fixture.manual.mask, router: "")
    let window = bench.window
    let root = window.contentView!
    let scroll = bench.current.enclosingScrollView!
    let sidebar = bench.interfaceList.enclosingScrollView!
    let main = scroll.superview!
    let formView = scroll.documentView!.subviews[0]
    let footer = bench.note.superview!
    let narrowSize = NSSize(width: 676, height: 520)
    precondition(window.contentMinSize == narrowSize
                 && window.styleMask == [.titled, .closable, .resizable, .miniaturizable])
    bench.interfaceContext.apply(LocalNetworkContext(capturedAt: Date(), defaultExitDescription: "Wi-Fi（en0）",
                                                      defaultExitDevice: "en0", primaryIPv4: "203.0.113.9", interfaces: []))
    var primaryActions = 0
    bench.action = { primaryActions += 1 }
    let returnKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                     timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                     characters: "\r", charactersIgnoringModifiers: "\r",
                                     isARepeat: false, keyCode: UInt16(kVK_Return))!

    func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: root) }

    func verifyReturn() {
        let count = primaryActions
        precondition(root.performKeyEquivalent(with: returnKey) && primaryActions == count + 1,
                     "回车应触发当前页面的主操作")
    }

    func edit(_ service: Service) {
        bench.setCatalog([service.wired ? service : wire, service.isWiFi ? service : wifi],
                         selected: service, saved: service.wired ? [saved] : [])
        bench.showCurrent(service, matchingPreset: service.wired ? saved.name : nil,
                          managedRoute: service.wired ? "内核回读一致" : "无受管路由")
        bench.fill(fixture.manual)
        bench.saveName.stringValue = service.wired ? saved.name : ""
        bench.destination.stringValue = service.wired ? "198.51.100.0/24" : ""
        bench.nextHop.stringValue = service.wired ? "192.0.2.1" : ""
        bench.showNote("")
        bench.state(editing: true, busy: false, primary: "预览方案", back: false)
    }

    func verifyEditor(lastField: NSTextField, size: NSSize) {
        root.layoutSubtreeIfNeeded()
        let form = frame(formView)
        let mainFrame = frame(main)
        let viewport = frame(scroll.contentView)
        let sidebarContents = frame(sidebar.documentView!.subviews[0])
        let button = frame(bench.primary)
        let field = frame(lastField)
        precondition(root.bounds.size == size, "外壳约束改变了窗口尺寸")
        precondition(abs(frame(sidebar).width - 232) <= 1 && abs(form.maxY - sidebarContents.maxY) <= 1,
                     "侧栏应为 232 点，表单与侧栏内容的上沿应对齐")
        let groups = (sidebar.documentView!.subviews[0] as! NSStackView).arrangedSubviews
        let groupTitles = groups.compactMap { ($0 as? NSStackView)?.arrangedSubviews.first as? NSTextField }
        precondition(groupTitles.map(\.stringValue) == ["网络接口", "预设", "历史与恢复"]
                     && groupTitles.allSatisfy { $0.font == .systemFont(ofSize: 12, weight: .semibold) })
        precondition(bench.interfaceRows.count == 2 && bench.interfaceRows.filter(\.isSelected).count == 1)
        for row in bench.interfaceRows {
            precondition(row.font == .systemFont(ofSize: 13, weight: .medium) && abs(row.bounds.height - 42) <= 1
                         && frame(sidebar.contentView).contains(frame(row)), "网卡应同时显示在侧栏内")
        }
        let rows = [bench.newButton, bench.history, bench.restoreButton, bench.routeUndo]
            + bench.presets.arrangedSubviews.compactMap { $0 as? NSButton }
        for row in rows {
            precondition(row.font?.pointSize == 13.5 && abs(row.bounds.height - 32) <= 1
                         && row.intrinsicContentSize.width <= row.bounds.width + 1
                         && frame(sidebar.contentView).contains(frame(row)),
                         "侧栏「\(row.title)」字号 \(row.font?.pointSize ?? 0)，固有尺寸 \(row.intrinsicContentSize)，位置 \(frame(row))，控件 \(row.bounds)，侧栏 \(frame(sidebar.contentView))")
        }
        precondition(!bench.restoreButton.title.hasSuffix("…") && !bench.routeUndo.title.hasSuffix("…"))
        precondition(abs(form.midX - mainFrame.midX) <= 2, "表单应在右侧主区水平居中")
        precondition(frame(bench.current).width > 0 && viewport.contains(frame(bench.current))
                     && viewport.contains(frame(bench.current.interfaceName))
                     && viewport.contains(frame(bench.current.runtime)), "状态概览应完整显示在正文区内")
        let overviewControls = [bench.current.deviceName, bench.current.configurationMode, bench.current.subnet,
                                bench.current.router, bench.current.defaultExit, bench.current.managedRoute] as [NSView]
            + [bench.refreshButton, bench.copyParameters]
        precondition(overviewControls.allSatisfy { viewport.contains(frame($0)) && frame($0).width > 0 })
        let metrics = [bench.current.runtime, bench.current.subnet, bench.current.router, bench.current.defaultExit]
        for (left, right) in zip(metrics, metrics.dropFirst()) {
            precondition(frame(left).maxX <= frame(right).minX && abs(frame(left).width - frame(right).width) <= 1,
                         "网络状态应保持四栏等宽且不重叠")
        }
        precondition(bench.current.runtime.font?.pointSize == (size == narrowSize ? 10.5 : 16))
        precondition(abs(frame(bench.address).minX - form.minX - 20) <= 1
                     && abs(form.maxX - frame(bench.mask).maxX - 20) <= 1,
                     "输入列应与卡片内边距对齐：\(form)，\(frame(bench.address))，\(frame(bench.mask))")
        if size == narrowSize {
            precondition(abs(form.minX - mainFrame.minX - 22) <= 1 && abs(mainFrame.maxX - form.maxX - 22) <= 1
                         && form.minX >= viewport.minX && form.maxX <= viewport.maxX
                         && bench.address.frame.width >= 170 && bench.mask.frame.width >= 170,
                         "窄窗表单应贴近两侧留白并完整显示双列字段")
        } else {
            precondition(abs(form.width - min(850, mainFrame.width - 44)) <= 1, "宽窗表单上限为 850 点")
        }
        precondition(bench.primary.enclosingScrollView === scroll
                     && (8...38).contains(field.minY - button.maxY) && abs(button.maxX - form.maxX) <= 1,
                     "预览按钮应在最后一组字段下方，并与表单右侧对齐")
        precondition(viewport.contains(button), "常规表单的预览按钮应在可视区")
        precondition(bench.primary.keyEquivalent == "\r" && bench.address.nextKeyView === bench.mask
                     && bench.primary.nextKeyView === bench.details, "编辑态预览按钮应排在详细信息之前")
        verifyReturn()
    }

    func save(_ filename: String) throws {
        if let output { try capture(root, at: output.appendingPathComponent(filename)) }
    }

    let sizes: [(NSSize, String)] = [
        (NSSize(width: 1440, height: 900), "1440x900"),
        (NSSize(width: 1080, height: 720), "1080x720"),
        (narrowSize, "676x520")
    ]
    for (size, suffix) in sizes {
        window.setContentSize(size)
        window.appearance = NSAppearance(named: .aqua)
        edit(wire)
        verifyEditor(lastField: bench.nextHop, size: size)
        let row = bench.interfaceRows[0]
        precondition(row.isSelected && row.title == "有线 · 以太网转换器" && row.subtitle == "en3 · \(wire.current.address)"
                     && bench.current.interfaceName.stringValue == row.title && bench.current.deviceName.stringValue == "en3"
                     && bench.current.runtime.stringValue == wire.current.address
                     && bench.current.subnet.stringValue == wire.current.mask
                     && bench.current.router.stringValue == "—"
                     && bench.current.defaultExit.stringValue == "Wi-Fi（en0）" && bench.current.managedRoute.stringValue == "内核回读一致"
                     && bench.current.configurationMode.stringValue == "手动"
                     && bench.current.evidence.stringValue.contains("匹配预设　\(saved.name)"))
        try save("有线表单-\(suffix).png")
        edit(wifi)
        verifyEditor(lastField: bench.saveName, size: size)
        try save("Wi-Fi表单-\(suffix).png")

        edit(wire)
        let plan = try RouteIntent(bench.destination.stringValue, bench.nextHop.stringValue, wire)
        bench.targetText.stringValue = fixture.manual.summary
        bench.preview.stringValue = RouteChange.add(plan).detail
        bench.state(editing: false, busy: false, primary: "确认并授权", back: true, review: "变更预览", canAdjust: true)
        root.layoutSubtreeIfNeeded()
        precondition(bench.primary.enclosingScrollView == nil && bench.preview.enclosingScrollView === scroll)
        let form = frame(formView)
        let reviewActions = frame(footer.superview!)
        precondition(abs(reviewActions.minX - form.minX) <= 1 && abs(reviewActions.maxX - form.maxX) <= 1,
                     "底部固定操作栏应与表单两侧对齐")
        for button in [bench.adjust, bench.secondary, bench.primary] {
            precondition(!button.isHiddenOrHasHiddenAncestor && root.bounds.contains(frame(button))
                         && button.fittingSize.width <= button.bounds.width + 1, "确认页操作按钮应完整可见")
        }
        let count = primaryActions
        precondition(bench.adjust.nextKeyView === bench.secondary && bench.secondary.nextKeyView === bench.primary
                     && bench.primary.nextKeyView === bench.interfaceRows[0], "固定操作栏重新挂载后应完成双向焦点链")
        precondition(!root.performKeyEquivalent(with: returnKey) && primaryActions == count,
                     "预览页的回车只应触发已聚焦的操作")
        try save("变更预览-\(suffix).png")
    }

    window.appearance = NSAppearance(named: .darkAqua)
    edit(wire)
    verifyEditor(lastField: bench.nextHop, size: window.contentMinSize)
    try save("有线表单-676x520-深色.png")
    let longAlias = String(repeating: "现场远程维护网卡", count: 8)
    aliases.setAlias(longAlias, for: wire.id)
    verifyEditor(lastField: bench.nextHop, size: narrowSize)
    precondition(bench.current.interfaceName.toolTip == longAlias && bench.interfaceRows[0].toolTip?.hasPrefix(longAlias) == true)
    aliases.setAlias("", for: wire.id)
    var disconnected = wire
    disconnected.linkActive = false
    edit(disconnected)
    verifyEditor(lastField: bench.nextHop, size: narrowSize)
    precondition(bench.current.stringValue.contains("运行 IPv4　链路断开")
                 && bench.interfaceRows[0].subtitle == "en3 · 链路断开"
                 && bench.current.runtime.stringValue == "链路断开" && bench.current.subnet.stringValue == "—"
                 && containsVisibleLabel("静态 IPv4 未生效", in: bench.current)
                 && containsVisibleLabel("匹配预设　\(saved.name)", in: bench.current))
    try save("有线断线未生效-676x520-深色.png")
    disconnected.devicePresent = false
    bench.showCurrent(disconnected, matchingPreset: saved.name)
    precondition(bench.current.runtime.stringValue == "设备未接入"
                 && bench.current.managedRoute.stringValue == "路由尚未核对")
    bench.showCurrent(nil, matchingPreset: nil)
    precondition(bench.current.stringValue == "请选择有线网卡或 Wi-Fi。"
                 && bench.current.runtime.isHiddenOrHasHiddenAncestor && bench.current.configurationMode.isHiddenOrHasHiddenAncestor)
    bench.current.stringValue = "历史网卡"
    bench.current.stringValue += "\n原配置　\(fixture.original.summary)"
    precondition(containsVisibleLabel("原配置", in: bench.current), "历史场景应继续显示通过原接口附加的证据")
    edit(wire)
    bench.detailText.stringValue = String(repeating: "离线测试状态\n", count: 24)
    bench.details.performClick(nil)
    root.layoutSubtreeIfNeeded()
    let document = scroll.documentView!
    precondition(bench.details.state == .on && document.bounds.height > scroll.contentView.bounds.height)
    document.scroll(NSPoint(x: 0, y: document.bounds.height - scroll.contentView.bounds.height))
    precondition(scroll.contentView.bounds.minY > 0 && !bench.probeButton.visibleRect.isEmpty,
                 "窄窗应能滚动到验证授权和详细信息")
    try save("详细信息-676x520-深色.png")
    bench.details.performClick(nil)
    precondition(bench.details.state == .off && bench.probeButton.isHiddenOrHasHiddenAncestor)

    bench.timeline.stringValue = "已核对\n系统配置\t\(fixture.manual.summary)"
    bench.state(editing: false, busy: false, primary: "预览恢复", back: false, review: "最近一次结果", showsTimeline: true)
    root.layoutSubtreeIfNeeded()
    precondition(bench.primary.enclosingScrollView == nil && bench.timeline.enclosingScrollView === scroll
                 && abs(scroll.contentView.bounds.minY) <= 1, "结果页应从顶部开始，恢复操作应保持可见")
    let extra = (10...25).map { index in
        Service(locationID: wire.locationID, id: "adapter-\(index)", name: "额外网卡 \(index)", device: "en\(index)",
                enabled: true, ipv4Enabled: true, config: fixture.original, current: fixture.original, isEthernet: true)
    }
    bench.setCatalog([wire, wifi] + extra, selected: wire, saved: [saved])
    root.layoutSubtreeIfNeeded()
    let last = bench.interfaceRows.last!
    var selectedKey: String?
    bench.onDevice = { selectedKey = $0 }
    last.scrollToVisible(last.bounds)
    last.performClick(nil)
    precondition(sidebar.contentView.bounds.minY > 0 && frame(sidebar.contentView).contains(frame(last))
                 && selectedKey == extra.last?.recoveryKey, "较长的网卡列表应能滚动并选择尾部网卡")
    print("PASS 网络配置宽窄布局、表单预览位置、固定确认与恢复操作、滚动及按键顺序")
    verifyNetworkKeyboard(wire: fixture.service, wifi: wifi, saved: saved, fixture: fixture)
}
