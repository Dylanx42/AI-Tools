import AppKit
import ImageIO
import SwiftUI

@MainActor
func testWorkbenchIcons() async throws {
    let icons = WorkbenchIcon.allCases
    precondition(icons.map(\.title) == ["预设交接", "脉冲", "网络节点", "波束", "路由罗盘", "闪电"])
    try checkBundledIcon()
    try checkWorkbenchLaunch()
    let previews = try icons.map { try iconPNG($0.previewImage()) }
    let statusImages = icons.map { $0.statusImage() }
    let statusPNGs = try statusImages.map(iconPNG)
    precondition(Set(previews).count == icons.count && Set(statusPNGs).count == icons.count)
    precondition(statusImages.allSatisfy(\.isTemplate))

    let suite = "local.mac-ip-switcher.icon-tests." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    let selection = WorkbenchIconSelection.shared
    let previousIcon = selection.current
    let previousTheme = WorkbenchThemeSelection.shared.current
    let previousRuntimeImage = NSApp.applicationIconImage
    defer {
        NSApp.applicationIconImage = previousRuntimeImage
        selection.select(previousIcon)
        WorkbenchThemeSelection.shared.select(previousTheme)
        defaults.removePersistentDomain(forName: suite)
    }

    defaults.set("unknown-icon", forKey: WorkbenchIconSelection.preferenceKey)
    selection.restore(from: defaults)
    precondition(selection.current == .original)

    let app = AppDelegate()
    app.defaults = defaults
    app.listServices = { [] }
    let ledgerFile = FileManager.default.temporaryDirectory.appendingPathComponent(suite + ".json")
    let ledger = RouteLedger(file: ledgerFile)
    ledger.read = { [] }
    app.monitor = SwitchMonitor(ledger: ledger)
    app.bench.loadSampleFixturesForPreview()
    defaults.set(WorkbenchIcon.pulse.rawValue, forKey: WorkbenchIconSelection.preferenceKey)
    defaults.set(WorkbenchTheme.dark.rawValue, forKey: WorkbenchThemeSelection.preferenceKey)
    app.configure()
    await checkQuickEntry(app)
    defer {
        if let status = app.status { NSStatusBar.system.removeStatusItem(status) }
    }

    func verifySelection(_ icon: WorkbenchIcon) throws {
        precondition(selection.current == icon && defaults.string(forKey: WorkbenchIconSelection.preferenceKey) == icon.rawValue)
        if let status = app.status {
            let image = status.button!.image!
            let statusPNG = try iconPNG(image)
            precondition(image.isTemplate && statusPNG == statusPNGs[icons.firstIndex(of: icon)!])
        }
        let runtime = iconBitmap(NSApp.applicationIconImage)
        let expected = iconBitmap(icon.applicationImage()!)
        // 在底板内部取样，给 AppKit 重采样保留少量色差。
        let samplePoints = [(32, 11), (10, 32), (32, 53)]
        precondition(samplePoints.allSatisfy { x, y in
            guard let actual = runtime.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                  let wanted = expected.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
            return abs(actual.redComponent - wanted.redComponent) < 0.03
                && abs(actual.greenComponent - wanted.greenComponent) < 0.03
                && abs(actual.blueComponent - wanted.blueComponent) < 0.03
        }, "运行时没有显示所选图标 \(icon.title)")
    }

    try verifySelection(.pulse)
    checkMainMenus(app)
    let menu = app.settingsMenu().item(withTitle: "应用图标")!.submenu!
    precondition(menu.items.map(\.title) == icons.map(\.title))
    precondition(menu.items.allSatisfy { $0.image != nil })
    precondition(menu.items.filter { $0.state == .on }.map(\.title) == [WorkbenchIcon.pulse.title])
    menu.performActionForItem(at: icons.firstIndex(of: .network)!)
    menu.update()
    precondition(menu.items.filter { $0.state == .on }.map(\.title) == [WorkbenchIcon.network.title])
    try verifySelection(.network)

    let navigation = app.bench.window.contentView!.subviews
        .compactMap { $0 as? NSHostingView<WorkbenchNavigation> }.first!
    navigation.rootView.selectIcon(.radio)
    try verifySelection(.radio)
    navigation.rootView.selectIcon(.original)
    try verifySelection(.original)
    let restartedSelection = WorkbenchIconSelection()
    restartedSelection.restore(from: defaults)
    precondition(restartedSelection.current == .original && WorkbenchThemeSelection.shared.current == .dark)

    var opens = 0
    app.present = { opens += 1 }
    let ping = app.bench.pingTopStore
    ping.markBaseline()
    let baseline = ping.baselineDate
    let totalSent = ping.totalSent
    app.quick.updateActivity(ping, running: [:])

    func button(_ title: String, in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.title == title { return button }
        return view.subviews.lazy.compactMap { button(title, in: $0) }.first
    }

    let quick = app.quick.view
    let onlineButton = button("连通 3", in: quick)!
    let abnormalButton = button("异常 2", in: quick)!
    quick.setFrameSize(app.quick.preferredContentSize)
    quick.layoutSubtreeIfNeeded()
    let onlineFrame = onlineButton.convert(onlineButton.bounds, to: quick)
    let abnormalFrame = abnormalButton.convert(abnormalButton.bounds, to: quick)
    precondition(quick.bounds.contains(onlineFrame) && quick.bounds.contains(abnormalFrame))
    precondition(!onlineFrame.intersects(abnormalFrame))

    for (entry, filter): (NSButton, PingResultFilter) in [(onlineButton, .online), (abnormalButton, .abnormal)] {
        ping.searchQuery = "无匹配搜索"
        ping.scopedIDs = []
        ping.resultFilter = .review
        entry.performClick(nil)
        precondition(app.bench.selectedTabIndex == WorkbenchTab.pingTop.rawValue)
        precondition(ping.searchQuery.isEmpty && ping.scopedIDs == nil && ping.resultFilter == filter)
        precondition(ping.filteredAndSortedItems.count == (filter == .online ? 3 : 2) && ping.abnormalOnly == (filter == .abnormal))
        precondition(ping.baselineDate == baseline && ping.totalSent == totalSent)
    }
    precondition(opens == 2)
    print("PASS 应用图标各尺寸、主菜单与快捷键、图标偏好恢复、连通和异常跳转")
}

@MainActor
private func checkWorkbenchLaunch() throws {
    let fixture = try PingTopTargetGroupFixture()
    defer { fixture.cleanUp() }
    let saved = PingTopStore(targetGroupsFile: fixture.file)
    saved.addTargetsFromText("192.0.2.1")
    try saved.saveTargetGroup(named: "测试组")
    for trial in [false, true] {
        let store = PingTopStore(targetGroupsFile: fixture.file)
        precondition(preparePingTopLaunch(store: store, localTrial: trial, arguments: ["app"]) == .pingTop)
        precondition(store.targetGroups == saved.targetGroups && store.totalCount == 0 && store.scopeSource == nil)
        precondition(!store.isRunning && !store.hasActiveProbes && store.totalSent == 0)
    }
    let direct = PingTopStore(targetGroupsFile: fixture.file)
    precondition(preparePingTopLaunch(store: direct, localTrial: false,
                                      arguments: ["app", "--ping-group", "测试组"]) == .pingTop)
    precondition(direct.items.map(\.targetInput) == ["192.0.2.1"] && !direct.isRunning && direct.totalSent == 0)
    print("PASS 试用版与正式版默认打开空白批量 Ping，显式指定组只载入不探测")
}

@MainActor
private func checkQuickEntry(_ app: AppDelegate) async {
    let screen = NSRect(x: -1440, y: 0, width: 1440, height: 900)
    func usable(_ x: CGFloat, width: CGFloat = 24) -> Bool {
        AppDelegate.canAnchorQuick(NSRect(x: x, y: 876, width: width, height: 24), screen: screen,
                                    topLeft: NSRect(x: -1440, y: 868, width: 640, height: 32),
                                    topRight: NSRect(x: -640, y: 868, width: 640, height: 32))
    }
    precondition(usable(-40) && usable(-1000) && !usable(-740) && !usable(-40, width: 0))
    precondition(!usable(-1500) && !usable(-10))
    for trial in [true, false] {
        app.mountStatusItem(localTrial: trial)
        let item = app.status!
        precondition(item.autosaveName == (trial ? "IPSwitcherMinimalV2StatusItem" : "IPSwitcherStatusItem"))
        precondition(item.isVisible && item.behavior == [] && item.button?.imagePosition == .imageLeading)
        precondition(item.button?.action == #selector(AppDelegate.openQuick) && item.button?.target === app)
        if trial { NSStatusBar.system.removeStatusItem(item) }
    }
    let previousPresenter = app.present
    let tab = app.bench.selectedTabIndex
    var presentations = 0
    app.present = { presentations += 1 }
    defer {
        app.present = previousPresenter
        app.status.isVisible = true
        app.bench.window.orderOut(nil)
    }
    app.status.isVisible = false
    if CommandLine.arguments.contains("--native") {
        app.present = { [weak app] in app?.bench.show() }
        app.openQuick()
        await waitFor("隐藏图标后速览未打开，工作台可见=\(app.bench.window.isVisible)，弹窗显示=\(app.popover.isShown)") {
            app.bench.window.isVisible && app.popover.isShown && app.quick.view.window?.isVisible == true
        }
        app.openQuick()
        await waitFor("再次触发时速览未关闭") { !app.popover.isShown && app.quick.view.window?.isVisible != true }
    } else {
        app.openQuick()
        precondition(presentations == 1 && !app.popover.isShown)
        let labels = app.bench.window.contentView!.subviews.flatMap(\.subviews).compactMap { $0 as? NSTextField }
        precondition(labels.contains { !$0.isHiddenOrHasHiddenAncestor && $0.stringValue.contains("展开菜单栏折叠区域") })
    }
    precondition(app.bench.selectedTabIndex == tab)
    print("PASS 两种状态项定位与可见性、刘海及屏外判断、图标隐藏时恢复工作台")
}

@MainActor
private func checkBundledIcon() throws {
    let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let infoData = try Data(contentsOf: project.appendingPathComponent("Info.plist"))
    let info = try PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any]
    precondition(info?["LSUIElement"] == nil && info?["CFBundleIconFile"] as? String == "AppIcon")
    let iconURL = project.appendingPathComponent("Resources/AppIcon.icns")
    guard let source = CGImageSourceCreateWithURL(iconURL as CFURL, nil) else {
        throw FieldError("无法读取应用图标")
    }

    var sizes: [Int] = []
    for index in 0..<CGImageSourceGetCount(source) {
        guard let image = CGImageSourceCreateImageAtIndex(source, index, nil) else {
            throw FieldError("无法解码应用图标尺寸 \(index)")
        }
        precondition(image.width == image.height)
        sizes.append(image.width)
        let bitmap = NSBitmapImageRep(cgImage: image)
        func sample(_ x: Double, _ y: Double) -> NSColor {
            bitmap.colorAt(x: Int(x * Double(image.width)), y: Int(y * Double(image.height)))!.usingColorSpace(.sRGB)!
        }
        let paper = sample(0.50, 0.16)
        let recess = sample(0.31, 0.70)
        let cobalt = sample(0.34, 0.31)
        let sky = sample(0.67, 0.72)
        let orange = sample(0.65, 0.30)
        precondition(sample(0, 0).alphaComponent < 0.02 && paper.alphaComponent > 0.95)
        precondition(paper.redComponent > 0.90 && paper.redComponent > paper.blueComponent + 0.02)
        precondition(recess.redComponent < paper.redComponent - 0.02 && recess.redComponent > recess.blueComponent)
        precondition(cobalt.blueComponent > 0.70 && cobalt.blueComponent > cobalt.redComponent + 0.45)
        precondition(sky.blueComponent > sky.redComponent + 0.24 && sky.redComponent > cobalt.redComponent + 0.22)
        if image.width >= 64 { precondition(orange.redComponent > 0.85 && orange.blueComponent < 0.40) }
    }
    precondition(sizes.sorted() == [16, 32, 32, 64, 128, 256, 256, 512, 512, 1024])

    for size: CGFloat in [16, 32, 64, 128, 256, 512, 1024] {
        let preview = WorkbenchIcon.original.previewImage(size: size)
        precondition(preview.size == NSSize(width: size, height: size) && !preview.isTemplate)
        precondition(preview.representations.map(\.pixelsWide).sorted() == sizes.sorted())
    }
}

@MainActor
private func checkMainMenus(_ app: AppDelegate) {
    let previousMenu = NSApp.mainMenu
    let previousWindowsMenu = NSApp.windowsMenu
    defer {
        NSApp.mainMenu = previousMenu
        NSApp.windowsMenu = previousWindowsMenu
    }
    app.installMainMenu()
    let main = NSApp.mainMenu!
    let name = RunningBuild.displayName
    precondition(main.items.map(\.title) == [name, "编辑", "视图", "窗口"])
    let application = main.item(withTitle: name)!.submenu!
    let edit = main.item(withTitle: "编辑")!.submenu!
    let view = main.item(withTitle: "视图")!.submenu!
    let window = main.item(withTitle: "窗口")!.submenu!
    precondition(NSApp.windowsMenu === window)

    func check(_ menu: NSMenu, _ title: String, _ key: String, _ action: Selector,
               _ modifiers: NSEvent.ModifierFlags = .command) {
        guard let item = menu.item(withTitle: title) else { preconditionFailure("缺少主菜单项：\(title)") }
        precondition(item.action == action, "主菜单动作：\(title)")
        precondition(item.keyEquivalent == key, "\(title) 键值：预期 \(key)，实际 \(item.keyEquivalent)")
        if !key.isEmpty {
            let actual = item.keyEquivalentModifierMask
            precondition(actual == modifiers, "\(title) 修饰键：预期 \(modifiers.rawValue)，实际 \(actual.rawValue)")
        }
    }

    precondition(application.item(withTitle: "外观主题")?.submenu?.items.map(\.title) == ["跟随系统", "暖纸浅色", "暖纸深色"])
    let iconChoices = application.item(withTitle: "应用图标")!.submenu!.items
    precondition(iconChoices.map(\.title) == WorkbenchIcon.allCases.map(\.title) && iconChoices.allSatisfy { $0.image != nil })
    check(application, "隐藏 " + name, "h", #selector(NSApplication.hide(_:)))
    check(application, "隐藏其他", "h", #selector(NSApplication.hideOtherApplications(_:)), [.command, .option])
    check(application, "显示全部", "", #selector(NSApplication.unhideAllApplications(_:)))
    check(application, "退出 " + name, "q", #selector(NSApplication.terminate(_:)))

    check(edit, "撤销", "z", NSSelectorFromString("undoTextEditing"))
    check(edit, "重做", "z", NSSelectorFromString("redoTextEditing"), [.command, .shift])
    check(edit, "剪切", "x", #selector(NSText.cut(_:)))
    check(edit, "复制", "c", #selector(NSText.copy(_:)))
    check(edit, "粘贴", "v", NSSelectorFromString("pasteFromEditMenu:"))
    check(edit, "全选", "a", #selector(NSText.selectAll(_:)))
    precondition(edit.item(withTitle: "粘贴")?.target === app)

    for tab in WorkbenchTab.allCases {
        check(view, tab.title, String(tab.rawValue + 1), NSSelectorFromString("selectMenuTab:"))
        precondition(view.item(withTitle: tab.title)?.tag == tab.rawValue)
    }
    check(view, "进入全屏", "f", #selector(NSWindow.toggleFullScreen(_:)), [.command, .control])
    view.update()
    main.update()
    check(view, "进入全屏", "f", #selector(NSWindow.toggleFullScreen(_:)), [.command, .control])
    check(window, "关闭窗口", "w", #selector(NSWindow.performClose(_:)))
    check(window, "打开菜单栏速览", "i", #selector(AppDelegate.openQuick), [.command, .shift])
    let quick = window.item(withTitle: "打开菜单栏速览")!
    precondition(quick.target === app && app.validateMenuItem(quick))
    check(window, "最小化", "m", #selector(NSWindow.performMiniaturize(_:)))
    check(window, "缩放", "", #selector(NSWindow.performZoom(_:)))
    check(window, "前置全部窗口", "", #selector(NSApplication.arrangeInFront(_:)))

    // The delegate routes a closed-window reopen through the presenter used at launch.
    let previousPresenter = app.present
    defer { app.present = previousPresenter }
    var reopens = 0
    let currentTab = app.bench.selectedTabIndex
    app.present = { reopens += 1 }
    precondition(app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: true) && reopens == 0)
    precondition(!app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
                 && reopens == 1 && app.bench.selectedTabIndex == currentTab)
}

@MainActor
private func iconBitmap(_ image: NSImage) -> NSBitmapImageRep {
    let size = 64
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    image.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
    NSGraphicsContext.restoreGraphicsState()
    return bitmap
}

@MainActor
private func iconPNG(_ image: NSImage) throws -> Data {
    let bitmap = iconBitmap(image)
    let hasInk = (0..<bitmap.pixelsHigh).contains { y in
        (0..<bitmap.pixelsWide).contains { x in (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0 }
    }
    guard hasInk, let png = bitmap.representation(using: .png, properties: [:]) else {
        throw FieldError("图标未绘制可见内容")
    }
    return png
}
