import Foundation

enum DiagnosticModuleType: String, Codable, Sendable {
    case pingTop = "PingTop 多目标监控"
    case mtr = "MTR 路径诊断"
    case nmap = "Nmap 端口核验"
    case jointDiagnosis = "一键联合诊断"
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

    // MARK: - Payload Factories

    @MainActor
    static func payload(from store: PingTopStore, context: LocalNetworkContext = .capture()) -> DiagnosticReportPayload {
        let headers = ["目标", "解析IP", "状态", "发送", "接收", "丢包率(%)", "最近(ms)", "最小(ms)", "平均(ms)", "最大(ms)", "抖动(ms)"]
        let rows = store.filteredAndSortedItems.map { item in
            DiagnosticReportRow(cells: [
                "目标": item.targetInput,
                "解析IP": item.resolvedIP ?? "—",
                "状态": item.state.label,
                "发送": "\(item.stats.sent)",
                "接收": "\(item.stats.received)",
                "丢包率(%)": formatDouble(item.stats.lossPercent, decimals: 1),
                "最近(ms)": formatOptional(item.stats.lastMs),
                "最小(ms)": formatOptional(item.stats.minMs),
                "平均(ms)": formatOptional(item.stats.avgMs),
                "最大(ms)": formatOptional(item.stats.maxMs),
                "抖动(ms)": formatOptional(item.stats.stdDevMs)
            ])
        }

        let ifaceFlag = store.selectedInterface.map { " -I \($0)" } ?? ""
        let targetList = store.items.prefix(5).map(\.targetInput).joined(separator: " ")
        let suffix = store.items.count > 5 ? " ...(共\(store.items.count)个)" : ""
        let cmd = targetList.isEmpty ? "fping -l -p \(Int(store.probeInterval * 1000))\(ifaceFlag)" : "fping -l -p \(Int(store.probeInterval * 1000))\(ifaceFlag) -- \(targetList)\(suffix)"

        let conclusions = [
            "监控目标共 \(store.totalCount) 台：正常 \(store.aliveCount) 台、异常 \(store.abnormalCount) 台、暂停 \(store.pausedCount) 台。",
            String(format: "总发包 %d 次，综合丢包率 %.1f%%。", store.totalSent, store.overallLossPercent)
        ]

        return DiagnosticReportPayload(
            generatedAt: Date(),
            localContext: context,
            module: .pingTop,
            sampleCount: store.totalSent,
            equivalentCommands: [cmd],
            headers: headers,
            rows: rows,
            conclusions: conclusions,
            disclaimer: fixedDisclaimer
        )
    }

    @MainActor
    static func payload(from store: MTRStore, context: LocalNetworkContext = .capture()) -> DiagnosticReportPayload {
        let headers = ["跳数", "IP", "主机名", "发送", "丢包率(%)", "最近(ms)", "最小(ms)", "平均(ms)", "最大(ms)", "抖动(ms)"]
        let rows = store.hops.map { hop in
            DiagnosticReportRow(cells: [
                "跳数": "\(hop.hop)",
                "IP": hop.ip ?? "*",
                "主机名": hop.hostname ?? "—",
                "发送": "\(hop.stats.sent)",
                "丢包率(%)": formatDouble(hop.stats.lossPercent, decimals: 1),
                "最近(ms)": formatOptional(hop.stats.lastMs),
                "最小(ms)": formatOptional(hop.stats.minMs),
                "平均(ms)": formatOptional(hop.stats.avgMs),
                "最大(ms)": formatOptional(hop.stats.maxMs),
                "抖动(ms)": formatOptional(hop.stats.stdDevMs)
            ])
        }

        var conclusions: [String] = ["引擎模式：\(store.activeEngineMode.rawValue)"]
        if let diag = store.diagnosis {
            conclusions.append("\(diag.title)：\(diag.detail)")
        } else {
            conclusions.append("尚无完整诊断结论。")
        }

        return DiagnosticReportPayload(
            generatedAt: Date(),
            localContext: context,
            module: .mtr,
            sampleCount: store.currentRound,
            equivalentCommands: [store.equivalentCommandPreview],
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
                conclusions: ["尚未运行联合诊断。"],
                disclaimer: fixedDisclaimer
            )
        }
        return payload(from: snap)
    }

    static func payload(from snap: JointDiagnosisSnapshot) -> DiagnosticReportPayload {
        let headers = ["阶段", "对象", "指标/状态", "详情"]
        var rows: [DiagnosticReportRow] = []

        if let ping = snap.pingSummary {
            rows.append(DiagnosticReportRow(cells: [
                "阶段": "1. 存活与稳定性",
                "对象": ping.targetIP,
                "指标/状态": String(format: "%d/%d · 丢包 %.1f%%", ping.received, ping.sent, ping.lossPercent),
                "详情": String(format: "最小/平均/最大 %.2f/%.2f/%.2f ms · 抖动 %.2f ms", ping.minMs ?? 0, ping.avgMs ?? 0, ping.maxMs ?? 0, ping.stdDevMs ?? 0)
            ]))
        }

        for hop in snap.mtrHops {
            rows.append(DiagnosticReportRow(cells: [
                "阶段": "2. 路径第 \(hop.hop) 跳",
                "对象": hop.ip ?? "*",
                "指标/状态": String(format: "丢包 %.1f%%", hop.stats.lossPercent),
                "详情": String(format: "平均 %@ ms · 抖动 %@ ms", formatOptional(hop.stats.avgMs), formatOptional(hop.stats.stdDevMs))
            ]))
        }

        if let nmap = snap.nmapResult {
            for host in nmap.hosts {
                for port in host.ports {
                    rows.append(DiagnosticReportRow(cells: [
                        "阶段": "3. 端口核验",
                        "对象": "\(host.address):\(port.port)/\(port.protocolName)",
                        "指标/状态": "\(port.state.badgeText) (\(port.state.rawValue))",
                        "详情": [port.serviceName, port.reason].filter { !$0.isEmpty }.joined(separator: " · ")
                    ]))
                }
            }
        }

        var conclusions: [String] = []
        if let conclusion = snap.conclusion {
            conclusions.append("第一层（活不活 & 稳不稳）：\(conclusion.reachabilityLayer)")
            conclusions.append("第二层（哪里坏）：\(conclusion.pathLayer)")
            conclusions.append("第三层（开什么）：\(conclusion.serviceLayer)")
            conclusions.append("第四层（综合结论）：\(conclusion.overallSummary)")
            conclusions.append(contentsOf: conclusion.falsePositiveChecks)
        } else {
            conclusions.append("联合诊断尚未全部完成。")
        }

        let sampleTotal = (snap.pingSummary?.sent ?? 0)
            + snap.mtrHops.reduce(0) { $0 + $1.stats.sent }
            + (snap.nmapResult?.hosts.reduce(0) { $0 + $1.ports.count } ?? 0)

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
        lines.append("# \(payload.module.rawValue) 诊断报告")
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

    private static func escapeMarkdownCell(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "|", with: "\\|")
    }

    private static func formatOptional(_ value: Double?, decimals: Int = 2) -> String {
        guard let value else { return "—" }
        return formatDouble(value, decimals: decimals)
    }

    private static func formatDouble(_ value: Double, decimals: Int) -> String {
        String(format: "%.\(decimals)f", value)
    }
}
