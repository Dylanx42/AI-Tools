import AppKit
import Foundation

/// No real authorization, live network reads, IP writes or route changes.
@MainActor
func testWiFiIPv4Configuration() async throws {
    let dhcp = IPv4Configuration(values: ["ConfigMethod": "DHCP"])
    let staticIP = dhcp.settingManual(ManualIPv4(address: "192.0.2.40", mask: "255.255.255.0", gateway: "192.0.2.1")!)
    func service(_ values: IPv4Configuration, id: String = "wifi", iface: String = "en0", wireless: Bool = true,
                 present: Bool = true, mac: String = "02:00:00:00:00:01") -> Service {
        Service(locationID: "offline", id: id, name: wireless ? "Wi-Fi" : "测试以太网", device: iface,
                enabled: true, ipv4Enabled: true, config: values, current: values, isWiFi: wireless,
                hardwareAddress: mac, linkActive: true, devicePresent: present, isEthernet: !wireless)
    }
    let old = service(dhcp)
    let changed = service(staticIP)
    let wired = service(dhcp, id: "wired", iface: "en8", wireless: false)
    let nonPhysical = service(dhcp, id: "tunnel", iface: "utun9")
    precondition(old.supportsIPv4Configuration && !old.wired && wired.wired && !nonPhysical.supportsIPv4Configuration)
    precondition(changed.matchesIPv4WriteIdentity(old))
    precondition(!service(dhcp, mac: "02:00:00:00:00:02").matchesIPv4WriteIdentity(old))
    precondition(!service(dhcp, wireless: false).matchesIPv4WriteIdentity(old))
    precondition(!service(dhcp, present: false).matchesIPv4WriteIdentity(old))

    let exit = DefaultExit.interface("en0", wifi: true)
    func expectBlocked(_ work: () throws -> Void) {
        do { try work(); fatalError("预期拒绝但操作通过") } catch {}
    }
    expectBlocked { try IPv4Writer.protectDefault(exit, device: "en0") }
    expectBlocked { try IPv4Writer.protectDefault(.unknown, device: "en0", confirmedWiFi: true) }
    try IPv4Writer.protectDefault(exit, device: "en0", confirmedWiFi: true)
    let routeURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let ledger = RouteLedger(file: routeURL)
    ledger.read = { [] }
    let inertAccess = ChangeAccess(write: { _,_ in fatalError("未确认时不允许写入") },
                                   mutate: { _,_ in fatalError("Wi-Fi 不允许写临时路由") })
    let pending = ChangePlan(service: old, target: staticIP)
    precondition(SwitchMonitor.execute(pending, id: UUID(), access: inertAccess, ledger: ledger, live: { $0 }).1 == .failed)
    let route = try RouteIntent("198.51.100.0/24", "192.0.2.1", wired)
    precondition(SwitchMonitor.execute(ChangePlan(service: old, target: staticIP, route: .add(route)),
                                       id: UUID(), access: inertAccess, ledger: ledger, live: { $0 }).1 == .failed)

    final class Stub: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Service
        private var count = 0
        init(_ service: Service) { current = service }
        func read() -> Service { lock.lock(); defer { lock.unlock() }; return current }
        var writes: Int { lock.lock(); defer { lock.unlock() }; return count }
        func write(_ target: IPv4Configuration, to expected: Service) -> Bool {
            lock.lock(); defer { lock.unlock() }
            precondition(current.matchesIPv4WriteIdentity(expected) && current.config == expected.config)
            guard current.config != target else { return false }
            let old = current
            current = Service(locationID: old.locationID, id: old.id, name: old.name, device: old.device,
                              enabled: true, ipv4Enabled: true, config: target, current: target, isWiFi: true,
                              hardwareAddress: old.hardwareAddress, linkActive: true)
            count += 1
            return true
        }
    }
    let stub = Stub(old)
    let app = AppDelegate()
    let suiteName = "local.ip-switcher.wifi." + UUID().uuidString
    app.defaults = UserDefaults(suiteName: suiteName)!
    defer { app.defaults.removePersistentDomain(forName: suiteName); try? FileManager.default.removeItem(at: routeURL) }
    app.listServices = { [wired, stub.read(), nonPhysical] }
    app.monitor = SwitchMonitor(duration: 0, authorize: { plan in
        precondition(plan.service.isWiFi && !plan.route.needsPrivilege)
        return ChangeAccess(write: { stub.write($0, to: $1) }, mutate: { _,_ in fatalError("Wi-Fi 不允许写路由") })
    }, ledger: ledger, route: { exit }, runtime: { _,_ in .ready("192.0.2.40") })
    app.monitor.liveService = { _ in stub.read() }
    var confirmations = 0
    var accepts = false
    app.confirmWiFiChange = { plan in
        confirmations += 1
        precondition(plan.needsWiFiConfirmation)
        return accepts
    }
    app.configure()
    app.setCatalog(app.listServices())
    let bench = app.bench
    let root = bench.window.contentView!
    bench.window.setContentSize(bench.window.contentMinSize)
    func scopeLabels(in view: NSView) -> [NSTextField] {
        guard !view.isHidden else { return [] }
        if let label = view as? NSTextField, label.stringValue.contains("当前网络位置") { return [label] }
        return view.subviews.flatMap { scopeLabels(in: $0) }
    }
    func verifyScopeByMode() {
        root.layoutSubtreeIfNeeded()
        let labels = scopeLabels(in: root)
        precondition(labels.count == 1, "Wi-Fi 编辑区应显示一次作用范围")
        let label = labels[0]
        let frame = label.convert(label.bounds, to: root)
        let mode = bench.mode.convert(bench.mode.bounds, to: root)
        let clip = label.enclosingScrollView!.contentView
        let viewport = clip.convert(clip.bounds, to: root)
        precondition(label.stringValue.contains("Wi-Fi 服务") && label.stringValue.contains("切换热点后可能继续沿用"))
        precondition((0...12).contains(mode.minY - frame.maxY) && !frame.isEmpty && viewport.contains(frame),
                     "窄窗中的作用范围提示应完整显示在模式旁，提示 \(frame)，模式 \(mode)，可视区 \(viewport)")
    }
    precondition(app.catalog.map(\.id) == ["wired", "wifi"] && app.selected?.id == "wired" && scopeLabels(in: root).isEmpty)
    let wiredRow = bench.interfaceRows[0]
    let wifiRow = bench.interfaceRows[1]
    wifiRow.performClick(nil)
    precondition(app.selected?.id == "wifi" && bench.current.interfaceName.stringValue == "Wi-Fi")
    precondition(wifiRow.isSelected && !wiredRow.isSelected && wifiRow.subtitle == "en0 · 暂无")
    precondition(bench.current.configurationMode.stringValue == "DHCP" && bench.current.runtime.stringValue == "暂无")
    precondition(!bench.destination.isEnabled && !bench.nextHop.isEnabled && bench.mode.selectedSegment == 1)
    verifyScopeByMode()
    wiredRow.performClick(nil)
    precondition(wiredRow.isSelected && !wifiRow.isSelected && scopeLabels(in: root).isEmpty,
                 "切回有线后应隐藏作用范围提示")
    wifiRow.performClick(nil)
    bench.mode.segments[0].performClick(nil)
    precondition(bench.mode.selectedSegment == 0 && bench.address.isEnabled && !bench.address.isHiddenOrHasHiddenAncestor)
    bench.mode.segments[1].performClick(nil)
    precondition(bench.mode.selectedSegment == 1 && bench.address.isHiddenOrHasHiddenAncestor)
    bench.fill(staticIP)
    precondition(bench.mode.selectedSegment == 0)
    verifyScopeByMode()
    let clip = bench.current.enclosingScrollView!.contentView
    precondition(bench.address.frame.width >= 170 && bench.mask.frame.width >= 170
                 && clip.bounds.contains(bench.primary.convert(bench.primary.bounds, to: clip)))
    bench.action()
    precondition(app.monitor.report?.phase == .draft && app.monitor.report?.target == staticIP)
    precondition(scopeLabels(in: root).isEmpty && bench.note.stringValue.contains("中断联网"),
                 "确认页应保留断网提示，避免重复编辑区的作用范围")
    precondition(!app.monitor.submit(), "直接调用监控提交也必须经确认")
    app.bench.action()
    precondition(confirmations == 1 && stub.writes == 0 && app.monitor.report?.phase == .draft)
    accepts = true
    app.bench.action()
    await waitFor("模拟静态 IPv4 生效", { app.monitor.report?.phase == .verified && stub.writes == 1 })
    await waitFor("已写入回退配置", {
        app.defaults.dictionary(forKey: app.recoveryKey)?[old.recoveryKey] != nil
    })
    app.setCatalog(app.listServices())
    precondition(app.selected?.config == staticIP && app.bench.restoreButton.isEnabled)
    app.bench.restore()
    precondition(app.monitor.report?.plan.restoring == true && app.monitor.report?.target == dhcp)
    app.bench.action()
    await waitFor("模拟恢复 DHCP", { app.monitor.report?.phase == .verified && stub.writes == 2 })
    precondition(confirmations == 3 && stub.read().config == dhcp)
    print("PASS Wi-Fi 列表、作用范围提示、DHCP→静态→恢复 DHCP、二次确认、默认出口保护、接口回读及临时路由隔离")
}
