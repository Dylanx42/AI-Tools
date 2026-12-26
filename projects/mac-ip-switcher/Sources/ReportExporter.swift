import Foundation

enum DiagnosticModuleType: String, Codable, Sendable {
    case pingTop = "PingTop 多目标监控"
    case mtr = "MTR 路径诊断"
    case nmap = "Nmap 端口核验"
    case jointDiagnosis = "一键联合诊断"

    // JSON 保留现有枚举值，面向读者的报告跟随工作台命名。
    var reportTitle: String {
        let tab: WorkbenchTab
        switch self {
        case .pingTop: tab = .pingTop
        case .mtr: tab = .mtr
        case .nmap: tab = .nmap
        case .jointDiagnosis: tab = .joint
        }
        return tab.title + (tab == .pingTop ? " 报告" : "报告")
    }
}

struct DiagnosticReportRow: Codable, Equatable, Sendable {
    let cells: [String: String]
}

struct DiagnosticReportPayload: Codable, Equatable, Sendable {
    let generatedAt: Date
    let localContext: LocalNetworkContext
    let module: DiagnosticModuleType
    let sampleCount: Int
    let equivalentCommands: [String]
    let headers: [String]
    let rows: [DiagnosticReportRow]
    let conclusions: [String]
    let disclaimer: String
}

enum ReportExporter {
    static let fixedDisclaimer = "工具输出仅为证据拼图，未验证边界说明：ICMP 无响应不等同主机断电，单跳丢包不等同端到端故障，端口状态需结合 ACL/防火墙、服务监听与回程路由综合核实。"

    // 累计值可能超过 Int32。整数保留原宽度，只对百分比做小数格式化。
    static func transmissionSummary(sent: Int, received: Int, loss: Double) -> String {
        "共发送 \(sent) 次，收到 \(received) 次应答，综合丢包率 \(formatDouble(loss, decimals: 1))%。"
    }

    static func responseSummary(sent: Int, received: Int, loss: Double) -> String {
        "\(received)/\(sent) 次应答 · 丢包 \(formatDouble(loss, decimals: 1))%"
    }

    // MARK: - Payload Factories

    @MainActor
    static func payload(from store: PingTopStore, context: LocalNetworkContext = .capture()) -> DiagnosticReportPayload {
        var headers = ["目标", "解析IP", "状态", "发送", "接收", "丢包率(%)", "最近(ms)", "最小(ms)", "平均(ms)", "最大(ms)", "抖动(ms)"]
        let items = store.filteredAndSortedItems
        let baseline = store.baselineDate
        let baselineTime = baseline.map { ISO8601DateFormatter().string(from: $0) }
        if let baselineTime {
            // A zero-row CSV has only its header. Keep the measurement window without adding a fictitious target.
            let marker = items.isEmpty ? "核对起点 \(baselineTime)（0 个匹配）" : "核对起点"
            headers += [marker, "起点后发送", "起点后接收", "区间核对"]
        }
        let rows = items.map { item in
            var cells = [
                "目标": item.targetInput,
                "解析IP": item.resolvedIP ?? "—",
                "状态": item.state.probeErrorDetail ?? item.state.label,
                "发送": "\(item.stats.sent)",
                "接收": "\(item.stats.received)",
                "丢包率(%)": formatOptional(item.stats.sent > 0 ? item.stats.lossPercent : nil, decimals: 1),
                "最近(ms)": formatOptional(item.stats.lastMs),
                "最小(ms)": formatOptional(item.stats.minMs),
                "平均(ms)": formatOptional(item.stats.avgMs),
                "最大(ms)": formatOptional(item.stats.maxMs),
                "抖动(ms)": formatOptional(item.stats.stdDevMs)
            ]
            if let baselineTime {
                cells["核对起点"] = baselineTime
                let counts = store.intervalCounts(for: item)
                cells["起点后发送"] = counts.map { "\($0.sent)" } ?? "—"
                cells["起点后接收"] = counts.map { "\($0.received)" } ?? "—"
                cells["区间核对"] = store.matches(item, filter: .clean) ? "零丢包" : "待复核"
            }
            return DiagnosticReportRow(cells: cells)
        }

        let sent = items.reduce(0) { $0 + $1.stats.sent }
        let received = items.reduce(0) { $0 + $1.stats.received }
        let alive = items.filter { $0.state == .alive }.count
        let abnormal = items.filter { $0.state.isAbnormal }.count
        let paused = items.filter { $0.state == .paused }.count
        let pending = items.count - alive - abnormal - paused
        var conclusions = [
            "当前筛选结果共 \(items.count) 台，正常 \(alive) 台、异常 \(abnormal) 台、暂停 \(paused) 台、等待 \(pending) 台。"
        ]
        if let baselineTime {
            conclusions.append("核对起点 \(baselineTime)。区间核对使用起点后的样本，其余统计列为累计值。")
        }
        if store.resultFilter != .all || store.scopedIDs != nil {
            conclusions.append("筛选为\(store.resultFilter.rawValue)，搜索与圈选范围内共 \(store.scopedItems.count) 个目标。连通指最近一次有应答，可能有历史丢包。")
        }
        if sent > 0 {
            let loss = Double(sent - received) * 100.0 / Double(sent)
            conclusions.append(transmissionSummary(sent: sent, received: received, loss: loss))
        } else {
            conclusions.append("当前筛选结果暂无探测样本。")
        }

        let commands: [String]
        if !items.isEmpty, store.probeInterval.isFinite, store.probeInterval > 0,
           let period = Int(exactly: (store.probeInterval * 1000).rounded(.towardZero)), period > 0,
           let ifaceFlag = validatedFpingInterfaceFlag(store.selectedInterface) {
            let targets = items.map { $0.resolvedIP ?? $0.targetInput }
            let command = "fping -4 -l -p \(period)\(ifaceFlag) --"
            let argumentBytes = targets.reduce(command.utf8.count + 1) { bytes, target in
                bytes + target.utf8.count + 1 + MemoryLayout<UnsafePointer<CChar>>.stride
            }
            // Leave room for the shell environment and use one fping process at any target count.
            if argumentBytes <= 64 * 1024 {
                commands = ["\(command) \(targets.joined(separator: " "))"]
            } else {
                // fping reads stdin without positional targets. The delimiter cannot be a validated target.
                commands = ["\(command) <<'PINGTOP_TARGETS'\n\(targets.joined(separator: "\n"))\nPINGTOP_TARGETS"]
            }
            conclusions.append("复核命令按导出时的接口和间隔设置运行，目标覆盖当前筛选结果，包含列表中的暂停项。")
        } else {
            commands = []
        }

        return DiagnosticReportPayload(
            generatedAt: Date(),
            localContext: context,
            module: .pingTop,
            sampleCount: sent,
            equivalentCommands: commands,
            headers: headers,
            rows: rows,
            conclusions: conclusions,
            disclaimer: fixedDisclaimer
        )
    }

    @MainActor
    static func payload(from store: MTRStore, context: LocalNetworkContext? = nil) -> DiagnosticReportPayload {
        let localContext = store.samplingContext ?? context ?? .capture()
        let headers = ["跳数", "IP", "地址类型", "主机名", "发现(ms)", "发送", "丢包率(%)", "最近(ms)", "最小(ms)", "平均(ms)", "最大(ms)", "抖动(ms)"]
        let rows = store.hops.map { hop in
            DiagnosticReportRow(cells: [
                "跳数": "\(hop.hop)",
                "IP": hop.ip ?? "*",
                "地址类型": hop.ip.map(IPv4Scope.label(for:)) ?? "—",
                "发现(ms)": formatOptional(hop.discoveryRTT),
                "主机名": hop.hostname ?? "—",
                "发送": "\(hop.sampledLossPercent == nil ? 0 : hop.stats.sent)",
                "丢包率(%)": formatOptional(hop.sampledLossPercent, decimals: 1),
                "最近(ms)": formatOptional(hop.sampledLossPercent == nil ? nil : hop.lastMs),
                "最小(ms)": formatOptional(hop.sampledLossPercent == nil ? nil : hop.minMs),
                "平均(ms)": formatOptional(hop.sampledLossPercent == nil ? nil : hop.avgMs),
                "最大(ms)": formatOptional(hop.sampledLossPercent == nil ? nil : hop.maxMs),
                "抖动(ms)": formatOptional(hop.sampledLossPercent == nil ? nil : hop.stdDevMs)
            ])
        }

        let mode = store.samplingEngineMode ?? store.activeEngineMode
        var conclusions = ["引擎模式为\(mode.rawValue)。"]
        if let diag = store.diagnosis {
            conclusions.append("\(diag.title)。\(diag.detail)")
        } else {
            conclusions.append("尚无完整诊断结论。")
        }
        if store.samplingCommand != nil {
            conclusions.append(localContext.diagnosticRouteScope(interface: store.samplingInterface))
            if let device = store.estimatedInterface {
                conclusions.append("根据目标的本地源地址推断出接口为 \(device)，隧道可能隐藏中间跳。")
            } else if mode == .nativeTwoPhase, store.samplingInterface != nil {
                conclusions.append("已用 IP_BOUND_IF 绑定接口。系统 traceroute 的 -i 仅选源地址，复核路径可能不同。")
            }
            if mode == .nativeTwoPhase {
                conclusions.append("复核命令仅覆盖逐跳发现。随后由内置 ICMP 对有地址的跳点采样。星号处无可归属的采样，样本数按各跳已发送探测累计。")
            } else {
                conclusions.append("样本数仅统计可归属到已识别跳点的 mtr 探测，星号处的工具计数未计入。")
            }
        }

        return DiagnosticReportPayload(
            generatedAt: Date(),
            localContext: localContext,
            module: .mtr,
            sampleCount: store.hops.reduce(0) { $0 + ($1.sampledLossPercent == nil ? 0 : $1.stats.sent) },
            equivalentCommands: store.samplingCommand.map { [$0] } ?? [],
            headers: headers,
            rows: rows,
            conclusions: conclusions,
            disclaimer: fixedDisclaimer
        )
    }

    @MainActor
    static func payload(from store: NmapStore, context: LocalNetworkContext = .capture()) -> DiagnosticReportPayload {
        let headers = ["主机", "主机名", "主机状态", "协议", "端口", "端口状态", "原因", "服务", "产品/版本"]
        var rows: [DiagnosticReportRow] = []

        if let scan = store.result {
            for host in scan.hosts {
                if host.ports.isEmpty {
                    rows.append(DiagnosticReportRow(cells: [
                        "主机": host.address,
                        "主机名": host.hostname ?? "—",
                        "主机状态": host.status,
                        "协议": "—",
                        "端口": "—",
                        "端口状态": "—",
                        "原因": host.statusReason,
                        "服务": "—",
                        "产品/版本": "—"
                    ]))
                } else {
                    for port in host.ports {
                        let productVersion = [port.product, port.version].filter { !$0.isEmpty }.joined(separator: " ")
                        rows.append(DiagnosticReportRow(cells: [
                            "主机": host.address,
                            "主机名": host.hostname ?? "—",
                            "主机状态": host.status,
                            "协议": port.protocolName,
                            "端口": "\(port.port)",
                            "端口状态": "\(port.state.badgeText) (\(port.state.rawValue))",
                            "原因": port.reason,
                            "服务": port.serviceName.isEmpty ? "—" : port.serviceName,
                            "产品/版本": productVersion.isEmpty ? "—" : productVersion
                        ]))
                    }
                }
            }
        }

        let conclusions: [String]
        if let scan = store.result {
            conclusions = [
                "执行引擎：\(scan.engineLabel)",
                scan.summary
            ]
        } else {
            conclusions = ["尚未执行端口核验。"]
        }

        return DiagnosticReportPayload(
            generatedAt: Date(),
            localContext: context,
            module: .nmap,
            sampleCount: rows.count,
            equivalentCommands: [store.result?.commandLine ?? store.equivalentCommandPreview],
            headers: headers,
            rows: rows,
            conclusions: conclusions,
            disclaimer: fixedDisclaimer
        )
    }

    @MainActor
    static func payload(from store: JointDiagnosisStore) -> DiagnosticReportPayload {
        guard let snap = store.snapshot else {
            return DiagnosticReportPayload(
                generatedAt: Date(),
                localContext: .capture(),
                module: .jointDiagnosis,
                sampleCount: 0,
                equivalentCommands: [],
                headers: ["维度", "结果"],
                rows: [],
                conclusions: ["尚未运行综合诊断。"],
                disclaimer: fixedDisclaimer
            )
        }
        return payload(from: snap)
    }

    static func payload(from snap: JointDiagnosisSnapshot) -> DiagnosticReportPayload {
        let headers = ["阶段", "对象", "指标/状态", "详情"]
        var rows: [DiagnosticReportRow] = []

        let target = snap.resolvedIP ?? snap.pingSummary?.targetIP ?? snap.targetInput
        if let ping = snap.pingSummary {
            let status = ping.sampledLossPercent.map {
                responseSummary(sent: ping.sent, received: ping.received, loss: $0)
            } ?? "无有效样本"
            rows.append(DiagnosticReportRow(cells: [
                "阶段": "1. 目标 ICMP",
                "对象": ping.targetIP,
                "指标/状态": status,
                "详情": "最小/平均/最大 \(formatOptional(ping.minMs))/\(formatOptional(ping.avgMs))/\(formatOptional(ping.maxMs)) ms · 抖动 \(formatOptional(ping.stdDevMs)) ms"
            ]))
        } else {
            rows.append(DiagnosticReportRow(cells: [
                "阶段": "1. 目标 ICMP",
                "对象": target,
                "指标/状态": "未取得采样结果",
                "详情": "—"
            ]))
        }

        if snap.mtrHops.isEmpty {
            rows.append(DiagnosticReportRow(cells: [
                "阶段": "2. 路径采样",
                "对象": target,
                "指标/状态": snap.mtrDiagnosis?.title ?? "未取得路径结果",
                "详情": snap.mtrDiagnosis?.detail ?? "—"
            ]))
        }
        for hop in snap.mtrHops {
            let loss = hop.sampledLossPercent
            let status = loss.map { responseSummary(sent: hop.stats.sent, received: hop.stats.received, loss: $0) }
                ?? (hop.ip == nil ? "跳点地址未知 · 未逐跳采样" : "无有效样本")
            rows.append(DiagnosticReportRow(cells: [
                "阶段": "2. 路径第 \(hop.hop) 跳",
                "对象": hop.ip ?? "*",
                "指标/状态": status,
                "详情": loss == nil ? "—" : "平均 \(formatOptional(hop.avgMs)) ms · 抖动 \(formatOptional(hop.stdDevMs)) ms"
            ]))
        }

        let targetHosts = snap.nmapResult?.hosts.filter { $0.address == target } ?? []
        let ports = targetHosts.flatMap(\.ports)
        for port in ports {
            rows.append(DiagnosticReportRow(cells: [
                "阶段": "3. 端口核验",
                "对象": "\(target):\(port.port)/\(port.protocolName)",
                "指标/状态": "\(port.state.badgeText) (\(port.state.rawValue))",
                "详情": [port.serviceName, port.reason].filter { !$0.isEmpty }.joined(separator: " · ")
            ]))
        }
        if ports.isEmpty {
            let reasons = targetHosts.map(\.statusReason).filter { !$0.isEmpty }
            rows.append(DiagnosticReportRow(cells: [
                "阶段": "3. 端口核验",
                "对象": target,
                "指标/状态": "未采集到目标端口状态",
                "详情": reasons.isEmpty ? "—" : reasons.joined(separator: " · ")
            ]))
        }

        let pingSampleCount = snap.pingSummary?.sent ?? 0
        let pathSampleCount = snap.mtrHops.reduce(0) { $0 + ($1.sampledLossPercent == nil ? 0 : $1.stats.sent) }
        var conclusions = [snap.localContext.diagnosticRouteScope(interface: snap.interface)]
        if let conclusion = snap.conclusion {
            conclusions.append("目标 ICMP · \(conclusion.reachabilityLayer)")
            conclusions.append("逐跳路径 · \(conclusion.pathLayer)")
            conclusions.append("端口核验 · \(conclusion.serviceLayer)")
            conclusions.append("综合判断 · \(conclusion.overallSummary)")
        } else {
            conclusions.append("尚未生成综合结论。")
        }
        conclusions.append("样本数含目标 ICMP 发送 \(pingSampleCount) 次、逐跳 ICMP 发送 \(pathSampleCount) 次、目标端口状态 \(ports.count) 条。")
        conclusions.append("路径复核命令仅覆盖逐跳发现。内置 ICMP 采样仅覆盖有地址的跳点。端口请求范围为 \(snap.portSpec)。")
        if let scan = snap.nmapResult {
            conclusions.append("端口采集引擎为\(scan.engineLabel)。")
        }

        let sampleTotal = pingSampleCount + pathSampleCount + ports.count

        return DiagnosticReportPayload(
            generatedAt: snap.timestamp,
            localContext: snap.localContext,
            module: .jointDiagnosis,
            sampleCount: sampleTotal,
            equivalentCommands: snap.equivalentCommands,
            headers: headers,
            rows: rows,
            conclusions: conclusions,
            disclaimer: fixedDisclaimer
        )
    }

    // MARK: - Exporters

    static func toMarkdown(_ payload: DiagnosticReportPayload) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withTimeZone]
        let timestampText = formatter.string(from: payload.generatedAt)

        var lines: [String] = []
        lines.append("# \(payload.module.reportTitle)")
        lines.append("")
        lines.append("- 生成时间：\(timestampText)")
        lines.append("- 本机网络上下文：\(payload.localContext.summaryLine)")
        lines.append("- 采集样本数：\(payload.sampleCount)")
        lines.append("")

        if !payload.equivalentCommands.isEmpty {
            lines.append("## 等效复核命令")
            lines.append("")
            for cmd in payload.equivalentCommands {
                lines.append("```sh")
                lines.append(cmd)
                lines.append("```")
            }
            lines.append("")
        }

        if !payload.headers.isEmpty {
            lines.append("## 结构化结果")
            lines.append("")
            lines.append("| " + payload.headers.map(escapeMarkdownCell).joined(separator: " | ") + " |")
            lines.append("| " + payload.headers.map { _ in "---" }.joined(separator: " | ") + " |")
            for row in payload.rows {
                let values = payload.headers.map { escapeMarkdownCell(row.cells[$0] ?? "") }
                lines.append("| " + values.joined(separator: " | ") + " |")
            }
            lines.append("")
        }

        if !payload.conclusions.isEmpty {
            lines.append("## 诊断结论与核对提示")
            lines.append("")
            for item in payload.conclusions {
                lines.append("- \(item)")
            }
            lines.append("")
        }

        lines.append("> \(payload.disclaimer)")
        return lines.joined(separator: "\n")
    }

    static func toJSON(_ payload: DiagnosticReportPayload) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(payload)
    }

    static func fromJSON(_ data: Data) throws -> DiagnosticReportPayload {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(DiagnosticReportPayload.self, from: data)
    }

    static func toCSV(_ payload: DiagnosticReportPayload) -> String {
        guard !payload.headers.isEmpty else { return "" }
        var lines: [String] = []
        lines.append(payload.headers.map(escapeCSVField).joined(separator: ","))
        for row in payload.rows {
            let record = payload.headers.map { escapeCSVField(row.cells[$0] ?? "") }.joined(separator: ",")
            lines.append(record)
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    static func escapeCSVField(_ value: String) -> String {
        let needsQuotes = value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r")
        guard needsQuotes else { return value }
        let doubled = value.replacingOccurrences(of: "\"", with: "\"\"")
        return "\"\(doubled)\""
    }

    private static func validatedFpingInterfaceFlag(_ name: String?) -> String? {
        do {
            return try TargetValidator.validateInterface(name).map { " -I \($0)" } ?? ""
        } catch {
            return nil
        }
    }

    private static func escapeMarkdownCell(_ value: String) -> String {
        // GFM 先按竖线分列，再解析行内标记。原文反斜杠用实体，避免参与分列转义。
        var result = ""
        for scalar in value.replacingOccurrences(of: "\r\n", with: " ").unicodeScalars {
            switch scalar {
            case "\r", "\n": result += " "
            case "|": result += "\\|"
            case "\\": result += "&#92;"
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "*", "_", "~", "`", "[", "]":
                result += "\\"
                result.unicodeScalars.append(scalar)
            case "." where result.suffix(3).lowercased() == "www":
                result += "\\."
            default:
                result.unicodeScalars.append(scalar)
            }
        }
        // 只打断网址的自动链接语法，保留 IP、端口和小数的写法。
        result = result.replacingOccurrences(of: "://", with: "\\://")
        guard result.contains("@") else { return result }
        // 邮箱可能在实体解码后才被识别。用空注释隔开文本节点，不向可见地址插入字符。
        return result.replacingOccurrences(
            of: #"(?<=[a-zA-Z0-9._+-])@(?=[a-zA-Z0-9_\\-]+\.)"#,
            with: "@<!---->",
            options: .regularExpression
        )
    }

    private static func formatOptional(_ value: Double?, decimals: Int = 2) -> String {
        guard let value else { return "—" }
        return formatDouble(value, decimals: decimals)
    }

    private static func formatDouble(_ value: Double, decimals: Int) -> String {
        String(format: "%.\(decimals)f", value)
    }
}
