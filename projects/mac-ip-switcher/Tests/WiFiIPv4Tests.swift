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
    precondition(app.catalog.map(\.id) == ["wired", "wifi"] && app.selected?.id == "wired")
    app.bench.onDevice(old.recoveryKey)
    precondition(app.selected?.id == "wifi" && app.bench.current.stringValue.contains("无线"))
    precondition(app.bench.devices.selectedItem?.title.contains("无线") == true)
    precondition(!app.bench.destination.isEnabled && !app.bench.nextHop.isEnabled)
    app.bench.fill(staticIP)
    app.bench.action()
    precondition(app.monitor.report?.phase == .draft && app.monitor.report?.target == staticIP)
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
    print("PASS Wi-Fi 列表、DHCP→静态→恢复 DHCP、二次确认、默认出口保护、接口回读及临时路由隔离")
}
