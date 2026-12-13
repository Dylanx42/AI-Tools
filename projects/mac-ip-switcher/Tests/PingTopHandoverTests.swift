import Foundation

@MainActor
func testPingHandover() throws {
    try testFrozenPingHandover()
    try testPingChecklistParsing()
    try testPingChecklistActions()
}

@MainActor
private func testFrozenPingHandover() throws {
    let store = PingTopStore()
    store.addTargetsFromText("192.0.2.11 192.0.2.12 192.0.2.13 pending.lab 192.0.2.15 192.0.2.16 192.0.2.17")

    let clean = store.items[0].id
    let recovered = store.items[1].id
    let noNewSamples = store.items[2].id
    let paused = store.items[5].id
    let noReply = store.items[6].id
    let reply = ICMPProbeOutcome.reply(rttMs: 1.25, sourceIP: "192.0.2.11")
    func record(_ id: UUID, _ outcome: ICMPProbeOutcome) {
        store.applyProbeResults([(id, store.reserveProbeSequence(for: id), .success(outcome))])
    }

    record(clean, reply)
    record(recovered, reply)
    record(noNewSamples, reply)
    store.markBaseline()
    let baseline = store.baselineDate

    record(clean, reply)
    record(recovered, .timeout)
    for _ in 0..<10 { record(recovered, reply) }
    record(noReply, .timeout)
    store.togglePause(id: paused)

    store.addTargetsFromText("192.0.2.14")
    record(store.items[7].id, reply)
    store.scopedIDs = Set(store.items.map(\.id).filter { $0 != store.items[4].id })
    store.sortAscending = false

    let date = Date()
    let snapshot = PingHandoverSnapshot(store: store, capturedAt: date, timeZone: TimeZone(secondsFromGMT: 0)!)
    try checkPingWorkflow(snapshot.capturedAt == date && snapshot.baselineDate == baseline && baseline != nil, "快照或基线时刻")
    try checkPingWorkflow(snapshot.scope.contains("指定名单") && snapshot.scope.contains("7/8"), "快照范围")
    try checkPingWorkflow(snapshot.rows.map(\.item.targetInput) == [
        "192.0.2.14", "192.0.2.17", "192.0.2.16", "pending.lab", "192.0.2.13", "192.0.2.12", "192.0.2.11"
    ], "覆盖所选范围并保持可见顺序")
    try checkPingWorkflow(snapshot.cleanTargets == ["192.0.2.11"], "有有效区间采样才算零丢包")
    try checkPingWorkflow(snapshot.onlineIPs == ["192.0.2.14", "192.0.2.13", "192.0.2.12", "192.0.2.11"], "复制快照连通 IP")
    try checkPingWorkflow(snapshot.reviewTargets.count == 6 && snapshot.reviewTargets.contains("pending.lab"), "待复核保留未解析的主机名")
    try checkPingWorkflow(snapshot.rows[0].counts == nil && snapshot.rows[0].reviewReason.contains("缺少可比基线"), "新增目标无可比基线")
    try checkPingWorkflow(snapshot.rows[4].counts?.sent == 0 && snapshot.rows[4].reviewReason.contains("未采样"), "基线后无样本")
    try checkPingWorkflow(snapshot.rows[5].online && snapshot.rows[5].reviewReason == "丢包 1 包", "已恢复连通的目标仍需复核")
    try checkPingWorkflow(snapshot.rows[2].reviewReason.contains("已暂停"), "保留暂停状态")

    try checkPingWorkflow(snapshot.samplingSummary.contains("发送 13 包 · 接收 11 包 · 丢包 2 包"), "汇总可比区间的包数")

    let tsv = snapshot.tsv.split(separator: "\n")
    let headers = tsv[0].split(separator: "\t")
    try checkPingWorkflow(tsv.count == snapshot.rows.count + 1, "TSV 每个目标一行")
    try checkPingWorkflow(tsv.allSatisfy { $0.split(separator: "\t", omittingEmptySubsequences: false).count == headers.count }, "TSV 列对齐")
    try checkPingWorkflow(snapshot.tsv.contains("\t区间发送\t") && !snapshot.summary.contains("掉线"), "区间表头及复核措辞")

    store.resultFilter = .clean
    store.searchQuery = "192.0.2"
    let filtered = PingHandoverSnapshot(store: store)
    try checkPingWorkflow(filtered.rows.map(\.item.id) == [clean] && filtered.scope.contains(PingResultFilter.clean.rawValue), "只交接可见筛选结果")
    let original = snapshot.summary
    let frozenTSV = snapshot.tsv
    store.clearStats()
    store.resultFilter = .all
    let reset = PingHandoverSnapshot(store: store)
    try checkPingWorkflow(reset.baselineDate == baseline && !reset.rows.isEmpty
                          && reset.rows.allSatisfy { $0.counts == nil }, "清零后保留基线时刻并作废区间计数")
    store.removeBaseline()
    store.resetFilters()
    record(clean, .timeout)
    try checkPingWorkflow(snapshot.summary == original && snapshot.tsv == frozenTSV && snapshot.rows.last?.item.stats.received == 2, "交接单与实时采样独立")

    let cumulative = PingHandoverSnapshot(store: store)
    let latestCleanTarget = cumulative.rows.first { $0.item.id == clean }
    try checkPingWorkflow(cumulative.span == "累计" && latestCleanTarget?.counts?.sent == 1
                          && latestCleanTarget?.counts?.received == 0, "无基线使用累计")
}

private func testPingChecklistParsing() throws {
    let raw = "\u{FEFF}\"192.0.2.4\"\tCore-01.lab\r\n192.0.2.4,\"core-01.LAB\",\" 192.0.2.7 \"\r\n"
        + "\"bad \"\"field\"\"\"\t999.2.3.4\t\t\"\"\r\n2001:db8::1，0.0.0.0；192.0.2.0/24"
    let input = try PingChecklistInput(raw)
    try checkPingWorkflow(input.entries == ["192.0.2.4", "Core-01.lab", "192.0.2.7"], "Excel 多列、CSV 和 BOM")
    try checkPingWorkflow(input.quotedCount == 5 && input.quoteErrorCount == 0, "合法引号、转义与空单元格")
    try checkPingWorkflow(input.duplicateCount == 2 && input.invalidCount == 5, "重复和无效分开计数")
    let table = try PingChecklistInput("192.0.2.4\tCore Switch\t \"192.0.2.6\" ")
    let text = try PingChecklistInput("192.0.2.4 192.0.2.6")
    try checkPingWorkflow(table.entries == text.entries && table.invalidCount == 1 && table.quotedCount == 1,
                          "表格保留单元格中的空格，纯文本支持空格分隔")

    let direct = HostMonitorItem(targetInput: "192.0.2.4", resolvedIP: "192.0.2.4")
    let hostname = HostMonitorItem(targetInput: "core-01.lab", resolvedIP: "192.0.2.4")
    let alias = HostMonitorItem(targetInput: "alias.lab", resolvedIP: "192.0.2.4")
    let match = input.match(in: [direct, hostname, alias])
    try checkPingWorkflow(match.matchedEntries == 2 && match.matchedIDs == [direct.id, hostname.id, alias.id]
                          && match.missing == ["192.0.2.7"], "精确主机名及已解析 IPv4 别名")

    let malformed = try PingChecklistInput("192.0.2.4,\"192.0.2.5\"extra,192.0.2.6,abc\"def,\r\n\"192.0.2.7\r\n192.0.2.8")
    try checkPingWorkflow(malformed.invalidCount == 3 && malformed.quoteErrorCount == 3, "未闭合、裸引号和引号后缀")
    try checkPingWorkflow(malformed.entries == ["192.0.2.4", "192.0.2.6"], "未闭合单元格内的地址不会成为目标")
    do {
        _ = try PingChecklistInput(String(repeating: " ", count: PingChecklistInput.maxBytes + 1))
        throw PingWorkflowTestFailure("拒绝超过大小上限的文本")
    } catch PingChecklistError.oversized {}
}

@MainActor
private func testPingChecklistActions() throws {
    let store = PingTopStore()
    store.addTargetsFromText("192.0.2.31 192.0.2.36")
    let input = try PingChecklistInput("New-Switch.lab,\t192.0.2.31\n192.0.2.31,bad!")
    let existing = store.items
    store.isRunning = true

    do {
        _ = try input.addMissing(to: store)
        throw PingWorkflowTestFailure("活动监控必须先暂停")
    } catch PingTopTargetGroupError.activeMonitor {}
    try checkPingWorkflow(store.items == existing && !store.isPausedAll, "加入操作不隐式暂停")

    store.pauseAll()
    store.isScanningCIDR = true
    do {
        _ = try input.addMissing(to: store)
        throw PingWorkflowTestFailure("网段发现期间拦截加入")
    } catch PingChecklistError.discovering {}
    store.isScanningCIDR = false

    let malformed = try PingChecklistInput("192.0.2.31,\"invalid")
    try checkPingWorkflow(!malformed.applyScope(to: store), "引号错误不应用部分范围")
    do {
        _ = try malformed.addMissing(to: store)
        throw PingWorkflowTestFailure("引号错误不加入部分目标")
    } catch PingChecklistError.malformedQuotes {}

    let result = try input.addMissing(to: store)
    try checkPingWorkflow(result.added == 1 && result.remaining == 0 && store.items.last?.targetInput == "New-Switch.lab", "只加入合法的未匹配目标")
    try checkPingWorkflow(store.isRunning && store.isPausedAll && store.items.last?.stats.sent == 0, "追加后保持暂停并保留零采样")
    let repeated = try input.addMissing(to: store)
    try checkPingWorkflow(repeated.added == 0 && store.items.count == 3, "重复加入时重新核对全量目标")

    store.markBaseline()
    let baseline = store.baselineDate
    store.resultFilter = .clean
    store.searchQuery = "无匹配"
    store.scopedIDs = [store.items[1].id]
    try checkPingWorkflow(input.applyScope(to: store), "全量匹配不受旧筛选影响")
    try checkPingWorkflow(store.scopedItems.map(\.targetInput) == ["192.0.2.31", "New-Switch.lab"]
                          && store.resultFilter == .all && store.searchQuery.isEmpty
                          && store.baselineDate == baseline, "应用匹配名单，清理旧筛选并保留基线")
    let absent = try PingChecklistInput("192.0.2.99")
    try checkPingWorkflow(!absent.applyScope(to: store) && store.scopedIDs?.count == 2, "零匹配保留原范围")
    store.stop()

    let idle = try PingChecklistInput("192.0.2.98")
    let idleResult = try idle.addMissing(to: store)
    try checkPingWorkflow(idleResult.added == 1 && !store.isRunning && store.items.last?.state == .pending, "空闲追加不启动探测")
}

private struct PingWorkflowTestFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private func checkPingWorkflow(_ condition: Bool, _ message: String) throws {
    if !condition { throw PingWorkflowTestFailure(message) }
}
