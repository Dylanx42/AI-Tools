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
    defer { manager.select(startingTheme); defaults.removePersistentDomain(forName: key) }

    let app = AppDelegate()
    app.defaults = defaults
    app.configure()
    app.bench.loadSampleFixturesForPreview()
    app.bench.selectTab(1)
    let store = app.bench.pingTopStore
    let ids = store.items.map(\.id)
    store.searchQuery = "core"
    app.bench.mtrStore.targetInput = "example.test"
    let view = app.bench.window.contentView!
    app.bench.window.setContentSize(app.bench.window.contentMinSize)
    let sheet = CommandLine.arguments.firstIndex(of: "--theme-previews").flatMap { index in
        CommandLine.arguments.indices.contains(index + 1) ? URL(fileURLWithPath: CommandLine.arguments[index + 1]) : nil
    }
    if let sheet { try FileManager.default.createDirectory(at: sheet, withIntermediateDirectories: true) }

    precondition(manager.current == .warmPaper)
    precondition(!WorkbenchGlass.isEnabled(theme: .liquidGlass, reduceTransparency: true))
    precondition(!WorkbenchGlass.isEnabled(theme: .prism, reduceTransparency: false))
    #if compiler(>=6.2)
    if #available(macOS 26.0, *) {
        precondition(WorkbenchGlass.isEnabled(theme: .liquidGlass, reduceTransparency: false))
        app.setTheme(.liquidGlass)
        let reducesTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        precondition((app.bench.primary.bezelStyle == .glass) == !reducesTransparency)
        app.setTheme(.warmPaper)
    }
    #endif
    let modes: [NSAppearance] = [.init(named: .aqua)!, .init(named: .darkAqua)!]
    for appearance in modes {
        app.bench.window.appearance = appearance
        var sampleColors: [NSColor] = []
        var snapshots = Set<Data>()
        for theme in WorkbenchTheme.allCases {
            app.setTheme(theme)
            precondition(app.bench.window.isOpaque)
            precondition(app.bench.window.backgroundColor.alphaComponent == 1)
            precondition(app.bench.window.titlebarAppearsTransparent == (theme != .liquidGlass))
            precondition(!view.subviews.contains { $0 is ThemeBackdrop },
                         "工作台不应安装采样桌面背景的整窗磨砂层")
            precondition(manager.current == theme && defaults.string(forKey: WorkbenchThemeSelection.preferenceKey) == theme.rawValue)
            precondition(app.bench.selectedTabIndex == 1 && app.bench.pingTopStore === store)
            precondition(store.items.map(\.id) == ids && store.searchQuery == "core")
            precondition(app.bench.mtrStore.targetInput == "example.test")
            appearance.performAsCurrentDrawingAppearance {
                let adaptive = WorkbenchPalette.paper.usingColorSpace(.sRGB)
                let expected = ThemeColorRole.paper.color(for: theme, appearance: appearance)
                precondition(adaptive?.redComponent == expected.redComponent,
                             "已经创建的 AppKit 动态颜色应刷新到新主题")
                sampleColors.append(expected)
            }
            for _ in 0..<3 {
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds: 35_000_000)
            }
            verifyMinimumWorkbenchNavigation(app.bench.window)
            let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: rep)
            let png = rep.representation(using: .png, properties: [:])!
            precondition(snapshots.insert(png).inserted, "三种主题必须渲染出不同画面")
            if let sheet {
                let mode = appearance.name == .darkAqua ? "dark" : "light"
                try png.write(to: sheet.appendingPathComponent("\(theme.rawValue)-\(mode).png"))
            }
        }
        precondition(Set(sampleColors).count == WorkbenchTheme.allCases.count)
    }

    if let sheet {
        // A detached capture cannot composite native Liquid Glass against the desktop.
        app.bench.window.setContentSize(NSSize(width: 1080, height: 720))
        app.setTheme(.warmPaper)
        app.bench.window.appearance = .init(named: .aqua)
        store.searchQuery = ""
        for (index, file) in ["network", "ping-layout", "mtr-layout", "ports-layout", "joint-layout"].enumerated() {
            app.bench.selectTab(index)
            if index == 2 { app.bench.mtrStore.targetInput = "example.test" }
            for _ in 0..<3 {
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds: 45_000_000)
            }
            let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])!.write(to: sheet.appendingPathComponent(file + ".png"))
        }
        app.setTheme(.prism)
    }

    manager.select(.warmPaper)
    manager.restore(from: defaults)
    precondition(manager.current == .prism, "模拟重新启动后恢复已存偏好")
    defaults.set("unknown-version", forKey: WorkbenchThemeSelection.preferenceKey)
    manager.restore(from: defaults)
    precondition(manager.current == .warmPaper, "无效偏好回退为现有风格")
    print("PASS 676×520 导航、三主题浅色/深色原生渲染、标题栏不透桌面、偏好恢复、无效值回退、保持诊断视图状态")
}
