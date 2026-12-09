import AppKit

@MainActor
func runWorkbenchShellTests() {
    let preview = Workbench()
    preview.loadSampleFixturesForPreview()
    verifyClipboardAndTransfers()
    verifyDiagnosticInterfaceSnapshots()
    verifyStaleSelection(preview)
    verifyQuickEntry()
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
                                        "总数 6", "正常 2", "未测 1　暂停 1", "监控中"]))
    precondition(visibleViews().compactMap { $0 as? NSButton }.filter { $0.identifier?.rawValue.hasPrefix("utun") == true }.count == 1)
    precondition(button("恢复上次配置…") != nil && button("粘贴到批量 Ping") != nil)
    precondition(visibleViews().compactMap { $0 as? NSButton }.contains { $0.toolTip == "设置主题和全局快捷键" })
    precondition(WorkbenchTab.diagnostics.allSatisfy { button($0.title) != nil })
    precondition(button("路径追踪　追踪中") == nil)
    let preset = quick.shortcuts[0]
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
    ping.searchQuery = "无关搜索"
    abnormal.performClick(nil)
    precondition(bench.selectedTabIndex == WorkbenchTab.pingTop.rawValue && opens == 2)
    precondition(ping.searchQuery.isEmpty && ping.abnormalOnly && ping.filteredAndSortedItems.count == 2)
    precondition(ping.totalSent == syntheticPackets)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.setString("203.0.113.73", forType: .string)
    bench.importPingTopClipboard(board)
    precondition(!ping.abnormalOnly && ping.filteredAndSortedItems.contains { $0.targetInput == "203.0.113.73" })
    ping.removeItem(id: ping.items.last!.id)
    button("网络配置")!.performClick(nil)
    precondition(bench.selectedTabIndex == WorkbenchTab.network.rawValue && opens == 3)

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
func checkShellLayouts(_ bench: Workbench, output: URL) throws {
    let window = bench.window
    let root = window.contentView!
    let previousSize = root.bounds.size
    let previousAppearance = window.appearance
    defer {
        window.setContentSize(previousSize)
        window.appearance = previousAppearance
    }
    let previews: [(String, NSSize, NSAppearance.Name)] = [
        ("有线表单-窄窗-浅色.png", window.contentMinSize, .aqua),
        ("有线表单-窄窗-深色.png", window.contentMinSize, .darkAqua),
        ("有线表单-宽窗-深色.png", NSSize(width: 1320, height: 720), .darkAqua)
    ]
    for (filename, size, appearance) in previews {
        window.setContentSize(size)
        window.appearance = NSAppearance(named: appearance)
        root.layoutSubtreeIfNeeded()
        precondition(root.bounds.size == size, "外壳约束改变了窗口宽度")
        precondition((170...290).contains(bench.address.frame.width))
        precondition(root.bounds.contains(bench.primary.convert(bench.primary.bounds, to: root)))
        let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds)!
        root.cacheDisplay(in: root.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(filename))
    }
}
