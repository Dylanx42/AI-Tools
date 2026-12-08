import AppKit
import Darwin
import SwiftUI

private let pingTopOfflineContext = LocalNetworkContext(
    capturedAt: Date(), defaultExitDescription: "离线测试",
    defaultExitDevice: nil, primaryIPv4: nil, interfaces: []
)

// 传 --pingtop-previews <目录> 可另外生成隐藏窗口的离线预览。
@MainActor
func pingTopRegressionTests() async throws {
    testPingTopSortingAndFiltering()
    testPingTopReviewCommand()
    testPingTopCumulativeCapacity()
    testPingTopProbeOutcomes()
    testPingTopPauseAndReset()
    try await testPingTopLayout()
    print("PASS PingTop 导入顺序、异常导出、IPv4 复核命令、满容量标准输入、本地探测失败与恢复、暂停与清零、64 行布局")
}

@MainActor
private func testPingTopSortingAndFiltering() {
    let store = PingTopStore()
    store.addTargetsFromText("zeta.lab\t192.0.2.20\nalpha.lab\t192.0.2.10")
    let initial = ["zeta.lab", "192.0.2.20", "alpha.lab", "192.0.2.10"]
    precondition(store.filteredAndSortedItems.map(\.targetInput) == initial)
    precondition(store.unmeasuredCount == 4 && store.items.allSatisfy { $0.state.label == "未测" })

    let ids = store.items.map(\.id)
    store.applyProbeResults([
        (ids[0], store.reserveProbeSequence(for: ids[0]), .success(.reply(rttMs: 1.5, sourceIP: "192.0.2.30"))),
        (ids[1], store.reserveProbeSequence(for: ids[1]), .success(.timeout)),
        (ids[2], store.reserveProbeSequence(for: ids[2]), .success(.reply(rttMs: 15, sourceIP: "192.0.2.40")))
    ])
    store.applyProbeResults([(ids[2], store.reserveProbeSequence(for: ids[2]), .success(.timeout))])

    store.sortByColumn(.host)
    precondition(store.filteredAndSortedItems.map(\.targetInput) == ["192.0.2.10", "192.0.2.20", "alpha.lab", "zeta.lab"])
    store.sortByColumn(.host)
    precondition(store.filteredAndSortedItems.first?.targetInput == "zeta.lab")
    store.sortByColumn(.loss)
    precondition(store.filteredAndSortedItems.map(\.targetInput) == ["zeta.lab", "alpha.lab", "192.0.2.20", "192.0.2.10"])
    store.sortByColumn(.loss)
    precondition(store.filteredAndSortedItems.last?.state == .pending, "未测目标无需参与任何方向的丢包率排序")

    store.abnormalOnly = true
    let filteredTargets = store.filteredAndSortedItems.map(\.targetInput)
    precondition(filteredTargets == ["192.0.2.20", "alpha.lab"])
    let report = ReportExporter.payload(from: store, context: pingTopOfflineContext)
    precondition(report.rows.compactMap { $0.cells["目标"] } == filteredTargets)
    store.searchQuery = "无响应"
    precondition(store.filteredAndSortedItems.map(\.targetInput) == ["192.0.2.20"])
    store.searchQuery = ""
    store.abnormalOnly = false
    store.sortByColumn(.inputOrder)
    precondition(store.filteredAndSortedItems.map(\.targetInput) == initial)
}

@MainActor
private func testPingTopReviewCommand() {
    let store = PingTopStore.sampleFixture()
    store.addTargetsFromText("core-pending.test")
    store.searchQuery = "core"
    store.sortAscending = false
    let report = ReportExporter.payload(from: store, context: pingTopOfflineContext)
    precondition(report.rows.compactMap { $0.cells["目标"] } == ["core-pending.test", "core-sw-01.lab"])
    precondition(report.equivalentCommands == ["fping -4 -l -p 1000 -I en8 -- core-pending.test 10.20.0.1"])
}

@MainActor
private func testPingTopCumulativeCapacity() {
    let store = PingTopStore()
    let limit = CIDRExpander.maxExpandedTargets
    let suffix = String(repeating: "a", count: 63) + ".lab"
    let first = (1...8_192).map { "target-\($0).\(suffix)" }.joined(separator: "\n")
    let second = (8_193..<limit).map { "target-\($0).\(suffix)" }.joined(separator: "\n")
    precondition(store.addTargetsFromText(first).added == 8_192)
    precondition(store.addTargetsFromText(second).added == 8_191)
    let result = store.addTargetsFromText("TARGET-1.\(suffix)\n192.0.2.0/30")
    precondition(store.totalCount == 16_384 && result.added == 1)
    precondition(store.items.last?.targetInput == "192.0.2.1")
    precondition(result.rejected.map(\.line) == ["192.0.2.2"] && store.statusMessage.contains("16384"))
    precondition(store.addTargetsFromText("target-1.\(suffix)").rejected.isEmpty)
    store.removeItem(id: store.items[0].id)
    precondition(store.addTargetsFromText("192.0.2.2").added == 1 && store.totalCount == limit)

    store.sortAscending = false
    let targets = store.items.reversed().map(\.targetInput).joined(separator: "\n")
    let report = ReportExporter.payload(from: store, context: pingTopOfflineContext)
    precondition(report.equivalentCommands == ["fping -4 -l -p 1000 -- <<'PINGTOP_TARGETS'\n\(targets)\nPINGTOP_TARGETS"])
}

@MainActor
private func testPingTopProbeOutcomes() {
    let store = PingTopStore()
    let target = "192.0.2.1"
    let otherTarget = "192.0.2.2"
    store.addTargetsFromText("\(target)\n\(otherTarget)")
    let id = store.items[0].id
    let otherID = store.items[1].id
    store.isRunning = true

    store.applyProbeResults([(id, store.reserveProbeSequence(for: id), .success(.reply(rttMs: 4, sourceIP: target)))])
    precondition(store.items.map(\.state) == [.alive, .pending])
    let healthyStats = store.items[0].stats
    for _ in 0..<2 {
        store.applyProbeResults([
            (id, store.reserveProbeSequence(for: id), .success(.unreachable(errno: ENETUNREACH))),
            (otherID, store.reserveProbeSequence(for: otherID), .failure(ICMPProberError.sessionClosed))
        ])
    }
    precondition(store.items.map(\.state.label) == ["本地失败", "本地失败"])
    precondition(store.aliveCount == 0 && store.abnormalCount == 2)
    precondition(store.items[0].stats == healthyStats && store.items[1].stats.samples.isEmpty)

    let failedItems = store.items
    let cancelled = store.reserveProbeSequence(for: id)
    store.applyProbeResults([(id, cancelled, .failure(CancellationError())), (id, cancelled, .success(.timeout))])
    precondition(store.items == failedItems)

    store.abnormalOnly = true
    store.searchQuery = "本地失败"
    precondition(store.filteredAndSortedItems.map(\.targetInput) == [target, otherTarget])
    let report = ReportExporter.payload(from: store, context: pingTopOfflineContext)
    precondition(report.rows[0].cells["状态"]?.contains("本地发送失败（errno \(ENETUNREACH)") == true)
    precondition(report.rows[1].cells["状态"]?.contains("ICMP 本地探测失败。ICMP 探测会话已关闭") == true)
    precondition(report.sampleCount == 1 && report.rows[1].cells["丢包率(%)"] == "—")

    let quick = QuickEntry()
    quick.updateActivity(store, running: [:])
    precondition(quick.statusTitle(unread: false) == " 2")

    store.applyProbeResults([(otherID, store.reserveProbeSequence(for: otherID), .success(.reply(rttMs: 6, sourceIP: otherTarget)))])
    precondition(store.items[1].state == .alive && store.items[1].probeFailure == nil)
    precondition(store.filteredAndSortedItems.map(\.targetInput) == [target])
    quick.updateActivity(store, running: [:])
    precondition(quick.statusTitle(unread: false) == " 1")

    store.applyProbeResults([(id, store.reserveProbeSequence(for: id), .success(.timeout))])
    let stats = store.items[0].stats
    precondition(store.items[0].state == .degraded && store.items[0].probeFailure == nil)
    precondition(stats.sent == 2 && stats.received == 1 && stats.lossPercent == 50)
    precondition(stats.samples.map(\.seq) == [1, 2] && stats.samples.map(\.rttMs) == [4, nil])
}

@MainActor
private func testPingTopPauseAndReset() {
    let store = PingTopStore()
    store.addTargetsFromText("192.0.2.1\n192.0.2.2")
    let pinned = store.items[0].id
    let active = store.items[1].id
    store.isRunning = true

    let beforeIndividualPause = store.reserveProbeSequence(for: pinned)
    let unaffected = store.reserveProbeSequence(for: active)
    store.togglePause(id: pinned)
    store.togglePause(id: pinned)
    store.applyProbeResults([
        (pinned, beforeIndividualPause, .success(.reply(rttMs: 4, sourceIP: "192.0.2.1"))),
        (active, unaffected, .success(.reply(rttMs: 6, sourceIP: "192.0.2.2")))
    ])
    precondition(store.items[0].stats.sent == 0 && store.items[1].stats.sent == 1)

    store.applyProbeResults([(active, store.reserveProbeSequence(for: active), .success(.unreachable(errno: ENETUNREACH)))])
    let failedState = store.items[1].state
    precondition(failedState.isAbnormal)
    store.togglePause(id: active)
    precondition(store.items[1].state == .paused && store.abnormalCount == 0)
    store.togglePause(id: active)
    precondition(store.items[1].state == failedState)

    store.togglePause(id: pinned)
    let beforeGlobalPause = store.reserveProbeSequence(for: active)
    store.pauseAll()
    store.addTargetsFromText("192.0.2.3")
    precondition(store.pausedCount == 3 && !store.items[2].isPaused)
    store.start()
    precondition(!store.isPausedAll && store.items.map(\.state) == [.paused, failedState, .pending])
    store.applyProbeResults([(active, beforeGlobalPause, .success(.timeout))])
    precondition(store.items[1].stats.sent == 1 && store.items[1].state == failedState)

    let beforeReset = store.reserveProbeSequence(for: active)
    store.clearStats()
    precondition(store.totalSent == 0 && store.items[1].state == .pending && store.items[1].probeFailure == nil)
    let afterReset = store.reserveProbeSequence(for: active)
    precondition(afterReset != beforeReset)
    store.applyProbeResults([(active, beforeReset, .success(.unreachable(errno: ENETUNREACH)))])
    precondition(store.items[1].state == .pending)
    store.applyProbeResults([
        (active, afterReset, .success(.reply(rttMs: 8, sourceIP: "192.0.2.2"))),
        (active, afterReset, .success(.timeout))
    ])
    precondition(store.items[1].state == .alive && store.items[1].probeFailure == nil)
    precondition(store.items[1].stats.samples.map(\.seq) == [1])
    precondition(store.items[1].stats.lastMs == 8)

    store.pauseAll()
    store.stop()
    precondition(!store.isRunning && !store.isPausedAll && store.items.map(\.state) == [.paused, .alive, .pending])
}

@MainActor
private func testPingTopLayout() async throws {
    let args = CommandLine.arguments
    let directory = args.firstIndex(of: "--pingtop-previews").flatMap { index in
        args.indices.contains(index + 1) ? URL(fileURLWithPath: args[index + 1], isDirectory: true) : nil
    }
    if let directory {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    let workbench = Workbench()
    let window = workbench.window
    let content = window.contentView!
    workbench.selectTab(1)
    window.appearance = NSAppearance(named: .aqua)
    window.setContentSize(NSSize(width: 676, height: 520))
    await settlePingTopLayout(content)

    let host = pingTopSubviews(content).compactMap { $0 as? NSHostingView<PingTopView> }.first!
    let textView = pingTopSubviews(host).compactMap { $0 as? NSTextView }.first!
    let editor = textView.enclosingScrollView!
    let viewport = editor.documentVisibleRect
    precondition(viewport.height >= 110 && textView.bounds.height >= viewport.height)
    let click = CGPoint(x: viewport.maxX - 12, y: viewport.maxY - 12)
    let point = textView.convert(click, to: editor.superview)
    precondition(editor.hitTest(point) === textView, "编辑区右下方留白应命中原生文本视图")
    try capturePingTop(host, in: directory, named: "PingTop-空白-676x520.png")

    window.appearance = NSAppearance(named: .darkAqua)
    window.setContentSize(NSSize(width: 1080, height: 720))
    await settlePingTopLayout(content)
    try capturePingTop(host, in: directory, named: "PingTop-空白-1080x720-深色.png")

    workbench.loadSampleFixturesForPreview()
    workbench.pingTopStore.addTargetsFromText((1...60).map { "192.0.2.\($0)" }.joined(separator: "\n"))
    precondition(workbench.pingTopStore.totalCount == 64)

    for (width, height) in [(676, 520), (1080, 720), (1440, 900)] {
        window.appearance = NSAppearance(named: .aqua)
        window.setContentSize(NSSize(width: width, height: height))
        await settlePingTopLayout(content)
        let list = pingTopSubviews(host).compactMap { $0 as? NSScrollView }.first { scroll in
            (scroll.documentView?.frame.height ?? 0) > scroll.contentSize.height + 400
        }!
        list.contentView.scroll(to: .zero)
        list.reflectScrolledClipView(list.contentView)
        await settlePingTopLayout(content)
        let bounds = host.convert(list.bounds, from: list)
        precondition(bounds.height > 120 && bounds.height < host.bounds.height - 135)
        precondition(host.bounds.contains(bounds), "滚动区域须受窗口约束")
        try capturePingTop(host, in: directory, named: "PingTop-64行-\(width)x\(height).png")

        if width == 676 {
            list.contentView.scroll(to: CGPoint(x: 0, y: 1_200))
            list.reflectScrolledClipView(list.contentView)
            await settlePingTopLayout(content)
            precondition(list.documentVisibleRect.minY > 900)
            precondition(host.convert(list.bounds, from: list) == bounds, "滚动列表不应移动其他区域")
            try capturePingTop(host, in: directory, named: "PingTop-64行-676x520-已滚动.png")
            window.appearance = NSAppearance(named: .darkAqua)
            await settlePingTopLayout(content)
            try capturePingTop(host, in: directory, named: "PingTop-64行-676x520-深色.png")
        }
    }
    precondition(!window.isVisible)
}

@MainActor
private func pingTopSubviews(_ view: NSView) -> [NSView] {
    [view] + view.subviews.flatMap(pingTopSubviews)
}

@MainActor
private func settlePingTopLayout(_ view: NSView) async {
    for _ in 0..<2 {
        view.layoutSubtreeIfNeeded()
        try? await Task.sleep(nanoseconds: 60_000_000)
    }
    view.layoutSubtreeIfNeeded()
}

@MainActor
private func capturePingTop(_ view: NSView, in directory: URL?, named filename: String) throws {
    guard let directory else { return }
    let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
    view.cacheDisplay(in: view.bounds, to: bitmap)
    let png = bitmap.representation(using: .png, properties: [:])!
    try png.write(to: directory.appendingPathComponent(filename))
}
