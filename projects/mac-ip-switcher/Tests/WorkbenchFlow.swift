import AppKit
import Security

@MainActor func waitFor(_ reason: @autoclosure () -> String, _ condition: () -> Bool) async {
    let deadline = ProcessInfo.processInfo.systemUptime + 5
    while !condition() {
        guard ProcessInfo.processInfo.systemUptime < deadline else { fatalError(reason()) }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
}

@MainActor private final class QuickPopoverTransition: NSObject, NSPopoverDelegate {
    private(set) var isOpen = false

    func popoverDidShow(_ notification: Notification) { isOpen = true }
    func popoverDidClose(_ notification: Notification) { isOpen = false }
}

@MainActor private func waitForStatusButton(_ status: NSStatusItem) async -> NSStatusBarButton {
    await waitFor(
        "状态栏按钮未完成布局（应用活跃=\(NSApp.isActive)，状态项可见=\(status.isVisible)，"
            + "按钮可见区=\(status.button?.visibleRect ?? .zero)，窗口位置=\(status.button?.window?.frame ?? .zero)）"
    ) {
        guard NSApp.isActive, status.isVisible, let button = status.button, !button.isHiddenOrHasHiddenAncestor,
              let window = button.window, window.isVisible else { return false }
        // 状态栏窗口可能已存在，但按钮在菜单栏完成布局前无法作为弹层锚点。
        let visibleBounds = button.bounds.intersection(button.visibleRect)
        guard !visibleBounds.isEmpty else { return false }
        let screenRect = window.convertToScreen(button.convert(visibleBounds, to: nil))
        return NSScreen.screens.contains { $0.frame.intersects(screenRect) }
    }
    return status.button!
}

@MainActor private func waitForWorkbenchKey(_ window: NSWindow, after action: String) async {
    await waitFor(
        "\(action)后工作台未获得键盘焦点（应用活跃=\(NSApp.isActive)，窗口可见=\(window.isVisible)，"
            + "当前键盘窗口=\(NSApp.keyWindow?.title ?? "无")）"
    ) {
        NSApp.isActive && window.isVisible && window.isKeyWindow && NSApp.keyWindow === window
    }
}

@MainActor func capture(_ view: NSView, at url: URL) throws {
    view.layoutSubtreeIfNeeded()
    let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
    view.cacheDisplay(in: view.bounds, to: bitmap)
    let image = NSImage(size: view.bounds.size)
    image.lockFocus()
    view.effectiveAppearance.performAsCurrentDrawingAppearance {
        let dark = view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        NSColor(calibratedWhite: dark ? 0.13 : 0.965, alpha: 1).setFill(); view.bounds.fill()
        let contents = NSImage(size: view.bounds.size); contents.addRepresentation(bitmap)
        contents.draw(in: view.bounds, from: .zero, operation: .sourceOver, fraction: 1)
    }
    image.unlockFocus()
    let png = NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!
    try png.write(to: url)
}

@MainActor private func settleAndCapture(_ window: NSWindow, at url: URL) async throws {
    for _ in 0..<3 {
        window.contentView?.layoutSubtreeIfNeeded()
        try? await Task.sleep(nanoseconds: 80_000_000)
    }
    window.contentView?.layoutSubtreeIfNeeded()
    try capture(window.contentView!, at: url)
}

@MainActor private func capturePingTopSpreadsheetPreviews(_ bench: Workbench, in output: URL) async throws {
    let store = bench.pingTopStore
    store.removeAllTargets()
    let targets = pingTopSpreadsheetRows.flatMap { $0 }
    let imported = store.addTargetsFromText(targets.joined(separator: "\n"))
    precondition(imported.added == 64 && imported.rejected.isEmpty && store.items.map(\.targetInput) == targets,
                 "PingTop 预览需要 64 个独立目标")
    precondition(!store.isRunning && !store.isScanningCIDR && store.totalSent == 0, "PingTop 预览仅展示静态导入")

    bench.selectTab(1)
    let window = bench.window
    let variants: [(NSSize, NSAppearance.Name, String)] = [
        (window.contentMinSize, .darkAqua, "工作台-PingTop-64目标-窄屏深色.png"),
        (NSSize(width: 1280, height: 760), .aqua, "工作台-PingTop-64目标-宽屏浅色.png")
    ]
    for (size, appearance, filename) in variants {
        window.appearance = NSAppearance(named: appearance)
        window.setContentSize(size)
        try await settleAndCapture(window, at: output.appendingPathComponent(filename))
    }
}

@MainActor private func testMTRRoundInput() {
    let store = MTRStore()
    let ui = MTRPageState()
    // A rejected host keeps this test offline even if a start guard regresses.
    store.targetInput = "bad@host"
    let preview = ui.equivalentCommand(for: store)
    precondition(store.roundLimit == 100 && ui.roundMode(for: store.roundLimit) == .hundred)
    precondition(preview.hasPrefix("/usr/sbin/traceroute "))

    ui.setRoundMode(.continuous, store: store)
    precondition(store.roundLimit == nil && ui.roundMode(for: store.roundLimit) == .continuous)
    ui.setRoundMode(.custom, store: store)
    precondition(ui.roundText(for: store.roundLimit) == "100" && ui.roundMode(for: store.roundLimit) == .custom)

    for (text, count) in [("1", 1), ("100", 100), (" 1000 ", 1000)] {
        ui.setRoundText(text, store: store)
        precondition(store.roundLimit == count && ui.roundMode(for: store.roundLimit) == .custom)
        precondition(ui.roundText(for: store.roundLimit) == text && !ui.hasInvalidRounds(for: store.roundLimit))
        precondition(ui.equivalentCommand(for: store) == preview, "原生发现命令不受采样轮数影响")
    }
    for text in ["", "0", "1001", "2.5", "-1", "1x", "999999999999999999999"] {
        ui.setRoundText(text, store: store)
        ui.startTracing(store)
        precondition(ui.roundText(for: store.roundLimit) == text && ui.hasInvalidRounds(for: store.roundLimit))
        precondition(store.roundLimit == 1000 && !store.isRunning && ui.equivalentCommand(for: store).isEmpty)
    }

    ui.setRoundText("37", store: store)
    ui.startTracing(store)
    precondition(store.isRunning && store.roundLimit == 37)
    ui.setRoundMode(.continuous, store: store)
    ui.setRoundText("1", store: store)
    precondition(store.roundLimit == 37 && ui.roundText(for: store.roundLimit) == "37", "运行期间轮数应锁定")
    store.stop()
    ui.setRoundMode(.hundred, store: store)
    precondition(store.roundLimit == 100 && ui.roundMode(for: store.roundLimit) == .hundred)

    let completed = MTRStore.sampleFixture()
    let completedUI = MTRPageState()
    completedUI.setRoundMode(.custom, store: completed)
    completedUI.setRoundText("", store: completed)
    precondition(!completedUI.equivalentCommand(for: completed).isEmpty
                 && completedUI.equivalentCommand(for: completed) == completed.samplingCommand,
                 "已采样命令应继续可复核")
    print("PASS 路径追踪默认和持续模式、自定义轮数校验、运行锁定及命令预览")
}

@MainActor func workbenchFlow() async throws {
    let args = CommandLine.arguments
    let native = args.contains("--native")
    testMTRRoundInput()
    testPingTopClipboardImport()
    runWorkbenchShellTests()
    let output = try workbenchPreviewDirectory()
    try checkShellLayouts(output: args.contains("--shell-checks") ? output : nil)
    let domain = "local.ip-switcher.test." + UUID().uuidString
    let prefs = UserDefaults(suiteName: domain)!
    let f = Fixture()
    defer {
        prefs.removePersistentDomain(forName: domain)
        try? FileManager.default.removeItem(at: f.directory)
    }
    let old = Data(#"[{"id":"p1","serviceID":"wired","name":"交换机维护","address":"192.0.2.42","mask":"255.255.255.0","router":""},{"id":"p2","serviceID":"wired","name":"设备直连","address":"192.0.2.88","mask":"255.255.255.0"}]"#.utf8)
    prefs.set(old, forKey: "savedIPv4Presets")
    let app = AppDelegate()
    let authGate = DispatchSemaphore(value: 0)
    var cancelAuth = false
    app.defaults = prefs
    app.listServices = { [f] in [f.service] }
    app.monitor = SwitchMonitor(duration: 0, authorize: { _ in
        guard authGate.wait(timeout: .now()+15) == .success else { throw FieldError("测试授权超时") }
        if cancelAuth { throw IPv4WriteError.authorization(errAuthorizationCanceled) }
        return f.access()
    }, ledger: f.ledger, route: { .interface("en0", wifi: true) }, runtime: { _,_ in .ready(f.service.current.address) })
    app.monitor.liveService = { _ in f.service }
    app.configure(); app.setCatalog([f.service])
    let bench = app.bench, window = bench.window
    let popoverTransition = native ? QuickPopoverTransition() : nil
    var returns = 0, opens = 0
    app.present = { opens += 1; if native { bench.show() } }
    app.returned = { returns += 1; if native { bench.show() } }
    if let popoverTransition {
        app.popover.delegate = popoverTransition
        app.mountStatusItem()
        NSApp.activate(ignoringOtherApps: true)
        let anchor = await waitForStatusButton(app.status)
        guard let action = anchor.action, let target = anchor.target, target === app else {
            fatalError("状态栏按钮未绑定快速入口动作")
        }
        precondition(NSApp.sendAction(action, to: target, from: anchor), "状态栏按钮动作发送失败")
        await waitFor("状态栏按钮未完成打开快速入口（didShow=\(popoverTransition.isOpen)，已显示=\(app.popover.isShown)）") {
            popoverTransition.isOpen && app.popover.isShown && app.quick.view.window?.isVisible == true
        }
    }
    let quick = app.quick
    if !native { quick.view.setFrameSize(quick.preferredContentSize) }
    if let output { try capture(quick.view, at: output.appendingPathComponent("快速入口.png")) }
    precondition(quick.shortcuts.count == 2)
    let presetButton = quick.shortcuts[0]
    if native {
        precondition(presetButton.window === quick.view.window && !presetButton.visibleRect.isEmpty,
                     "预设按钮应显示在快速入口弹层中")
    }
    presetButton.performClick(nil)
    precondition(opens == 1 && app.monitor.report?.phase == .draft && f.writes == 0)
    if let popoverTransition {
        await waitFor("选中预设后快速入口未关闭") {
            !popoverTransition.isOpen && !app.popover.isShown && quick.view.window?.isVisible != true
        }
        await waitForWorkbenchKey(window, after: "选中预设")
    }
    // Add a route to the preset without retyping its IPv4 fields.
    bench.adjust.performClick(nil)
    precondition(bench.address.stringValue == "192.0.2.42")
    if native {
        window.contentView!.layoutSubtreeIfNeeded()
        await testWorkbenchTabShortcuts(bench)
    }
    bench.destination.stringValue = "198.51.100.0/24"; bench.nextHop.stringValue = "192.0.2.1"
    bench.primary.performClick(nil)
    await waitFor("route preview") { bench.primary.title == "确认并授权" && !bench.adjust.isHidden }
    let operation = app.monitor.report!.id
    precondition(bench.preview.stringValue.contains("默认出口不变") && f.mutations == 0)
    if native {
        await waitForWorkbenchKey(window, after: "生成路由预览")
    }
    if let output {
        window.appearance = NSAppearance(named: .aqua)
        try capture(window.contentView!, at: output.appendingPathComponent("工作台-预览.png"))
    }
    bench.primary.performClick(nil)
    precondition(app.monitor.report?.phase == .authorizing && f.writes == 0)
    var challenge: NSWindow?
    if native {
        let prompt = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 330, height: 86), styleMask: [.titled], backing: .buffered, defer: false)
        prompt.title = "测试替身 · 授权边界"
        prompt.isReleasedWhenClosed = false
        prompt.center(); prompt.makeKeyAndOrderFront(nil)
        await waitFor("授权替身未接管键盘焦点") {
            prompt.isKeyWindow && NSApp.keyWindow === prompt && !window.isKeyWindow
        }
        challenge = prompt
    }
    // A real authorization sheet has finished dismissing when the system API returns.
    if let challenge {
        challenge.orderOut(nil)
        await waitFor("授权替身未退出键盘焦点") {
            !challenge.isVisible && !challenge.isKeyWindow && NSApp.keyWindow !== challenge
        }
    }
    authGate.signal()
    await waitFor("successful route and IPv4 write") { app.monitor.report?.after != nil }
    precondition(app.monitor.report?.phase == .verified && app.monitor.report?.id == operation)
    precondition(returns == (native ? 1 : 0) && f.writes == 1 && f.mutations == 1)
    if native { await waitForWorkbenchKey(window, after: "授权返回") }
    challenge?.close()
    await waitFor("route ownership not shown") { bench.routeUndo.isEnabled }
    precondition(bench.timeline.stringValue.contains("系统配置") && bench.timeline.stringValue.contains("接口状态"))
    let content = window.contentView!
    if let output { try capture(content, at: output.appendingPathComponent("工作台-结果.png")) }
    window.appearance = NSAppearance(named: .darkAqua)
    window.setContentSize(window.contentMinSize)
    verifyMinimumWorkbenchNavigation(window)
    if let output { try capture(content, at: output.appendingPathComponent("工作台-最小宽度-深色.png")) }
    for control in [bench.primary, bench.secondary, bench.adjust] where !control.isHidden {
        precondition(content.bounds.contains(control.convert(control.bounds, to: content)), "footer clipped")
        precondition(!control.title.isEmpty && control.fittingSize.width <= control.bounds.width+1)
    }
    precondition(bench.primary.keyEquivalent == "\r" && bench.address.nextKeyView === bench.mask)
    app.setCatalog([f.service])
    precondition(app.monitor.report!.events.map(\.phase) == [.draft, .authorizing, .writing, .verified])
    precondition(bench.primary.title == "预览恢复" && bench.restoreButton.isEnabled)
    bench.primary.performClick(nil)
    precondition(app.monitor.report?.phase == .draft && app.monitor.report?.plan.restoring == true)
    let history = AppDelegate()
    history.defaults = prefs; history.configure()
    let other = Service(locationID: "bench", id: "second", name: "备用网卡", device: "en9", enabled: true,
                        ipv4Enabled: true, config: f.manual, current: f.manual, isEthernet: true)
    history.setCatalog([other, f.service]); history.selected = other
    history.bench.recent()
    precondition(history.bench.primary.title == "预览恢复")
    history.bench.primary.performClick(nil)
    precondition(history.monitor.report?.service.id == f.service.id && history.monitor.report?.target == f.original)
    history.setCatalog([other]); history.bench.recent()
    precondition(!history.bench.restoreButton.isEnabled && history.bench.primary.title != "预览恢复")
    bench.primary.performClick(nil)
    if native { window.close() } else { bench.focus.relinquish() }
    authGate.signal()
    await waitFor("restore") { app.monitor.report?.after != nil }
    precondition(f.service.config == f.original && f.mutations == 2 && returns == (native ? 1 : 0))
    precondition(prefs.bool(forKey: "unreadV13"))
    let resume = AppDelegate()
    resume.defaults = prefs; resume.listServices = { [f.service] }
    resume.monitor = SwitchMonitor(authorize: { _ in fatalError("unexpected restart authorization") }, ledger: f.ledger)
    resume.configure(); resume.setCatalog([f.service])
    resume.openWorkbench()
    precondition(resume.bench.timeline.stringValue.contains("已核对") && resume.bench.note.stringValue.contains("撤销完成"))
    precondition(!prefs.bool(forKey: "unreadV13"))
    app.setCatalog([f.service])
    quick.shortcuts[0].performClick(nil)
    cancelAuth = true
    bench.primary.performClick(nil); authGate.signal()
    await waitFor("cancelled grant") { app.monitor.report?.phase == .cancelled }
    precondition(f.writes == 2 && f.mutations == 2)
    let cancelledID = app.monitor.report!.id
    quick.shortcuts[1].performClick(nil)
    precondition(app.monitor.report?.id != cancelledID && app.monitor.report?.phase == .draft)
    try? await Task.sleep(nanoseconds: 100_000_000)
    precondition(app.monitor.report?.after == nil)
    bench.secondary.performClick(nil)
    precondition(app.monitor.report?.phase == .cancelled)
    cancelAuth = false
    bench.probe()
    precondition(app.monitor.report?.plan.probe == true)
    if native {
        bench.show()
        await waitForWorkbenchKey(window, after: "提交授权验证前")
    }
    bench.primary.performClick(nil); authGate.signal()
    await waitFor("authorization-only flow") { app.monitor.report?.phase == .verified }
    precondition(app.monitor.report?.receipt == nil && f.writes == 2 && f.mutations == 2)
    if native {
        precondition(window.firstResponder === bench.primary, "前台授权验证结束后应聚焦结果主按钮")
    }
    var focus = ReturnFocus()
    focus.arm(operation, key: true)
    precondition(!focus.consume(UUID(), visible: true, foregroundAllowed: true))
    focus.relinquish()
    precondition(!focus.consume(operation, visible: true, foregroundAllowed: true))
    focus.arm(operation, key: true)
    precondition(!focus.consume(operation, visible: true, foregroundAllowed: false))
    if let output {
        quick.view.appearance = NSAppearance(named: .aqua)
        quick.view.setFrameSize(quick.preferredContentSize)
        quick.view.layoutSubtreeIfNeeded()
        try? await Task.sleep(nanoseconds: 60_000_000)
        quick.view.layoutSubtreeIfNeeded()
        try capture(quick.view, at: output.appendingPathComponent("快速入口-2.0.png"))

        window.appearance = NSAppearance(named: .aqua)
        window.setContentSize(NSSize(width: 1080, height: 720))
        app.edit()
        bench.address.stringValue = "192.0.2.42"
        bench.mask.stringValue = "255.255.255.0"
        bench.saveName.stringValue = "交换机维护"
        bench.destination.stringValue = "198.51.100.0/24"
        bench.nextHop.stringValue = "192.0.2.1"
        bench.loadSampleFixturesForPreview()
        if native { bench.show() }

        let tabPreviews: [(Int, String)] = [
            (0, "工作台-Tab1-网卡与路由.png"),
            (1, "工作台-Tab2-PingTop监控.png"),
            (2, "工作台-Tab3-MTR路径.png"),
            (3, "工作台-Tab4-Nmap端口.png"),
            (4, "工作台-Tab5-联合取证.png")
        ]
        for (tabIndex, filename) in tabPreviews {
            bench.selectTab(tabIndex)
            try await settleAndCapture(window, at: output.appendingPathComponent(filename))
        }
        bench.selectTab(2)
        bench.mtrStore.roundLimit = 1000
        window.setContentSize(window.contentMinSize)
        try await settleAndCapture(window, at: output.appendingPathComponent("工作台-Tab3-MTR最小宽度.png"))
        try await capturePingTopSpreadsheetPreviews(bench, in: output)
    }
    if native {
        NSStatusBar.system.removeStatusItem(app.status)
        window.close()
    }
    print("PASS \(native ? "visible status item → popover → key NSWindow" : "AppKit quick actions") → preset + route preview → simulated grant → one return → verified → restore, close/unread/restart, cancellation, stale callback and authorization-only path")
}

func workbenchPreviewDirectory() throws -> URL? {
    let args = CommandLine.arguments
    guard let index = args.firstIndex(of: "--previews"), args.indices.contains(index + 1) else { return nil }
    let directory = URL(fileURLWithPath: args[index + 1], isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}
