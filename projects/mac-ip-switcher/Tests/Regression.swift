import AppKit
import Darwin
import Foundation

private func check(_ condition: @autoclosure () -> Bool, _ message: String, line: UInt = #line) {
    if !condition() { fatalError("Line \(line): \(message)") }
}

private let empty = IPv4Configuration(values: [:])
private let dhcp = IPv4Configuration(values: ["ConfigMethod": "DHCP", "DHCPClientID": "field"])
private let manual = dhcp.settingManual(ManualIPv4(address: "192.0.2.254", mask: "255.255.255.0", gateway: "")!)
private let wifi = DefaultExit.interface("en7", wifi: true)
private let ethernet = DefaultExit.interface("en3", wifi: false)

private func routeRow(_ index: UInt16, flags: Int32 = RTF_UP, mask: [UInt8] = [0,0,0,0]) -> Data {
    var header = rt_msghdr()
    let destination: [UInt8] = [16, UInt8(AF_INET)] + Array(repeating: 0, count: 14)
    header.rtm_version = UInt8(RTM_VERSION)
    header.rtm_index = index
    header.rtm_addrs = 1 << RTAX_DST | 1 << RTAX_NETMASK
    header.rtm_flags = flags
    header.rtm_msglen = UInt16(MemoryLayout<rt_msghdr>.size + destination.count + mask.count)
    var data = withUnsafeBytes(of: &header) { Data($0) }
    data.append(contentsOf: destination + mask)
    return data
}

private func routes() {
    func parse(_ data: Data) -> DefaultExit { DefaultExit.parse(data) { $0 == 7 ? wifi : ethernet } }
    let scoped = routeRow(3, flags: RTF_UP | RTF_IFSCOPE)
    check(parse(scoped + routeRow(7)) == wifi, "scoped default must not win")
    check(parse(scoped) == .absent, "scoped only")
    check(parse(Data()) == .absent, "empty complete table")
    check(parse(routeRow(3)) == ethernet, "non-Wi-Fi")
    check(parse(routeRow(7, mask: [8,0,0,0,128,0,0,0])) == .absent, "0/1 is not default")
    check(parse(routeRow(7, flags: RTF_UP | RTF_HOST)) == .absent, "0.0.0.0/32")
    check(parse(routeRow(7) + routeRow(3)) == .unknown, "ambiguous defaults")
    check(parse(Data(routeRow(7).dropLast())) == .unknown, "truncated table")
    check(wifi.comparison(to: ethernet).contains("已变化"), "Wi-Fi to Ethernet")
    check(ethernet.comparison(to: .absent).contains("已变化"), "default removed")
    check(DefaultExit.absent.comparison(to: wifi).contains("已变化"), "default added")
    check(wifi.comparison(to: wifi).contains("未变化"), "same interface")
    for (before, after) in [(DefaultExit.unknown, wifi), (wifi, .unknown), (.unknown, .unknown)] {
        check(before.comparison(to: after).contains("无法判断"), "unknown baseline or result")
    }
    print("PASS kernel IPv4 table fixtures and before/after exit comparisons")
}

private func runtime() {
    func state(_ config: IPv4Configuration, _ live: IPv4Configuration, _ link: Bool?,
               _ lease: InterfaceRuntime.Lease, _ expired: Bool) -> InterfaceRuntime {
        InterfaceRuntime.classify(config: config, live: live, link: link, lease: lease, expiredWindow: expired)
    }
    let apipa = IPv4Configuration(values: ["Addresses": ["169.254.1.2"]])
    check(state(manual, manual, true, .absent, true) == .ready(manual.address), "gateway-free static")
    check(state(manual, empty, true, .absent, true) == .unknown, "configured but not live")
    check(state(manual, manual, false, .absent, false) == .disconnected, "down with stale address")
    check(state(dhcp, empty, true, .absent, false) == .waitingDHCP, "awaiting lease")
    check(state(dhcp, apipa, true, .absent, true) == .noLease, "self-assigned after deadline")
    check(state(dhcp, manual, true, .absent, false) == .waitingDHCP, "old manual address is not lease evidence")
    check(state(dhcp, manual, true, .valid, true) == .ready(manual.address), "leased address")
    check(state(dhcp, empty, nil, .absent, true) == .unknown, "no link evidence")
    check(state(dhcp, manual, true, .unknown, true) == .unknown, "unreadable lease")
    let now = Date(), start = now.addingTimeInterval(-60)
    check(InterfaceRuntime.leaseState(nil, now: now) == .absent, "no DHCP info")
    check(InterfaceRuntime.leaseState(["LeaseStartTime": start] as CFDictionary, now: now) == .valid, "infinite lease")
    check(InterfaceRuntime.leaseState(["LeaseStartTime": start, "LeaseExpirationTime": now] as CFDictionary, now: now) == .absent, "expired lease")
    print("PASS static without router, link, DHCP lease acquisition/expiry and missing evidence")
}

@MainActor private func eventually(_ test: () -> Bool) async {
    let end = ProcessInfo.processInfo.systemUptime + 3
    while !test(), ProcessInfo.processInfo.systemUptime < end { try? await Task.sleep(nanoseconds: 5_000_000) }
    check(test(), "timed out")
}

private final class Fixture {
    var service = Service(locationID: "lab", id: "wired", name: "现场 A", device: "en3",
                          enabled: true, ipv4Enabled: true, config: dhcp, current: empty,
                          usb: "Gigabit adapter", hardwareAddress: "02:00:00:00:00:01", linkActive: true)
    var writes = 0
    var fail = false
    func write(_ desired: IPv4Configuration, _ selected: Service) throws -> Bool {
        check(selected.recoveryKey == service.recoveryKey, "wrong target")
        writes += 1
        if fail { throw IPv4WriteError.system("测试写入", 123) }
        if desired == service.config { return false }
        service = Service(locationID: service.locationID, id: service.id, name: service.name, device: service.device,
                          enabled: true, ipv4Enabled: true, config: desired, current: empty,
                          usb: service.usb, hardwareAddress: service.hardwareAddress, linkActive: false)
        return true
    }
}

@MainActor private func menus() async throws {
    let fixture = Fixture()
    let app = AppDelegate()
    let domain = "local.ip-switcher.regression." + UUID().uuidString
    let defaults = UserDefaults(suiteName: domain)!
    defer { defaults.removePersistentDomain(forName: domain) }
    app.defaults = defaults
    app.listServices = { [fixture] in [fixture.service] }
    app.monitor = SwitchMonitor(duration: 0, write: fixture.write, route: { wifi }, runtime: { _, _ in .disconnected })
    app.presentResult = {}
    // Decode the same persisted representation that shipped in 1.0/1.1.1.
    let data = Data(#"[{"id":"p1","serviceID":"wired","name":"备选","address":"192.0.2.10","mask":"255.255.255.0","router":"192.0.2.1"},{"id":"p2","serviceID":"wired","name":"直连","address":"192.0.2.254","mask":"255.255.255.0","router":""}]"#.utf8)
    defaults.set(data, forKey: app.defaultsKey)
    app.presets = try JSONDecoder().decode([Preset].self, from: defaults.data(forKey: app.defaultsKey)!)
    let noRouter = Data(#"{"id":"a","serviceID":"wired","name":"现场","address":"192.0.2.1","mask":"255.255.255.0"}"#.utf8)
    let older = try JSONDecoder().decode(Preset.self, from: noRouter)
    check(older.router.isEmpty, "optional missing gateway")
    let root = NSMenu()
    func wiredMenu() -> NSMenu {
        app.renderMenu(root, services: [fixture.service])
        let card = root.items.first { $0.title.contains("USB 有线") && $0.title.contains("en3") }!
        return card.submenu!
    }
    func select(_ action: Selector, id: String) {
        let menu = wiredMenu()
        let item = menu.items.first { $0.action == action && ($0.representedObject as? ServiceAction)?.id == id }!
        check(item.isEnabled && item.target === app, "menu target unavailable")
        menu.performActionForItem(at: menu.index(of: item))
    }
    var preview = ""
    app.confirm = { _, detail in preview = detail; return false }
    select(#selector(AppDelegate.applyPreset(_:)), id: "p2")
    check(preview.contains("DHCP") && preview.contains(manual.address) && preview.contains("网关 无"), "comparison")
    check(fixture.writes == 0 && app.monitor.report == nil, "cancel does not write")
    app.confirm = { _, _ in true }
    select(#selector(AppDelegate.applyPreset(_:)), id: "p2")
    await eventually { app.monitor.report?.after != nil }
    check(app.monitor.report?.receipt == .verified && app.monitor.report?.runtime == .disconnected, "independent facts")
    check(fixture.service.config == manual && fixture.service.config.values["Router"] == nil, "old preset roundtrip")
    check(app.previousConfiguration(for: fixture.service) == dhcp, "rollback checkpoint")
    let firstPreset = wiredMenu().items.first { $0.action == #selector(AppDelegate.applyPreset(_:)) }
    check(firstPreset?.title.contains("上次使用：直连") == true, "recent preset pinned")
    check(app.monitor.report?.diagnostic.contains("Wi-Fi（en7）（未变化）") == true, "copyable report")
    let args = CommandLine.arguments
    var screenshot: URL?
    if let index = args.firstIndex(of: "--render-fixture"), index + 1 < args.count {
        screenshot = URL(fileURLWithPath: args[index + 1])
    }
    try checkPanel(app.monitor.report!, screenshot: screenshot)
    select(#selector(AppDelegate.restorePrevious(_:)), id: "wired")
    await eventually { app.monitor.report?.after != nil }
    check(fixture.service.config == dhcp && app.previousConfiguration(for: fixture.service) == manual, "restore from real menu action")
    fixture.fail = true
    select(#selector(AppDelegate.applyPreset(_:)), id: "p1")
    await eventually { app.monitor.report?.after != nil }
    guard case .failed = app.monitor.report?.receipt else { fatalError("failure claimed success") }
    check(app.previousConfiguration(for: fixture.service) == manual, "failure overwrote recovery")
    check(fixture.service.config == dhcp && defaults.data(forKey: app.defaultsKey) == data, "failure changed configuration or preset")
    fixture.fail = false
    app.runEditor = { alert in
        let fields = alert.accessoryView!.subviews.compactMap { $0 as? NSTextField }.filter(\.isEditable)
        let values = ["IP 地址": "192.0.2.200", "子网掩码": "255.255.255.0", "网关（可选）": "", "保存名称": "机房"]
        check(fields.count == values.count, "manual editor fields")
        for field in fields { field.stringValue = values[field.accessibilityLabel()!]! }
        return .alertFirstButtonReturn
    }
    select(#selector(AppDelegate.editManual(_:)), id: "wired")
    await eventually { app.monitor.report?.after != nil }
    check(fixture.service.config.address == "192.0.2.200" && fixture.service.config.values["Router"] == nil, "manual editor")
    check(app.presets.last?.name == "机房" && app.presets.last?.router == "", "named preset persisted")
    let encoded = try JSONDecoder().decode([Preset].self, from: defaults.data(forKey: app.defaultsKey)!)
    check(encoded.count == 3 && encoded.last?.router == "", "existing presets retained")
    select(#selector(AppDelegate.setDHCP(_:)), id: "wired")
    await eventually { app.monitor.report?.after != nil }
    check(fixture.service.config == dhcp && app.previousConfiguration(for: fixture.service)?.address == "192.0.2.200", "DHCP menu")
    for index in 0..<4 {
        app.presets.append(Preset(serviceID: fixture.service.id, name: "额外配置 \(index)",
                                  address: "192.0.2.1", mask: "255.255.255.0", router: ""))
    }
    let compact = wiredMenu()
    check(compact.items.filter { $0.action == #selector(AppDelegate.applyPreset(_:)) }.count == 3, "preset list crowded out actions")
    check(compact.items.first { $0.title.hasPrefix("更多预设") }?.submenu?.items.count == 4, "other presets unreachable")
    print("PASS manual editor → save empty gateway → DHCP → recovery snapshot")
    print("PASS AppKit USB menu → legacy preset → cancel/apply → results → recent preset → restore → writer failure")
}

@MainActor private func polling() async {
    let fixture = Fixture()
    let monitor = SwitchMonitor(duration: 0.06, interval: 0.02, write: { _, _ in true }, route: { .absent },
                                runtime: { _, ended in ended ? .noLease : .waitingDHCP })
    var states: [InterfaceRuntime] = []
    monitor.didUpdate = { if let runtime = monitor.report?.runtime { states.append(runtime) } }
    monitor.start(dhcp, on: fixture.service) { _ in }
    check(!monitor.start(manual, on: fixture.service) { _ in }, "concurrent write")
    await eventually { monitor.report?.runtime == .waitingDHCP }
    for _ in 0..<10 { monitor.refresh() }
    await eventually { monitor.report?.runtime == .noLease }
    let samples = states.count
    try? await Task.sleep(nanoseconds: 100_000_000)
    check(states.count == samples && monitor.report?.receipt == .verified, "bounded observation")
    monitor.refresh()
    await eventually { states.count > samples }
    let gate = ReadGate<Int>()
    let release = DispatchSemaphore(value: 0)
    let expired = await gate.read(timeout: 0.02, fallback: -1) { release.wait(); return 1 }
    let busy = await gate.read(fallback: -1) { fatalError("duplicate stalled read") }
    release.signal()
    check(expired == -1 && busy == -1, "observation timeout")
    check(WriteReceipt.attempt { throw IPv4WriteError.uncertain("回读不可用") } == .uncertain("回读不可用"), "uncertain receipt")
    check(WriteReceipt.attempt { false } == .alreadyMatched, "no-op")
    var routeSamples = 0
    let acquired = SwitchMonitor(duration: 0.06, interval: 0.02, write: { _, _ in true }, route: {
        defer { routeSamples += 1 }
        return routeSamples == 0 ? wifi : ethernet
    }, runtime: { _, final in final ? .ready("192.0.2.42") : .waitingDHCP })
    acquired.start(dhcp, on: fixture.service) { _ in }
    await eventually { acquired.report?.runtime == .waitingDHCP }
    await eventually { acquired.report?.runtime == .ready("192.0.2.42") }
    check(acquired.report?.receipt == .verified && acquired.report?.before == wifi && acquired.report?.after == ethernet, "lease arrived with changed exit")
    let slowRoute = DispatchSemaphore(value: 0)
    let independent = SwitchMonitor(duration: 0, write: { _, _ in false }, route: {
        _ = slowRoute.wait(timeout: .now() + 2.5)
        return wifi
    }, runtime: { _, _ in .ready(manual.address) })
    independent.start(manual, on: fixture.service) { _ in }
    await eventually { independent.report?.after != nil }
    slowRoute.signal()
    check(independent.report?.before == .unknown && independent.report?.after == .unknown, "route timeout")
    check(independent.report?.receipt == .alreadyMatched && independent.report?.runtime == .ready(manual.address), "slow route corrupted other facts")
    print("PASS nonblocking wait → timeout → manual refresh, concurrent writes, slow read coalescing and uncertain readback")
}

@MainActor private func catalog() async {
    let app = AppDelegate()
    let fixture = Fixture().service
    let release = DispatchSemaphore(value: 0)
    var calls = 0
    app.listServices = {
        precondition(!Thread.isMainThread)
        calls += 1
        _ = release.wait(timeout: .now() + 1)
        return [fixture]
    }
    let menu = NSMenu()
    app.menuNeedsUpdate(menu)
    check(app.catalog == nil && menu.items.contains { $0.title.contains("正在读取") }, "cold menu did not open")
    for _ in 0..<5 { app.menuNeedsUpdate(menu) }
    release.signal()
    await eventually { app.catalog?.count == 1 }
    app.menuNeedsUpdate(menu)
    check(calls == 1 && menu.items.contains { $0.title.contains("en3") }, "warm menu coalescing")
    print("PASS cold menu opens immediately, repeated opens coalesce, warm menu renders cached USB")
}

@main @MainActor enum Regression {
    static func main() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        routes()
        runtime()
        try await menus()
        await polling()
        await catalog()
        if CommandLine.arguments.contains("--local-menu") { checkLocalMenu() }
    }
}
