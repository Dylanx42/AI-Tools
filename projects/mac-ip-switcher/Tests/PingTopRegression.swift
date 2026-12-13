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
    try testPingTopFilters()
    try testPingTopMaps()
    try testPingHandover()
    try testWorkbenchIcons()
    print("PASS 原生连通筛选、上线起点、矩阵与星图选取、清单核对、交接快照和图标")
    testPingTopSortingAndFiltering()
    testPingTopReviewCommand()
    try testPingTopCumulativeCapacity()
    try testPingTopTargetGroups()
    try testPingTopTargetGroupConcurrency()
    try testPingTopTargetGroupStorageLimit()
    try testPingTopTargetGroupCorruption()
    testPingTopProbeOutcomes()
    testPingTopPauseAndReset()
    try await testPingTopLayout()
    print("PASS PingTop 导入顺序、异常导出、IPv4 复核命令、满容量标准输入、本地探测失败与恢复、暂停与清零、64 行布局")
    print("PASS PingTop 目标组完整顺序、去重追加、监控拦截、独立实例写入、同名冲突、刷新与锁竞争")
    print("PASS PingTop 目标组 16384 个最长域名存取、容量拒绝、损坏保留与过期重建确认")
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
private func testPingTopCumulativeCapacity() throws {
    let fixture = try PingTopTargetGroupFixture()
    defer { fixture.cleanUp() }
    let store = PingTopStore(targetGroupsFile: fixture.file)
    let limit = CIDRExpander.maxExpandedTargets
    let suffix = String(repeating: "a", count: 63) + ".lab"
    store.addTargetsFromText("TARGET-2.\(suffix)\n192.0.2.3\n192.0.2.4")
    try store.saveTargetGroup(named: "容量测试")
    store.removeAllTargets()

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

    store.removeItem(id: store.items.last!.id)
    let existing = store.items
    let loaded = try store.loadTargetGroup(id: store.targetGroups[0].id)
    precondition(loaded.added == 1 && store.totalCount == limit)
    precondition(store.items.last?.targetInput == "192.0.2.3" && store.items.dropLast().elementsEqual(existing))
    precondition(loaded.rejected.map(\.line) == ["192.0.2.4"] && store.lastRejectedInputs.map(\.line) == ["192.0.2.4"])
    precondition(store.statusMessage.contains("16384") && !store.isRunning)
}

@MainActor
private func testPingTopTargetGroups() throws {
    let fixture = try PingTopTargetGroupFixture()
    defer { fixture.cleanUp() }
    let store = PingTopStore(targetGroupsFile: fixture.file)
    try store.refreshTargetGroups()
    precondition(store.targetGroups.isEmpty && store.damagedTargetGroupRevision == nil)
    try expectTargetGroupError(.emptyTargets) { try store.saveTargetGroup(named: "空列表") }

    let expected = ["zeta.lab", "192.0.2.120", "alpha.lab", "192.0.2.4", "192.0.2.5"]
    store.addTargetsFromText("zeta.lab\n192.0.2.120\nalpha.lab\n192.0.2.4/31")
    store.searchQuery = "无匹配"
    store.abnormalOnly = true
    store.sortColumn = .host
    store.sortAscending = false
    precondition(store.filteredAndSortedItems.isEmpty)
    try expectTargetGroupError(.invalidName) { try store.saveTargetGroup(named: " \n ") }
    precondition(!FileManager.default.fileExists(atPath: fixture.file.path))

    store.isRunning = true // Simulate an active monitor with no probe session.
    let beforeSave = store.items
    try store.saveTargetGroup(named: "  Core  ")
    try expectTargetGroupError(.duplicateName) { try store.saveTargetGroup(named: " core ") }
    try store.saveTargetGroup(named: "备用")
    precondition(store.targetGroups.map(\.name) == ["Core", "备用"])
    precondition(store.targetGroups[0].targets == expected && store.items == beforeSave && store.isRunning)
    precondition(store.abnormalOnly && store.searchQuery == "无匹配")

    let reopened = PingTopStore(targetGroupsFile: fixture.file)
    try reopened.refreshTargetGroups()
    precondition(reopened.targetGroups == store.targetGroups && reopened.items.isEmpty && !reopened.isRunning)
    let id = reopened.targetGroups[0].id
    try expectTargetGroupError(.duplicateName) { try reopened.renameTargetGroup(id: id, to: " 备用 ") }
    try reopened.renameTargetGroup(id: id, to: "  核心链路  ")
    let edited = PingTopStore(targetGroupsFile: fixture.file)
    try edited.refreshTargetGroups()
    precondition(edited.targetGroups[0] == PingTopTargetGroup(id: id, name: "核心链路", targets: expected))
    let startup = PingTopStore(targetGroupsFile: fixture.file)
    try expectTargetGroupError(.missingGroup) { try startup.openSavedGroup(named: "不存在的组") }
    try startup.openSavedGroup(named: "核心链路")
    precondition(startup.items.map(\.targetInput) == expected && !startup.isRunning && startup.totalSent == 0)
    edited.bufferCapacity = 60
    let firstLoad = try edited.loadTargetGroup(id: id)
    precondition(firstLoad.added == expected.count && firstLoad.rejected.isEmpty)
    precondition(edited.items.map(\.targetInput) == expected && !edited.isRunning)
    precondition(edited.items.allSatisfy { $0.state == .pending && $0.stats.sent == 0 && $0.stats.bufferCapacity == 60 })

    edited.removeAllTargets()
    edited.addTargetsFromText("existing.lab\nALPHA.lab")
    let duplicateID = edited.items[1].id
    edited.applyProbeResults([
        (duplicateID, edited.reserveProbeSequence(for: duplicateID), .success(.reply(rttMs: 3, sourceIP: "192.0.2.3")))
    ])
    precondition(edited.items[1].stats.sent == 1)
    edited.togglePause(id: duplicateID)
    edited.isRunning = true
    let beforeLoad = edited.items
    try expectTargetGroupError(.activeMonitor) { try edited.loadTargetGroup(id: id) }
    precondition(edited.isRunning && !edited.isPausedAll && edited.items == beforeLoad)
    edited.pauseAll()
    let pausedItems = edited.items
    let newTargets = expected.filter { $0 != "alpha.lab" }
    let pausedLoad = try edited.loadTargetGroup(id: id)
    precondition(pausedLoad.added == newTargets.count && pausedLoad.rejected.isEmpty)
    precondition(edited.isRunning && edited.isPausedAll && edited.items.prefix(2).elementsEqual(pausedItems))
    precondition(edited.items.dropFirst(2).map(\.targetInput) == newTargets)
    precondition(edited.items.dropFirst(2).allSatisfy { $0.state == .paused && !$0.isPaused && $0.stats.sent == 0 })

    let beforeDelete = edited.items
    let duplicateLoad = try edited.loadTargetGroup(id: id)
    precondition(duplicateLoad.added == 0 && duplicateLoad.rejected.isEmpty && edited.items == beforeDelete)
    try edited.deleteTargetGroup(id: id)
    precondition(edited.items == beforeDelete && edited.isPausedAll && edited.isRunning)
    try expectTargetGroupError(.missingGroup) { try edited.loadTargetGroup(id: id) }
    let afterDelete = PingTopStore(targetGroupsFile: fixture.file)
    try afterDelete.refreshTargetGroups()
    precondition(afterDelete.targetGroups.map(\.name) == ["备用"])
    try afterDelete.deleteTargetGroup(id: afterDelete.targetGroups[0].id)
    try reopened.refreshTargetGroups()
    precondition(reopened.targetGroups.isEmpty && reopened.damagedTargetGroupRevision == nil)
}

@MainActor
private func testPingTopTargetGroupConcurrency() throws {
    let fixture = try PingTopTargetGroupFixture()
    defer { fixture.cleanUp() }
    let first = PingTopStore(targetGroupsFile: fixture.file)
    let second = PingTopStore(targetGroupsFile: fixture.file)
    try first.refreshTargetGroups()
    try second.refreshTargetGroups()
    first.addTargetsFromText("first.lab")
    second.addTargetsFromText("second.lab")

    try first.saveTargetGroup(named: "Core")
    let coreID = first.targetGroups[0].id
    precondition(second.targetGroups.isEmpty)
    try second.saveTargetGroup(named: "Backup")
    let backupID = second.targetGroups[1].id
    precondition(second.targetGroups.map(\.targets) == [["first.lab"], ["second.lab"]])
    precondition(first.targetGroups.map(\.name) == ["Core"])

    try expectTargetGroupError(.duplicateName) { try first.saveTargetGroup(named: " backup ") }
    precondition(first.targetGroups == second.targetGroups)
    try second.saveTargetGroup(named: "Edge")
    try expectTargetGroupError(.duplicateName) { try first.renameTargetGroup(id: coreID, to: "EDGE") }
    try first.renameTargetGroup(id: coreID, to: "Site Core")
    precondition(second.targetGroups[0].name == "Core")
    try second.deleteTargetGroup(id: backupID)
    precondition(second.targetGroups.map(\.name) == ["Site Core", "Edge"])
    try expectTargetGroupError(.missingGroup) { try first.renameTargetGroup(id: backupID, to: "旧组") }
    try expectTargetGroupError(.missingGroup) { try first.deleteTargetGroup(id: backupID) }
    precondition(first.targetGroups == second.targetGroups)

    do {
        let lock = open(fixture.file.path + ".lock", O_RDWR | O_NOFOLLOW)
        precondition(lock >= 0)
        defer { close(lock) }
        precondition(flock(lock, LOCK_EX | LOCK_NB) == 0)
        try expectTargetGroupError(.storageBusy) { try second.saveTargetGroup(named: "锁释放后") }
        try first.refreshTargetGroups()
        precondition(first.targetGroups.map(\.name) == ["Site Core", "Edge"])
    }
    try second.saveTargetGroup(named: "锁释放后")
    try first.refreshTargetGroups()
    precondition(first.targetGroups == second.targetGroups)
    precondition(first.targetGroups.map(\.name) == ["Site Core", "Edge", "锁释放后"])
}

@MainActor
private func testPingTopTargetGroupStorageLimit() throws {
    let fixture = try PingTopTargetGroupFixture()
    defer { fixture.cleanUp() }
    let store = PingTopStore(targetGroupsFile: fixture.file)
    let suffix = [63, 63, 61].map { "." + String(repeating: "a", count: $0) }.joined()
    let targets = (1...CIDRExpander.maxExpandedTargets).map { index in
        let prefix = "target-\(index)"
        return prefix + String(repeating: "x", count: 63 - prefix.utf8.count) + suffix
    }
    precondition(targets.allSatisfy { $0.utf8.count == 253 })
    let imported = store.addTargetsFromText(targets.joined(separator: "\n"))
    precondition(imported.added == targets.count && imported.rejected.isEmpty)
    try store.saveTargetGroup(named: "满载组")

    let reopened = PingTopStore(targetGroupsFile: fixture.file)
    try reopened.refreshTargetGroups()
    precondition(reopened.targetGroups == store.targetGroups && reopened.targetGroups[0].targets == targets)
    let loaded = try reopened.loadTargetGroup(id: reopened.targetGroups[0].id)
    precondition(loaded.added == targets.count && loaded.rejected.isEmpty)
    precondition(reopened.items.map(\.targetInput) == targets)

    let stored = try Data(contentsOf: fixture.file)
    try expectTargetGroupError(.storageCapacityExceeded) { try reopened.saveTargetGroup(named: "超出总量") }
    let afterRejectedSave = try Data(contentsOf: fixture.file)
    precondition(afterRejectedSave == stored && reopened.targetGroups == store.targetGroups)

    // Even valid JSON padded beyond the byte limit must be rejected on read.
    var oversized = stored
    oversized.append(Data(repeating: 0x20, count: PingTopTargetGroupStorage.maxBytes + 1 - stored.count))
    try oversized.write(to: fixture.file, options: .atomic)
    try reopened.refreshTargetGroups()
    precondition(reopened.targetGroups.isEmpty && reopened.damagedTargetGroupRevision != nil)
    try expectTargetGroupError(.unreadableStorage) { try reopened.saveTargetGroup(named: "未确认重建") }
    let afterOversizedSave = try Data(contentsOf: fixture.file)
    precondition(afterOversizedSave == oversized)
}

@MainActor
private func testPingTopTargetGroupCorruption() throws {
    let fixture = try PingTopTargetGroupFixture()
    defer { fixture.cleanUp() }
    let first = PingTopStore(targetGroupsFile: fixture.file)
    let second = PingTopStore(targetGroupsFile: fixture.file)
    first.addTargetsFromText("192.0.2.10")
    second.addTargetsFromText("192.0.2.11")
    try first.saveTargetGroup(named: "原组")
    let originalID = first.targetGroups[0].id
    try second.refreshTargetGroups()

    try Data("\"类型错误\"".utf8).write(to: fixture.file, options: .atomic)
    try first.refreshTargetGroups()
    precondition(first.targetGroups.isEmpty && first.damagedTargetGroupRevision != nil)
    let noTargets = PingTopTargetGroup(id: UUID(), name: "缺少目标", targets: [])
    try JSONEncoder().encode([noTargets]).write(to: fixture.file, options: .atomic)
    try first.refreshTargetGroups()
    precondition(first.targetGroups.isEmpty && first.damagedTargetGroupRevision != nil)

    let malformed = Data("{".utf8)
    try malformed.write(to: fixture.file, options: .atomic)
    precondition(second.targetGroups.map(\.id) == [originalID])
    try expectTargetGroupError(.unreadableStorage) { try second.saveTargetGroup(named: "重建组") }
    try expectTargetGroupError(.unreadableStorage) { try second.renameTargetGroup(id: originalID, to: "旧组") }
    try expectTargetGroupError(.unreadableStorage) { try second.deleteTargetGroup(id: originalID) }
    let afterRejectedEdits = try Data(contentsOf: fixture.file)
    precondition(afterRejectedEdits == malformed, "未确认重建时须保留原记录")
    let staleRevision = second.damagedTargetGroupRevision!

    let anotherMalformed = Data("[".utf8)
    try anotherMalformed.write(to: fixture.file, options: .atomic)
    try second.refreshTargetGroups()
    try expectTargetGroupError(.storageChanged) {
        try second.saveTargetGroup(named: "过期确认", replacing: staleRevision)
    }
    let afterStaleConfirmation = try Data(contentsOf: fixture.file)
    precondition(afterStaleConfirmation == anotherMalformed)

    let revision = second.damagedTargetGroupRevision!
    try first.refreshTargetGroups()
    precondition(first.damagedTargetGroupRevision == revision)
    try first.saveTargetGroup(named: "已重建", replacing: revision)
    try first.saveTargetGroup(named: "重建后新增")
    let repaired = try Data(contentsOf: fixture.file)
    try expectTargetGroupError(.storageChanged) {
        try second.saveTargetGroup(named: "不得覆盖", replacing: revision)
    }
    let afterConcurrentRepair = try Data(contentsOf: fixture.file)
    precondition(afterConcurrentRepair == repaired)
    precondition(second.damagedTargetGroupRevision == nil && second.targetGroups == first.targetGroups)
    precondition(second.targetGroups.map(\.name) == ["已重建", "重建后新增"])
    precondition(second.targetGroups.map(\.targets) == [["192.0.2.10"], ["192.0.2.10"]])
}

private struct PingTopTargetGroupFixture {
    let directory: URL
    var file: URL { directory.appendingPathComponent("groups.json") }

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pingtop-groups-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    func cleanUp() {
        let files = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard (try? directory.resourceValues(forKeys: keys).isSymbolicLink) == false,
              let entries = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)),
              entries.allSatisfy({ entry in
                  guard ["groups.json", "groups.json.lock"].contains(entry.lastPathComponent),
                        let values = try? entry.resourceValues(forKeys: keys) else { return false }
                  return values.isRegularFile == true && values.isSymbolicLink == false
              }) else { return }
        try? files.removeItem(at: directory)
    }
}

private func expectTargetGroupError(_ expected: PingTopTargetGroupError, _ action: () throws -> Void) throws {
    do {
        try action()
        preconditionFailure("应拒绝目标组操作")
    } catch let error as PingTopTargetGroupError {
        precondition(error == expected, "目标组操作返回了不同的错误")
    }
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
    workbench.loadSampleFixturesForPreview()
    workbench.pingTopStore.removeAllTargets()
    workbench.pingTopStore.statusMessage = "就绪"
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
    let store = workbench.pingTopStore
    store.scopedIDs = Set(store.items.prefix(60).map(\.id))
    let selected = store.filteredAndSortedItems.map(\.id)
    let previous = store.items
    for (width, height) in [(676, 520), (1080, 720), (1440, 900)] {
        window.setContentSize(NSSize(width: width, height: height))
        for mode in [PingPresentation.matrix, .orbit, .list] {
            store.presentation = mode
            await settlePingTopLayout(content)
            precondition(store.filteredAndSortedItems.map(\.id) == selected && store.items == previous)
            precondition(host.bounds.width <= CGFloat(width) && host.bounds.height <= CGFloat(height))
            if mode != .list {
                try capturePingTop(host, in: directory, named: "PingTop-\(mode.rawValue)-\(width)x\(height).png")
            }
        }
    }
    precondition(!window.isVisible)
    try await testPingTopTargetGroupsLayout(availableSize: window.contentMinSize, previews: directory)
}

@MainActor
private func testPingTopTargetGroupsLayout(availableSize: NSSize, previews: URL?) async throws {
    let fixture = try PingTopTargetGroupFixture()
    defer { fixture.cleanUp() }
    let store = PingTopStore(targetGroupsFile: fixture.file)
    let host = NSHostingView(rootView: PingTopTargetGroupsPanel(store: store) {}.background(.background))
    let window = NSWindow(
        contentRect: CGRect(origin: .zero, size: availableSize), styleMask: .borderless,
        backing: .buffered, defer: false
    )
    window.appearance = NSAppearance(named: .aqua)
    window.contentView = host

    func checkLayout(_ filename: String) async throws {
        await settlePingTopLayout(host)
        let size = host.fittingSize
        precondition(size.width > 0 && size.width <= availableSize.width)
        precondition(size.height > 0 && size.height <= availableSize.height)
        window.setContentSize(size)
        await settlePingTopLayout(host)
        try capturePingTop(host, in: previews, named: filename)
        precondition(!window.isVisible)
    }

    try await checkLayout("PingTop-常用目标组-空态.png")
    store.addTargetsFromText("192.0.2.1")
    try await checkLayout("PingTop-常用目标组-保存编辑.png")
    for index in 1...8 {
        try store.saveTargetGroup(named: "巡检 \(index) " + String(repeating: "长名称", count: 25))
    }
    store.isRunning = true
    try await checkLayout("PingTop-常用目标组-运行中.png")
    store.pauseAll()
    try await checkLayout("PingTop-常用目标组-已暂停.png")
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
