import AppKit

/// Lay out the production panel with an offline fixture. Rendering is optional
/// and only includes synthetic parameters, even when --local-menu is used.
@MainActor func checkPanel(_ result: SwitchReport, screenshot: URL?) throws {
    let view = ResultPanel()
    view.update(result, canRestore: true)
    let content = view.panel.contentView!
    content.layoutSubtreeIfNeeded()
    func descendants(_ element: NSView) -> [NSView] {
        [element] + element.subviews.flatMap(descendants)
    }
    let elements = descendants(content)
    let text = elements.compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
    for expected in ["原配置", "目标", "系统配置", "接口状态", "IPv4 默认出口", "检查网线"] {
        precondition(text.contains(expected), "Missing \(expected)")
    }
    let buttons = elements.compactMap { $0 as? NSButton }
    precondition(buttons.filter { $0.keyEquivalent == "\r" }.map(\.title) == ["刷新状态"])
    precondition(buttons.contains { $0.title.contains("恢复") && $0.isEnabled })
    precondition(buttons.contains { $0.title == "复制结果" })
    for item in elements where item is NSTextField || item is NSButton {
        let rect = item.convert(item.bounds, to: content)
        precondition(rect.width > 0 && rect.height > 0 && content.bounds.insetBy(dx: -1, dy: -1).contains(rect))
    }
    if let screenshot {
        let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds)!
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let preview = NSImage(size: content.bounds.size)
        preview.lockFocus()
        content.effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = content.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            NSColor(calibratedWhite: dark ? 0.16 : 0.95, alpha: 1).setFill()
            content.bounds.fill()
            let foreground = NSImage(size: content.bounds.size)
            foreground.addRepresentation(bitmap)
            foreground.draw(in: content.bounds, from: .zero, operation: .sourceOver, fraction: 1)
        }
        preview.unlockFocus()
        let png = NSBitmapImageRep(data: preview.tiffRepresentation!)!.representation(using: .png, properties: [:])!
        try png.write(to: screenshot)
    }
    print("PASS production result panel layout, before/target and three facts, default refresh, copy and restore")
}

@MainActor func checkLocalMenu() {
    let app = AppDelegate()
    let installed = UserDefaults(suiteName: "local.dylan.ip-switcher")!
    let domain = "local.ip-switcher.readonly-menu." + UUID().uuidString
    let isolated = UserDefaults(suiteName: domain)!
    defer { isolated.removePersistentDomain(forName: domain) }
    if let visibility = installed.stringArray(forKey: app.visibilityKey) {
        isolated.set(visibility, forKey: app.visibilityKey)
    }
    app.defaults = isolated
    app.monitor = SwitchMonitor(write: { _, _ in fatalError("Read-only menu attempted a write") })
    if let data = installed.data(forKey: app.defaultsKey) {
        app.presets = try! JSONDecoder().decode([Preset].self, from: data)
    }
    let all = services()
    let root = NSMenu()
    app.renderMenu(root, services: all)
    func entries(_ menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { [$0] + ($0.submenu.map(entries) ?? []) }
    }
    let items = entries(root)
    var previews = 0
    app.confirm = { _, detail in
        precondition(detail.contains("当前") && detail.contains("目标"))
        previews += 1
        return false
    }
    for item in items where item.isEnabled && item.action == #selector(AppDelegate.applyPreset(_:)) {
        item.menu!.performActionForItem(at: item.menu!.index(of: item))
    }
    // An attached configurable interface can always exercise the DHCP preview.
    if let item = items.first(where: { $0.isEnabled && $0.action == #selector(AppDelegate.setDHCP(_:)) }) {
        item.menu!.performActionForItem(at: item.menu!.index(of: item))
    }
    precondition(app.monitor.report == nil)
    print("Read-only local AppKit menu: \(all.count) services, \(all.filter { $0.usb != nil }.count) USB Ethernet, \(previews) confirmations cancelled.")
}
