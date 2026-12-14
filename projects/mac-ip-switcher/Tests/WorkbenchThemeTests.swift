import AppKit
import SwiftUI

@MainActor
func verifyMinimumWorkbenchNavigation(_ window: NSWindow) {
    let root = window.contentView!
    root.layoutSubtreeIfNeeded()
    precondition(window.contentMinSize == NSSize(width: 676, height: 520))
    precondition(root.bounds.size == window.contentMinSize, "必须在真实最小内容尺寸核验导航")
    let navigation = root.subviews.compactMap { $0 as? NSHostingView<WorkbenchNavigation> }.first!
    precondition(navigation.bounds.width == root.bounds.width && navigation.bounds.height == WorkbenchNavigation.height)
    // The live host deliberately disables AppKit intrinsic sizing to obey window constraints.
    let naturalHost = NSHostingView(rootView: navigation.rootView.fixedSize())
    naturalHost.appearance = window.effectiveAppearance
    naturalHost.layoutSubtreeIfNeeded()
    let intrinsic = naturalHost.fittingSize
    precondition(intrinsic.width > 0 && intrinsic.width <= navigation.bounds.width,
                 "五个固定尺寸页签和主题菜单的自然宽度 \(intrinsic.width) 超过可用空间 \(navigation.bounds.width)")
    precondition(intrinsic.height <= navigation.bounds.height && root.bounds.contains(navigation.convert(navigation.bounds, to: root)),
                 "导航在最小内容尺寸下不可裁切或越界")
}

@MainActor
func testWorkbenchThemes() async throws {
    let key = "local.mac-ip-switcher.theme-tests." + UUID().uuidString
    let defaults = UserDefaults(suiteName: key)!
    let manager = WorkbenchThemeSelection.shared
    let startingTheme = manager.current
    let startingAppearance = NSApp.appearance
    defer {
        manager.select(startingTheme)
        NSApp.appearance = startingAppearance
        defaults.removePersistentDomain(forName: key)
    }

    let preferenceKey = WorkbenchThemeSelection.preferenceKey
    precondition(WorkbenchTheme.allCases == [.system, .light, .dark])
    precondition(WorkbenchTheme.allCases.map(\.title) == ["跟随系统", "暖纸浅色", "暖纸深色"])
    precondition(EnvironmentValues().workbenchTheme == .system)

    let aqua = NSAppearance(named: .aqua)!
    let darkAqua = NSAppearance(named: .darkAqua)!
    for role in ThemeColorRole.allCases {
        let light = role.color(for: .light, appearance: aqua)
        let dark = role.color(for: .dark, appearance: darkAqua)
        precondition(role.color(for: .light, appearance: darkAqua) == light)
        precondition(role.color(for: .dark, appearance: aqua) == dark)
        precondition(role.color(for: .system, appearance: aqua) == light)
        precondition(role.color(for: .system, appearance: darkAqua) == dark)
    }

    let app = AppDelegate()
    app.defaults = defaults
    app.configure()
    precondition(manager.current == .system && NSApp.appearance == nil)
    let bench = app.bench
    bench.loadSampleFixturesForPreview()
    let store = bench.pingTopStore
    let mtr = bench.mtrStore
    let nmap = bench.nmapStore
    let joint = bench.jointStore
    let hops = mtr.hops.map(\.id)
    let scanCommand = nmap.result?.commandLine
    let snapshotID = joint.snapshot?.id
    let ids = store.items.map(\.id)
    bench.address.stringValue = "192.0.2.33"
    store.searchQuery = "core"
    mtr.targetInput = "example.test"
    nmap.targetInput = "ports.example.test"
    joint.targetInput = "joint.example.test"
    let window = bench.window
    let view = window.contentView!
    window.setContentSize(window.contentMinSize)
    let sheet = CommandLine.arguments.firstIndex(of: "--theme-previews").flatMap { index in
        CommandLine.arguments.indices.contains(index + 1) ? URL(fileURLWithPath: CommandLine.arguments[index + 1]) : nil
    }
    if let sheet { try FileManager.default.createDirectory(at: sheet, withIntermediateDirectories: true) }

    func capture() async throws -> Data {
        for _ in 0..<3 {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 35_000_000)
        }
        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])!
    }

    func verifySelection(_ theme: WorkbenchTheme, appearance: NSAppearance.Name?) {
        precondition(manager.current == theme && ThemePaletteState.shared.get() == theme)
        precondition(defaults.string(forKey: preferenceKey) == theme.rawValue)
        precondition(NSApp.appearance?.name == appearance)
        precondition(window.isOpaque && window.backgroundColor.alphaComponent == 1)
        precondition(window.titlebarAppearsTransparent)
        if let appearance {
            precondition(window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == appearance)
        }
        let currentAppearance = window.effectiveAppearance
        currentAppearance.performAsCurrentDrawingAppearance {
            let adaptive = WorkbenchPalette.paper.usingColorSpace(.sRGB)
            let expected = ThemeColorRole.paper.color(for: theme, appearance: currentAppearance).usingColorSpace(.sRGB)
            precondition(adaptive == expected, "现有 AppKit 动态颜色应立即刷新")
        }
    }

    let pageFiles = ["network", "ping-layout", "mtr-layout", "ports-layout", "joint-layout"]
    for tab in WorkbenchTab.allCases {
        bench.selectTab(tab.rawValue)
        var lightImage: Data?
        for (theme, appearance) in [(WorkbenchTheme.light, aqua), (.dark, darkAqua)] {
            app.setTheme(theme)
            verifySelection(theme, appearance: appearance.name)
            precondition(bench.selectedTabIndex == tab.rawValue)
            precondition(bench.address.stringValue == "192.0.2.33")
            precondition(bench.pingTopStore === store && bench.mtrStore === mtr && bench.nmapStore === nmap && bench.jointStore === joint)
            precondition(store.items.map(\.id) == ids && store.searchQuery == "core")
            precondition(mtr.targetInput == "example.test" && mtr.hops.map(\.id) == hops)
            precondition(nmap.targetInput == "ports.example.test" && nmap.result?.commandLine == scanCommand)
            precondition(joint.targetInput == "joint.example.test" && joint.snapshot?.id == snapshotID)
            let png = try await capture()
            verifyMinimumWorkbenchNavigation(window)
            if theme == .light { lightImage = png }
            else { precondition(lightImage != png, "\(tab.title)暖纸浅色和深色应有不同画面") }
            if let sheet {
                let page = pageFiles[tab.rawValue]
                try png.write(to: sheet.appendingPathComponent("\(page)-\(theme.rawValue).png"))
            }
        }
    }

    bench.selectTab(WorkbenchTab.pingTop.rawValue)
    app.setTheme(.system)
    verifySelection(.system, appearance: nil)
    window.appearance = aqua
    let systemLight = try await capture()
    window.appearance = darkAqua
    let systemDark = try await capture()
    window.appearance = nil
    precondition(systemLight != systemDark, "跟随系统应响应浅色和深色的变化")

    if let sheet {
        try systemLight.write(to: sheet.appendingPathComponent("system-light.png"))
        try systemDark.write(to: sheet.appendingPathComponent("system-dark.png"))
        window.setContentSize(NSSize(width: 1080, height: 720))
        app.setTheme(.light)
        store.searchQuery = ""
        for (index, file) in pageFiles.enumerated() {
            bench.selectTab(index)
            let png = try await capture()
            try png.write(to: sheet.appendingPathComponent(file + ".png"))
        }
    }

    for theme in WorkbenchTheme.allCases {
        app.setTheme(theme)
        manager.select(theme == .dark ? .light : .dark)
        let coldSelection = WorkbenchThemeSelection()
        coldSelection.restore(from: UserDefaults(suiteName: key)!)
        precondition(coldSelection.current == theme && ThemePaletteState.shared.get() == theme,
                     "重新创建选择器后应从同一偏好恢复")
        manager.restore(from: defaults)
    }
    for raw in ["prism", "liquidGlass", "warmPaper", "unknown-version"] {
        manager.select(.dark)
        defaults.set(raw, forKey: preferenceKey)
        manager.restore(from: defaults)
        precondition(manager.current == .system && ThemePaletteState.shared.get() == .system && NSApp.appearance == nil)
    }
    print("PASS 676×520 五页导航、暖纸浅深与跟随系统、偏好冷恢复、旧值回退、五页状态保留")
}
