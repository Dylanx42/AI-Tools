import AppKit
import SwiftUI

@MainActor
func testWorkbenchIcons() throws {
    let icons = WorkbenchIcon.allCases
    precondition(icons.map(\.title) == ["预设交接", "脉冲", "网络节点", "波束", "路由罗盘", "闪电"])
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
        NSApp.applicationIconImage = previousIcon == .original ? nil : previousRuntimeImage
        selection.select(previousIcon)
        WorkbenchThemeSelection.shared.select(previousTheme)
        defaults.removePersistentDomain(forName: suite)
    }

    NSApp.applicationIconImage = nil
    let defaultRuntimeIcon = iconBitmap(NSApp.applicationIconImage)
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
    defaults.set(WorkbenchTheme.prism.rawValue, forKey: WorkbenchThemeSelection.preferenceKey)
    app.configure()
    if CommandLine.arguments.contains("--native") { app.mountStatusItem() }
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
        let expected = icon.applicationImage().map(iconBitmap) ?? defaultRuntimeIcon
        // AppKit 会重采样运行时图标，比较底板的实色像素。
        let samplePoints = [(32, 6), (8, 32), (32, 58)]
        precondition(samplePoints.allSatisfy { x, y in
            runtime.colorAt(x: x, y: y) == expected.colorAt(x: x, y: y)
        }, "运行时没有显示所选图标 \(icon.title)")
    }

    try verifySelection(.pulse)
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
    precondition(WorkbenchThemeSelection.shared.current == .prism)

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
    print("PASS 六款原生图标、偏好恢复、菜单栏与工作台切换、连通和异常跳转")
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
