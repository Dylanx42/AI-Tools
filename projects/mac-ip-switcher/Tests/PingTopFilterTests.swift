import Combine
import Foundation

@MainActor
func testPingTopFilters() throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("pingtop-filters-" + UUID().uuidString, isDirectory: true)
    try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        if directory.resolvingSymlinksInPath().path == directory.path,
           let entries = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)),
           entries.allSatisfy({ entry in
               guard ["groups.json", "groups.json.lock"].contains(entry.lastPathComponent),
                     let values = try? entry.resourceValues(forKeys: keys) else { return false }
               return values.isRegularFile == true && values.isSymbolicLink == false
           }) {
            try? files.removeItem(at: directory)
        }
    }
    let file = directory.appendingPathComponent("groups.json")
    let store = PingTopStore(targetGroupsFile: file)
    let monitor = store.objectWillChange.sink {
        // Force cache reads while @Published is still delivering the previous value.
        _ = store.filteredAndSortedItems
        _ = store.scopedItems
        _ = store.filterCounts
        _ = store.totalSent
        _ = store.chartItems
    }
    defer { monitor.cancel() }

    let targets = [10, 2, 11, 3, 4, 5, 6].map { "192.0.2.\($0)" }
    precondition(store.addTargetsFromText(targets.joined(separator: "\n")).added == targets.count)
    let ids = store.items.map(\.id)
    let recovered = ids[0], healthy = ids[1], timedOut = ids[2], paused = ids[3]
    let failed = ids[4], pending = ids[5], down = ids[6]
    let reply = ICMPProbeOutcome.reply(rttMs: 2, sourceIP: "192.0.2.1")
    func record(_ results: [(UUID, Result<ICMPProbeOutcome, Error>)]) {
        store.applyProbeResults(results.map { ($0.0, store.reserveProbeSequence(for: $0.0), $0.1) })
    }

    record([(recovered, .success(.timeout)), (healthy, .success(reply)), (timedOut, .success(reply)),
            (paused, .success(reply)), (failed, .success(reply)), (down, .success(.timeout))])
    record([(recovered, .success(reply)), (timedOut, .success(.timeout)), (failed, .failure(ICMPProberError.sessionClosed))])
    store.togglePause(id: paused)
    precondition(store.items.map(\.state) == [.degraded, .alive, .degraded, .paused,
                                               .probeError("ICMP 本地探测失败。\(ICMPProberError.sessionClosed.localizedDescription)"),
                                               .pending, .unreachable])
    store.bufferCapacity = 5
    precondition(store.bufferCapacity == 10 && store.items.allSatisfy { $0.stats.bufferCapacity == 10 })
    store.toggleChartSelection(id: pending)
    precondition(store.chartItems.contains { $0.id == pending })
    precondition(store.filterCounts == [.all: 7, .online: 2, .clean: 1, .review: 6, .abnormal: 4])
    store.resultFilter = .online
    precondition(store.filteredAndSortedItems.map(\.id) == [recovered, healthy])
    store.resultFilter = .clean
    precondition(store.filteredAndSortedItems.map(\.id) == [healthy])
    store.resultFilter = .review
    precondition(store.filteredAndSortedItems.map(\.id) == ids.filter { $0 != healthy })
    store.abnormalOnly = true
    precondition(store.resultFilter == .abnormal && store.filteredAndSortedItems.map(\.id) == [recovered, timedOut, failed, down])
    store.abnormalOnly = false
    precondition(store.resultFilter == .all)

    store.scopedIDs = []
    precondition(store.scopedItems.isEmpty && store.filterCounts.values.allSatisfy { $0 == 0 })
    store.scopedIDs = [recovered, healthy, paused, pending]
    store.sortColumn = .host
    store.searchQuery = " 暂停\n"
    precondition(store.scopedItems.map(\.id) == [paused] && store.filterCounts[.review] == 1)
    store.searchQuery = " 192.0.2. "
    precondition(store.scopedItems.map(\.id) == [recovered, healthy, paused, pending])
    precondition(store.filteredAndSortedItems.map(\.id) == [healthy, paused, pending, recovered])
    store.sortAscending = false
    precondition(store.filteredAndSortedItems.map(\.id) == [recovered, pending, paused, healthy])
    store.sortAscending = true

    let history = store.items
    store.markBaseline()
    let date = store.baselineDate
    precondition(date != nil && store.items == history)
    precondition(store.intervalCounts(for: store.items[4])?.sent == 0)
    precondition(store.filterCounts == [.all: 4, .online: 2, .clean: 0, .review: 4, .abnormal: 1])
    store.resultFilter = .clean
    record([(recovered, .success(reply)), (healthy, .success(reply))])
    precondition(store.filteredAndSortedItems.map(\.id) == [healthy, recovered])
    precondition(store.intervalCounts(for: store.items[0])?.sent == 1 && store.intervalCounts(for: store.items[0])?.received == 1)
    precondition(store.matches(store.items[0], filter: .abnormal) && store.matches(store.items[0], filter: .clean))

    precondition(store.addTargetsFromText("192.0.2.12").added == 1)
    let added = store.items.last!.id
    record([(added, .success(reply))])
    precondition(store.resultFilter == .clean && store.scopedIDs == [recovered, healthy, paused, pending])
    precondition(store.intervalCounts(for: store.items.last!) == nil && store.matches(store.items.last!, filter: .review))
    let offlineContext = LocalNetworkContext(capturedAt: Date(), defaultExitDescription: "离线测试",
                                             defaultExitDevice: nil, primaryIPv4: nil, interfaces: [])
    let report = ReportExporter.payload(from: store, context: offlineContext)
    let filteredTargets = [targets[1], targets[0]]
    precondition(report.rows.compactMap { $0.cells["目标"] } == filteredTargets)

    precondition(report.rows.allSatisfy { $0.cells["起点后发送"] == "1" && $0.cells["区间核对"] == "零丢包" })
    precondition(report.conclusions.contains { $0.contains("核对起点") })
    precondition(report.rows.first?.cells["核对起点"] == ISO8601DateFormatter().string(from: date!))

    let boundary = PingTopStore(targetGroupsFile: file)
    boundary.addTargetsFromText("192.0.2.1 192.0.2.2")
    let pair = boundary.items.map { ($0.id, boundary.reserveProbeSequence(for: $0.id)) }
    let version = boundary.membershipRevision
    let before = DispatchTime.now().uptimeNanoseconds
    boundary.markBaseline()
    let after = DispatchTime.now().uptimeNanoseconds
    boundary.applyProbeResults(pair.map { ($0.0, $0.1, .success(reply)) },
                               sentTimes: [pair[0].0: before, pair[1].0: after])
    precondition(boundary.totalSent == 2 && boundary.filterCounts[.clean] == 1)
    precondition(boundary.intervalCounts(for: boundary.items[0])?.sent == 0)
    precondition(boundary.intervalCounts(for: boundary.items[1])?.sent == 1)
    precondition(boundary.membershipRevision == version)
    boundary.removeItem(id: pair[0].0)
    precondition(boundary.membershipRevision != version)

    boundary.searchQuery = "no-matching-host"
    let empty = ReportExporter.toCSV(ReportExporter.payload(from: boundary, context: offlineContext))
    precondition(empty.contains("0 个匹配") && empty.contains(ISO8601DateFormatter().string(from: boundary.baselineDate!)))
    boundary.isRunning = true
    let ticket = ICMPProberSession.ProbeCancellationState()
    _ = boundary.reserveProbeSequence(for: pair[1].0, cancellation: ticket)
    boundary.pauseAll()
    precondition(ticket.cancelled)
    precondition(ticket.sendIfActive { preconditionFailure("取消后不能执行发送闭包") } == nil)
    let freshTicket = ICMPProberSession.ProbeCancellationState()
    precondition(freshTicket.sendIfActive { 0 } == 0)
    boundary.stop()

    let other = PingTopStore(targetGroupsFile: file)
    other.addTargetsFromText("192.0.2.100")
    try other.saveTargetGroup(named: "已有组")
    try store.saveTargetGroup(named: "筛选组", items: store.filteredAndSortedItems)
    try store.saveTargetGroup(named: "全部组")
    try other.refreshTargetGroups()
    precondition(other.targetGroups.map(\.targets) == [["192.0.2.100"], filteredTargets, store.items.map(\.targetInput)])
    let beforeInvalidSave = try Data(contentsOf: file)
    do {
        try store.saveTargetGroup(named: "空组", items: [])
        preconditionFailure("空分组应被拒绝")
    } catch PingTopTargetGroupError.emptyTargets {}
    let afterInvalidSave = try Data(contentsOf: file)
    precondition(afterInvalidSave == beforeInvalidSave)

    store.isRunning = true // Synthetic session state, with no socket or monitor task.
    store.pauseAll()
    precondition(store.filterCounts[.online] == 0)
    store.stop()
    precondition(store.baselineDate == date && store.filteredAndSortedItems.map(\.id) == [healthy, recovered])
    store.isRunning = true
    let oldProbe = store.reserveProbeSequence(for: healthy)
    store.stop()
    store.applyProbeResults([(healthy, oldProbe, .success(.timeout))])
    precondition(store.items[1].stats.sent == 2)
    store.isRunning = true
    record([(healthy, .success(reply))])
    precondition(store.items[1].stats.sent == 3)
    let oldAfterClear = store.reserveProbeSequence(for: healthy)
    store.clearStats()
    store.applyProbeResults([(healthy, oldAfterClear, .success(reply))])
    precondition(store.baselineDate == date && store.totalSent == 0 && store.filteredAndSortedItems.isEmpty)
    record([(healthy, .success(reply)), (pending, .success(reply))])
    precondition(store.intervalCounts(for: store.items[1]) == nil && store.intervalCounts(for: store.items[5]) == nil)
    precondition(store.filterCounts[.online] == 2 && store.filterCounts[.clean] == 0)

    store.markBaseline()
    let removed = store.items[0]
    let removedProbe = store.reserveProbeSequence(for: recovered)
    store.removeItem(id: recovered)
    store.applyProbeResults([(recovered, removedProbe, .success(reply))])
    record([(healthy, .success(reply))])
    precondition(store.intervalCounts(for: removed) == nil && store.scopedIDs?.contains(recovered) == false)
    precondition(store.filteredAndSortedItems.map(\.id) == [healthy])
    precondition(store.addTargetsFromText(removed.targetInput).added == 1 && store.items.last?.id != recovered)
    precondition(store.intervalCounts(for: store.items.last!) == nil)
    store.resetFilters()
    precondition(store.scopedIDs == nil && store.searchQuery.isEmpty && store.resultFilter == .all && store.baselineDate != nil)
    precondition(store.sortColumn == .host && store.filteredAndSortedItems.map(\.targetInput)
                 == [2, 3, 4, 5, 6, 10, 11, 12].map { "192.0.2.\($0)" })
    store.removeBaseline()
    precondition(store.intervalCounts(for: store.items[0])?.sent == 2 && store.filterCounts[.clean] == 2)
    store.markBaseline()
    store.removeAllTargets()
    precondition(store.scopedIDs == nil && store.baselineDate == nil && store.totalCount == 0 && store.chartItems.isEmpty)
}
