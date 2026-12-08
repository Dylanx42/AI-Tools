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

@MainActor private func reviseDraftAfterCatalogRefresh() async throws {
    let fixture = Fixture()
    let wire = fixture.service
    let replacement = Service(locationID: wire.locationID, id: "replacement", name: "备用网卡", device: "en9",
                              enabled: true, ipv4Enabled: true, config: dhcp, current: dhcp, isEthernet: true)
    let suite = "local.ip-switcher.test.revise." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    var previous = SwitchReport(plan: ChangePlan(service: wire, target: wire.config))
    previous.phase = .verified
    let history = try JSONEncoder().encode(previous.snapshot)
    defaults.set(history, forKey: "lastOperationV13")

    let app = AppDelegate()
    app.defaults = defaults
    app.monitor = SwitchMonitor(authorize: { _ in fatalError("草稿回归无需授权") }, ledger: fixture.ledger)
    app.configure()
    app.setCatalog([wire])
    let bench = app.bench
    bench.address.stringValue = fixture.manual.address
    bench.destination.stringValue = "198.51.100.30"
    bench.nextHop.stringValue = "192.0.2.1"
    bench.saveName.stringValue = "预览草稿"
    bench.action()
    await eventually { app.monitor.report?.phase == .draft }
    let originalDraft = app.monitor.report?.id

    app.setCatalog([wire])
    bench.revise()
    check(bench.address.stringValue == fixture.manual.address && bench.destination.stringValue == "198.51.100.30" &&
          bench.nextHop.stringValue == "192.0.2.1" && bench.saveName.stringValue == "预览草稿", "同一服务刷新后应保留草稿")

    bench.action()
    await eventually { app.monitor.report?.phase == .draft && app.monitor.report?.id != originalDraft }
    app.setCatalog([replacement])
    check(app.selected?.recoveryKey == replacement.recoveryKey, "刷新后应选中备用网卡")
    bench.revise()
    check(app.monitor.report == nil && bench.primary.title == "预览方案", "切换网卡后应作废原草稿并返回编辑")
    check(defaults.data(forKey: "lastOperationV13") == history, "作废草稿不应覆盖上一次核对结果")
    check(bench.mode.selectedSegment == 1 && bench.address.stringValue == replacement.config.address &&
          bench.mask.stringValue == replacement.config.mask && bench.gateway.stringValue == replacement.config.router, "应加载备用网卡的 IPv4 配置")
    check([bench.destination, bench.nextHop, bench.saveName].allSatisfy { $0.stringValue.isEmpty } &&
          !bench.note.isHidden && bench.note.stringValue.contains("已清除原草稿"), "应清除路由与预设输入并提示")
}

@MainActor private func historyRouteTransferAfterRestart() throws {
    let fixture = Fixture()
    let wire = fixture.make(IPv4Configuration(values: fixture.original.values.merging(["Router": "192.0.2.254"]) { _, new in new }))
    let intent = try RouteIntent("198.51.100.30", "192.0.2.1", wire)
    var report = SwitchReport(plan: ChangePlan(service: wire, target: wire.config, route: .add(intent)))
    report.phase = .verified
    let suite = "local.ip-switcher.test.history-restart." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(try JSONEncoder().encode(report.snapshot), forKey: "lastOperationV13")

    let restarted = AppDelegate()
    restarted.defaults = defaults
    restarted.monitor = SwitchMonitor(authorize: { _ in fatalError("历史转发无需授权") }, ledger: fixture.ledger)
    let bench = restarted.bench
    bench.loadSampleFixturesForPreview()
    restarted.configure()
    restarted.setCatalog([wire])
    let previousTarget = "203.0.113.77"
    bench.mtrStore.targetInput = previousTarget

    func checkBlockedTransfer() {
        bench.recent()
        bench.onQuickTransferToTab(WorkbenchTab.mtr.rawValue)
        check(bench.selectedTabIndex == WorkbenchTab.network.rawValue && bench.mtrStore.targetInput == previousTarget &&
              !bench.note.isHidden && bench.note.stringValue.contains("缺少原目的地址"), "重启后缺少原路由目标时应提示并中止转发")
    }

    checkBlockedTransfer()
    check(restarted.monitor.prepare(ChangePlan(service: wire, target: wire.config)), "应可生成无关草稿")
    checkBlockedTransfer()
}

extension SwitchMonitor {
    @discardableResult func start(_ target: IPv4Configuration, on service: Service, completed: @escaping (WriteReceipt?) -> Void) -> Bool {
        guard prepare(ChangePlan(service: service, target: target)) else { return false }
        return submit(completed: completed)
    }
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

@main @MainActor enum Regression {
    static func main() {
        let app = NSApplication.shared
        let native = CommandLine.arguments.contains("--native")
        app.setActivationPolicy(native ? .accessory : .prohibited)
        Task {
            do {
                routes()
                runtime()
                try routeScenarios()
                try await reviseDraftAfterCatalogRefresh()
                try historyRouteTransferAfterRestart()
                try await workbenchFlow()
                await polling()
                try await v2ToolchainTests()
                try await pingTopRegressionTests()
                try diagnosticEvidenceTests()
                print("PASS all 1.3 candidate regressions")
                print("PASS all 2.1.0 workbench regressions")
                exit(0)
            } catch { print(error); exit(1) }
        }
        app.run()
        exit(2)
    }
}
