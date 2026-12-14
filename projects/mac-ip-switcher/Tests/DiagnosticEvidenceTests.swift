import Darwin
import Foundation

private func expectEvidence(_ condition: @autoclosure () -> Bool, _ message: String, line: UInt = #line) throws {
    guard condition() else { throw FieldError("诊断证据回归第 \(line) 行：\(message)") }
}

@MainActor
private func testNativeTracerouteDiscovery() throws {
    let target = "203.0.113.10"
    let expired = MTRHopSampling.discoveredHops("1  \(target)  1 ms\n2  *", targetIP: target, capacity: 4)
    try expectEvidence(expired.allSatisfy { !$0.isTarget }, "后续仍有跳点时不能将同地址的中间跳视为终点")
    let last = MTRHopSampling.discoveredHops("30  \(target)  1 ms\n", targetIP: target, capacity: 4)
    try expectEvidence(last.last?.isTarget == true, "最后允许的 TTL 也可到达目标")
    let store = MTRStore()
    store.targetInput = target
    try expectEvidence(store.equivalentCommandPreview.hasPrefix("/usr/sbin/traceroute -I -n"),
                       "自动选路默认使用 ICMP traceroute")
    store.selectedInterface = "utun7"
    try expectEvidence(store.equivalentCommandPreview.contains(" -I ") &&
        store.equivalentCommandPreview.hasSuffix(" -i utun7 -- \(target)"), "手选接口的 ICMP 命令保留接口参数")
    let udpArgs = MTRTraceProbe.udp.arguments(target: target, interface: "utun7")
    try expectEvidence(!udpArgs.contains("-I") && Array(udpArgs.suffix(4)) == ["-i", "utun7", "--", target],
                       "UDP 回退沿用指定接口")

    try expectEvidence(MTRStore.mtrJSONRequest(target: target, interface: nil, roundLimit: nil) == nil &&
        MTRStore.mtrJSONRequest(target: target, interface: "utun7", roundLimit: 1) == nil,
        "持续采样与手选接口使用原生引擎")
    for limit in [1, 1000] {
        let request = MTRStore.mtrJSONRequest(target: target, interface: nil, roundLimit: limit)
        try expectEvidence(request?.arguments == ["-n", "--json", "-c", String(limit), "-i", "1", "--", target] &&
            (request?.timeout ?? 0) > TimeInterval(limit), "外部 mtr 按用户轮数探测，进程超时覆盖完整轮次")
    }

    let partialOutput = "1  192.0.2.1  1.25 ms\r\n2  *\n3  traceroute: wrote \(target) 40 chars, ret=-1\n4  \(target)  4.20 ms"
    let partial = MTRHopSampling.discoveredHops(partialOutput, targetIP: target, capacity: 20, completeLinesOnly: true)
    try expectEvidence(partial.map(\.hop) == [1, 2] && !partial.contains(where: \.isTarget),
                       "进程部分输出只保留完整跳行，发送错误与未结束的目标行不能成为路径证据")
    try expectEvidence(partial[0].discoveryRTT == 1.25 && partial[0].stats.sent == 0 &&
        partial[1].ip == nil && partial[1].discoveryRTT == nil, "发现 RTT 独立于采样，星号行保持空")
    let complete = MTRHopSampling.discoveredHops(partialOutput + "\n", targetIP: target, capacity: 20, completeLinesOnly: true)
    try expectEvidence(complete.last?.isTarget == true && complete.last?.discoveryRTT == 4.20,
                       "完整 ICMP 目标行保留发现 RTT")

    func output(code: Int32, reason: Process.TerminationReason) -> ProcessRunResult {
        ProcessRunResult(executablePath: MTRTraceProbe.executable, arguments: [], exitCode: code,
                         terminationReason: reason, stdout: Data(partialOutput.utf8), stderr: Data(),
                         stdoutTruncated: false, stderrTruncated: false, duration: 0.1)
    }
    try expectEvidence(MTRTraceProbe.icmp.executionIssue(output(code: 0, reason: .exit)) == nil,
                       "正常退出不被标为命令失败")
    try expectEvidence(MTRTraceProbe.icmp.executionIssue(output(code: 1, reason: .exit))?.contains("退出码 1") == true,
                       "非零退出即使有跳行也保留真实退出状态")
    let signalIssue = MTRTraceProbe.udp.executionIssue(output(code: SIGTERM, reason: .uncaughtSignal))
    try expectEvidence(signalIssue?.contains("终止信号 \(SIGTERM)") == true, "进程被信号终止与普通退出区分")

    let hops = MTRHopSampling.discoveredHops("1  *", targetIP: target, capacity: 1000)
    var stats = RollingPingStats(bufferCapacity: 1000)
    stats.recordICMPOutcome(.reply(rttMs: 4.2, sourceIP: target), seq: 1)
    stats.recordICMPOutcome(.timeout, seq: 2)
    stats.recordICMPOutcome(.unreachable(errno: ENETUNREACH), seq: 3)
    let diagnosis = MTRDiagnostics.analyze(hops: hops, endpoint: (target, stats),
                                           traceIssues: ["ICMP traceroute 执行超时（35.0 秒）。"])
    try expectEvidence(hops.count == 1 && hops[0].ip == nil && hops[0].stats.sent == 0 &&
        diagnosis.severity == .partialBlind && diagnosis.suspectHop == nil, "独立终点采样不占用跳号")
    for fact in ["1/2 次应答", "50.0%", "4.2 ms", "终点跳数未证实", "执行超时"] {
        try expectEvidence(diagnosis.detail.contains(fact), "终点或追踪状态遗漏 \(fact)")
    }

    let legacyHop = try JSONDecoder().decode(MTRHopItem.self, from: JSONEncoder().encode(hops[0]))
    try expectEvidence(legacyHop.discoveryRTT == nil, "旧快照缺少发现 RTT 时可解码")
}

private func testPathEvidence() throws {
    let target = "203.0.113.10"
    let header = "traceroute to \(target) (\(target)), 30 hops max, 60 byte packets"
    let empty = MTRHopSampling.discoveredHops(header, targetIP: target, capacity: 20)
    try expectEvidence(empty.isEmpty, "空追踪不得补造第一跳或目标")
    try expectEvidence(MTRDiagnostics.analyze(hops: empty).severity == .partialBlind, "空追踪证据不足")

    let stars = (1...30).map { "\($0)  *" }.joined(separator: "\n")
    var blind = MTRHopSampling.discoveredHops(stars, targetIP: target, capacity: 20)
    MTRHopSampling.record([30: .timeout], round: 1, in: &blind)
    try expectEvidence(blind.count == 30 && blind.allSatisfy {
        $0.ip == nil && !$0.isTarget && $0.stats.sent == 0 && $0.sampledLossPercent == nil
    }, "30 个不可观测跳点无可归属的探测")
    let blindDiagnosis = MTRDiagnostics.analyze(hops: blind)
    try expectEvidence(blindDiagnosis.severity == .partialBlind && blindDiagnosis.suspectHop == nil, "最后一个星号没有终点证据")

    let partial = "1  192.0.2.1  1.20 ms\n2  *\n3  \(target)  4.20 ms"
    var hops = MTRHopSampling.discoveredHops(partial, targetIP: target, capacity: 20)
    try expectEvidence(hops.count == 3 && hops[2].isTarget && hops[2].stats.sent == 0, "追踪发现目标与发送 ICMP 样本是两件事")
    try expectEvidence(MTRDiagnostics.analyze(hops: hops).severity == .partialBlind, "已识别目标还没有 ICMP 样本")
    MTRHopSampling.record([1: .unreachable(errno: ENETUNREACH), 3: .timeout], round: 1, in: &hops)
    try expectEvidence(hops[0].stats.sent == 0, "本机发送失败不进入丢包分母")
    try expectEvidence(hops[1].stats.sent == 0, "未启动的探测不计数")
    try expectEvidence(hops[2].stats.sent == 1 && hops[2].sampledLossPercent == 100, "实际已发送且超时的探测可计为丢包")
    let noTargetReply = MTRDiagnostics.analyze(hops: hops)
    try expectEvidence(noTargetReply.severity == .targetUnreachable && noTargetReply.title.contains("未回复") &&
        noTargetReply.detail.contains("1 次"), "目标无应答须限定在实际发送样本")
    MTRHopSampling.record([1: .reply(rttMs: 1.2, sourceIP: "192.0.2.1"), 3: .reply(rttMs: 4.2, sourceIP: target)],
                          round: 2, in: &hops)
    let partialDiagnosis = MTRDiagnostics.analyze(hops: hops)
    try expectEvidence(partialDiagnosis.severity == .partialBlind && partialDiagnosis.suspectHop == nil &&
        partialDiagnosis.detail.contains("1/2") && partialDiagnosis.detail.contains("2/3"), "保留目标应答与盲跳两份证据")

    let mixedPath = "1  192.0.2.1\n2  192.0.2.2\n3  \(target)"
    var mixedHops = MTRHopSampling.discoveredHops(mixedPath, targetIP: target, capacity: 20)
    mixedHops[0].stats = RollingPingStats(rtts: Array(repeating: nil, count: 20))
    mixedHops[1].stats = RollingPingStats(rtts: [nil] + Array(repeating: 2.1, count: 19))
    mixedHops[2].stats = RollingPingStats(rtts: Array(repeating: 4.2, count: 20))
    let mixedLoss = MTRDiagnostics.analyze(hops: mixedHops)
    try expectEvidence(mixedLoss.severity == .rateLimitedIntermediate && mixedLoss.suspectHop == nil,
                       "100%、5%、0% 的样本保留中间跳应答异常，归因待核对")
    for fact in ["第 1 跳收到 0/20 次应答，丢包 100.0%", "第 2 跳收到 19/20 次应答，丢包 5.0%",
                 "20/20 次应答，丢包 0.0%", "无法确定原因或定位转发故障"] {
        try expectEvidence(mixedLoss.detail.contains(fact), "混合丢包诊断遗漏 \(fact)")
    }
    try expectEvidence(!mixedLoss.detail.contains("限速"), "混合丢包的解释应限于应答观测")

    for output in ["1  192.0.2.1  1.20 ms", "1  192.0.2.1  1.20 ms\n2  *"] {
        let truncated = MTRHopSampling.discoveredHops(output, targetIP: target, capacity: 20)
        try expectEvidence(!truncated.contains(where: \.isTarget), "部分追踪不得补造或标记目标跳点")
        try expectEvidence(MTRDiagnostics.analyze(hops: truncated).severity == .partialBlind, "部分追踪无法判定目标失联")
    }

    let json = Data("""
    {"report":{"hubs":[
      {"count":1,"host":"192.0.2.1","Snt":5,"Loss%":0,"Avg":2.1,"Best":1.1,"Wrst":4.2,"StDev":0.8},
      {"count":2,"host":"???","Snt":5,"Loss%":100},
      {"count":3,"host":"198.51.100.32","Snt":5,"Loss%":0}
    ]}}
    """.utf8)
    let parsed = try MTRJSONParser.parse(json, targetIP: target)
    try expectEvidence(parsed.count == 3 && !parsed.contains(where: \.isTarget), "mtr JSON 的最后一行不等于目标")
    try expectEvidence(parsed[1].stats.sent == 0 && parsed[1].sampledLossPercent == nil, "未知 TTL 不能生成可归属的跳点丢包率")
    try expectEvidence(parsed[0].avgMs == 2.1 && parsed[0].minMs == 1.1 && parsed[0].stdDevMs == 0.8, "保留工具提供的 RTT 汇总")
    try expectEvidence(parsed[0].lastMs == nil && parsed[2].avgMs == nil, "不从均值补造工具未提供的 RTT")
}

@MainActor
private func testJointTraceCollapse() throws {
    func missing(_ hop: Int) -> MTRHopItem { MTRHopItem(hop: hop) }
    let blind = (1...24).map(missing)
    let original = blind
    try expectEvidence(JointTraceCollapse.ranges([]).isEmpty, "空路径没有折叠行")
    try expectEvidence(JointTraceCollapse.ranges(blind) == [0..<24], "连续 24 个星号应合为单行")
    try expectEvidence(JointTraceCollapse.ranges([missing(1), missing(2)]) == [0..<2], "完整路径均无回应时也折叠短路径")
    let discovered = MTRHopItem(hop: 2, discoveryRTT: 2.0)
    try expectEvidence(JointTraceCollapse.ranges([missing(1), discovered, missing(3)]).isEmpty,
                       "发现阶段取得 RTT 的跳点不能被折叠")
    try expectEvidence(blind == original, "折叠仅影响展示，不改变路径证据")
    let timeout = MTRHopItem(hop: 3, ip: "192.0.2.3", stats: RollingPingStats(rtts: [nil, nil]))
    let reply = MTRHopItem(hop: 7, ip: "192.0.2.7", stats: RollingPingStats(rtts: [2.5]))
    let hops = [missing(1), missing(2), timeout, missing(4), missing(5), missing(6),
                reply, missing(8), missing(9), missing(10), missing(11)]
    let blocks = JointTraceCollapse.ranges(hops)
    try expectEvidence(blocks == [3..<6, 7..<11], "短段、已知地址和应答跳点保留，两个连续无回应段各自折叠")
    try expectEvidence(blocks.map { hops[$0].map(\.hop) } == [[4, 5, 6], [8, 9, 10, 11]],
                       "展开必须保留原始跳号和顺序")
    let gap = [missing(1), missing(2), missing(5), missing(6), reply]
    try expectEvidence(JointTraceCollapse.ranges(gap).isEmpty, "跳号缺口不能被补成连续无回应")
    try expectEvidence(JointTraceCollapse.ranges([timeout, reply]).isEmpty, "已知地址即使 100% 丢包也不能当作星号折叠")
    print("PASS 综合诊断连续无回应折叠、跳号缺口、短段、已知地址和展开顺序")
}

@MainActor
private func testJointEvidence(context: LocalNetworkContext) throws {
    let target = "203.0.113.10"
    let noSample = JointPingSummary(targetIP: target, sent: 0, received: 0, lossPercent: 0,
                                    minMs: nil, avgMs: nil, maxMs: nil, stdDevMs: nil)
    let timeout = JointPingSummary(targetIP: target, sent: 3, received: 0, lossPercent: 100,
                                   minMs: nil, avgMs: nil, maxMs: nil, stdDevMs: nil)
    let reachable = JointPingSummary(targetIP: target, sent: 5, received: 4, lossPercent: 20,
                                     minMs: 1.0, avgMs: 2.0, maxMs: 3.0, stdDevMs: nil)
    let stars = (1...30).map { "\($0)  *" }.joined(separator: "\n")
    var blind = MTRHopSampling.discoveredHops(stars, targetIP: target, capacity: 20)
    // Simulate snapshots saved by the earlier engine with artificial samples on an unknown hop.
    blind[29].isTarget = true
    blind[29].stats = RollingPingStats(rtts: [nil, nil])
    let diagnosis = MTRDiagnostics.analyze(hops: blind)

    func port(_ number: Int, _ state: NmapPortEntry.PortState, _ reason: String) -> NmapPortEntry {
        NmapPortEntry(port: number, protocolName: "tcp", state: state, reason: reason, serviceName: "", product: "", version: "")
    }

    func scan(_ ports: [NmapPortEntry]) -> NmapScanResult {
        let otherHost = NmapHostResult(address: "198.51.100.32", hostname: nil, status: "up", statusReason: "",
                                      ports: [port(12345, .open, "syn-ack")])
        let targetHost = NmapHostResult(address: target, hostname: nil, status: "unknown", statusReason: "", ports: ports)
        return NmapScanResult(commandLine: "", engineLabel: "离线样例", usedFallback: false, elapsedSeconds: nil, summary: "",
                              hosts: [otherHost, targetHost])
    }

    func conclusion(ping: JointPingSummary, scan: NmapScanResult) -> JointDiagnosisConclusion {
        JointDiagnosisStore.buildConclusion(targetInput: target, targetIP: target, interface: nil, localContext: context,
                                            ping: ping, mtrDiagnosis: diagnosis, nmapResult: scan, requestedPortCount: 5)
    }

    let none = conclusion(ping: noSample, scan: scan([]))
    try expectEvidence(none.reachabilityLayer.contains("无有效样本") && none.serviceLayer.contains("未采集到目标端口状态"),
                       "无 ICMP 样本与无端口结果需各自说明")
    let noReply = conclusion(ping: timeout, scan: scan([]))
    try expectEvidence(noReply.reachabilityLayer.contains("已发送 3 次") && noReply.reachabilityLayer.contains("未收到"),
                       "真实无应答须显示实际发送次数")
    try expectEvidence(noReply.overallSummary.contains("未采集到目标端口状态"), "空端口结果不可写成无应答")

    let mixedScan = scan([port(22, .closed, "conn-refused"), port(443, .open, "syn-ack"),
                          port(8443, .filtered, "no-response"), port(8080, .openFiltered, "no-response")])
    let mixed = conclusion(ping: reachable, scan: mixedScan)
    try expectEvidence(mixed.overallSummary.contains("4/5") && mixed.overallSummary.contains("逐跳证据不足"),
                       "直 Ping 有应答与逐跳无证据可同时成立")
    for fact in ["开放 1 个", "关闭 1 个", "过滤或未响应 1 个", "开放|过滤 1 个", "其余状态未知"] {
        try expectEvidence(mixed.serviceLayer.contains(fact), "混合端口证据遗漏 \(fact)")
    }

    let partialTrace = "1  192.0.2.1\n2  *\n3  \(target)"
    var partialHops = MTRHopSampling.discoveredHops(partialTrace, targetIP: target, capacity: 20)
    partialHops[0].stats = RollingPingStats(rtts: Array(repeating: 1.0, count: 5))
    partialHops[2].stats = RollingPingStats(rtts: [4.2, nil, nil, nil, nil])
    let partialDiagnosis = MTRDiagnostics.analyze(hops: partialHops)
    try expectEvidence(partialDiagnosis.severity == .partialBlind && partialDiagnosis.suspectHop == nil, "路径星号限制故障归因")
    let partialConclusion = JointDiagnosisStore.buildConclusion(
        targetInput: target, targetIP: target, interface: nil, localContext: context,
        ping: reachable, mtrDiagnosis: partialDiagnosis, nmapResult: mixedScan, requestedPortCount: 5
    )
    for fact in ["直 Ping 收到 4/5", "1/5 次应答，丢包 80.0%", "逐跳证据不足", "无法定位故障跳点"] {
        try expectEvidence(partialConclusion.overallSummary.contains(fact), "有星号的联合诊断摘要遗漏 \(fact)")
    }

    let snapshot = JointDiagnosisSnapshot(
        id: UUID(), timestamp: context.capturedAt, targetInput: target, resolvedIP: target,
        portSpec: "22,443,8080,8443,10050", interface: nil, localContext: context, equivalentCommands: [],
        pingSummary: reachable, mtrHops: blind, mtrDiagnosis: diagnosis, nmapResult: mixedScan, conclusion: mixed
    )
    let report = ReportExporter.payload(from: snapshot)
    try expectEvidence(report.sampleCount == 9, "样本数只含实际 ICMP 发送次数和目标端口记录")
    try expectEvidence(report.rows.count == 35 && report.rows.filter { $0.cells["对象"] == "*" }.allSatisfy {
        $0.cells["指标/状态"] == "跳点地址未知 · 未逐跳采样" && $0.cells["详情"] == "—"
    }, "星号行不得导出人工统计")
    try expectEvidence(report.rows.first?.cells["详情"]?.contains("抖动 —") == true, "缺失的 RTT 指标应保持空缺")
    let markdown = ReportExporter.toMarkdown(report)
    for fact in ["使用系统自动选路", "本机默认出口快照为 Wi-Fi（en0）", "目标实际出接口和回程路径未采集", "逐跳 ICMP 发送 0 次"] {
        try expectEvidence(markdown.contains(fact), "采集边界遗漏 \(fact)")
    }
    try expectEvidence(!markdown.contains("198.51.100.32") && !markdown.contains("100.0%"), "报告未归属其他主机或未知跳点的样本")
}

@MainActor
private func testMTRSamplingContext(context: LocalNetworkContext) throws {
    let exportContext = LocalNetworkContext(capturedAt: context.capturedAt.addingTimeInterval(120),
                                            defaultExitDescription: "接口 en8", defaultExitDevice: "en8",
                                            primaryIPv4: "198.51.100.12", interfaces: [])
    let store = MTRStore.sampleFixture(samplingContext: context)
    store.stop()
    let report = ReportExporter.payload(from: store)
    try expectEvidence(report.localContext == context, "停止后仍可导出 MTR 采集快照")
    try expectEvidence(report.conclusions.contains(context.diagnosticRouteScope(interface: store.samplingInterface)),
                       "MTR 导出的路由说明使用采集快照")
    let supplied = ReportExporter.payload(from: store, context: exportContext)
    try expectEvidence(supplied.localContext == context, "采集快照优先于导出时提供的上下文")

    store.clear()
    let cleared = ReportExporter.payload(from: store, context: exportContext)
    try expectEvidence(store.samplingContext == nil && cleared.localContext == exportContext,
                       "清空后移除采集快照，保留显式上下文兼容")
}

@MainActor
private func testJointNmapExitStatus() throws {
    let stdout = Data("""
    <nmaprun><host><status state="up"/><address addr="203.0.113.10" addrtype="ipv4"/>
    <ports><port protocol="tcp" portid="443"><state state="open"/></port></ports></host></nmaprun>
    """.utf8)
    func output(exitCode: Int32, reason: Process.TerminationReason) -> ProcessRunResult {
        ProcessRunResult(executablePath: "/mock/nmap", arguments: ["-oX", "-"], exitCode: exitCode,
                         terminationReason: reason, stdout: stdout, stderr: Data(),
                         stdoutTruncated: false, stderrTruncated: false, duration: 0.1)
    }

    let scan = try NmapXMLParser.parseProcessOutput(output(exitCode: 0, reason: .exit))
    try expectEvidence(scan.hosts.first?.ports.first?.state == .open, "正常退出且状态码为 0 的 XML 可用")

    let failures: [(Int32, Process.TerminationReason, String)] = [
        (1, .exit, "退出码 1"),
        (SIGTERM, .uncaughtSignal, "终止信号 \(SIGTERM)")
    ]
    for (code, termination, status) in failures {
        do {
            _ = try NmapXMLParser.parseProcessOutput(output(exitCode: code, reason: termination))
            try expectEvidence(false, "Nmap 有有效 XML 时仍须拒绝失败退出")
        } catch NmapScanError.processFailed(let message) {
            try expectEvidence(message.contains(status), "Nmap 失败信息应保留进程退出状态")
        }
    }
}

@MainActor
private func testFilteredPingTopEvidence(context: LocalNetworkContext) throws {
    let store = PingTopStore.sampleFixture()
    if let unreachable = store.items.first(where: { $0.state == .unreachable }) {
        store.togglePause(id: unreachable.id)
    }
    store.searchQuery = "10.20"
    store.sortAscending = false
    let visible = store.filteredAndSortedItems
    let report = ReportExporter.payload(from: store, context: context)
    try expectEvidence(report.rows.compactMap { $0.cells["目标"] } == visible.map(\.targetInput), "导出行采用筛选和排序后的快照")
    try expectEvidence(report.sampleCount == 30 && report.conclusions.contains { $0.contains("综合丢包率 43.3%") },
                       "发包、应答与丢包按可见行计算")
    try expectEvidence(report.conclusions.first?.contains("共 3 台，正常 1 台、异常 1 台、暂停 1 台") == true, "可见状态统计")
    try expectEvidence(report.equivalentCommands == ["fping -4 -l -p 1000 -I en8 -- " + visible.map { $0.resolvedIP ?? $0.targetInput }.joined(separator: " ")],
                       "复核命令目标和导出顺序一致")

    let targets = (1...7).map { "198.51.100.\($0)" }
    try expectEvidence(store.addTargetsFromText(targets.joined(separator: "\n")).added == 7, "离线添加七个待监控项")
    store.searchQuery = "198.51.100"
    let unsampled = ReportExporter.payload(from: store, context: context)
    let commandTargets = unsampled.equivalentCommands.first?.components(separatedBy: " -- ").last
    try expectEvidence(unsampled.rows.count == 7 && commandTargets == targets.reversed().joined(separator: " "), "复核命令覆盖六台以上的结果")
    try expectEvidence(unsampled.sampleCount == 0 && unsampled.rows.allSatisfy { $0.cells["丢包率(%)"] == "—" }, "待监控行尚无丢包率")
    let csv = ReportExporter.toCSV(unsampled)
    try expectEvidence(csv.hasSuffix("\r\n") && csv.components(separatedBy: "\r\n").count == 9 &&
        csv.hasPrefix(unsampled.headers.joined(separator: ",") + "\r\n"), "CSV 保持表头、数据列和 CRLF")

    store.searchQuery = "no-match.invalid"
    let empty = ReportExporter.payload(from: store, context: context)
    try expectEvidence(empty.rows.isEmpty && empty.sampleCount == 0 && empty.equivalentCommands.isEmpty, "空筛选结果没有复核命令")
}

@MainActor
func diagnosticEvidenceTests() throws {
    let context = LocalNetworkContext(capturedAt: Date(timeIntervalSince1970: 1_796_622_600),
                                      defaultExitDescription: "Wi-Fi（en0）", defaultExitDevice: "en0",
                                      primaryIPv4: "192.0.2.12", interfaces: [])
    try testPathEvidence()
    try testNativeTracerouteDiscovery()
    try testJointTraceCollapse()
    try testJointEvidence(context: context)
    try testMTRSamplingContext(context: context)
    try testJointNmapExitStatus()
    try testFilteredPingTopEvidence(context: context)
    print("PASS 诊断证据离线回归（路径可观测性、联合取证、MTR 采集快照、Nmap 退出状态、PingTop 筛选导出）")
}
