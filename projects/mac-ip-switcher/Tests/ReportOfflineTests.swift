#if REGRESSION
import Foundation

// 完整回归和独立入口共用。后者只在内存中构造报告，不采集本机网络上下文。
enum ReportOfflineTests {
    static func run() throws {
        var failed = false
        func check(_ condition: Bool, _ message: String) {
            if !condition {
                failed = true
                print("报告离线测试失败：\(message)")
            }
        }

        let time = Date(timeIntervalSince1970: 0)
        let context = LocalNetworkContext(
            capturedAt: time, defaultExitDescription: "模拟出口",
            defaultExitDevice: nil, primaryIPv4: nil, interfaces: []
        )
        let text = #"*模拟* A\|B [示例] <br>"# + "\n下一行, \"Sample\""
        let payload = DiagnosticReportPayload(
            generatedAt: time, localContext: context, module: .pingTop, sampleCount: 1,
            equivalentCommands: [], headers: ["标签", "说明"],
            rows: [.init(cells: ["标签": "模拟甲", "说明": text])],
            conclusions: [], disclaimer: "仅供模拟"
        )

        let markdown = ReportExporter.toMarkdown(payload)
        let sampleTable = markdown.components(separatedBy: "\n").filter { $0.hasPrefix("|") }
        check(sampleTable.count == 3 && markdown.contains("模拟出口"), "Markdown 表格行数或模拟上下文错误")
        check(sampleTable.last == #"| 模拟甲 | \*模拟\* A&#92;\|B \[示例\] &lt;br&gt; 下一行, "Sample" |"#,
              "Markdown 特殊字符丢失、误分列或换行错误")

        let literalHeader = "*说明*|备注\r\n续"
        let literalPayload = DiagnosticReportPayload(
            generatedAt: time,
            localContext: context,
            module: .nmap,
            sampleCount: 3,
            equivalentCommands: [],
            headers: [literalHeader, "结果"],
            rows: [
                DiagnosticReportRow(cells: [
                    literalHeader: #"甲\|乙\\|丙|丁\"#,
                    "结果": "一\r\n二\r三\n四"
                ]),
                DiagnosticReportRow(cells: [
                    literalHeader: #"<em>原文</em> &lt; &#42; &#92; [^1]"#,
                    "结果": #"**粗体** _斜体_ ~~删除~~ `代码` \* [链接](目标) ![图][引用]"#
                ]),
                DiagnosticReportRow(cells: [
                    literalHeader: "https://example.test/a?b=1&c=2 www.example.test user@example.test",
                    "结果": "主机 192.0.2.1:443，延迟 12.50 ms (0%)"
                ])
            ],
            conclusions: [],
            disclaimer: ReportExporter.fixedDisclaimer
        )
        let literalMD = ReportExporter.toMarkdown(literalPayload)
        let table = literalMD.components(separatedBy: "\n").filter { $0.hasPrefix("|") }
        check(table == [
            #"| \*说明\*\|备注 续 | 结果 |"#,
            "| --- | --- |",
            #"| 甲&#92;\|乙&#92;&#92;\|丙\|丁&#92; | 一 二 三 四 |"#,
            #"| &lt;em&gt;原文&lt;/em&gt; &amp;lt; &amp;#42; &amp;#92; \[^1\] | \*\*粗体\*\* \_斜体\_ \~\~删除\~\~ \`代码\` &#92;\* \[链接\](目标) !\[图\]\[引用\] |"#,
            #"| https\://example.test/a?b=1&amp;c=2 www\.example.test user@<!---->example.test | 主机 192.0.2.1:443，延迟 12.50 ms (0%) |"#
        ], "Markdown 表头和数据应保留原文，竖线不分列，换行各折为一个空格")
        let tableText = table.joined(separator: "\n")
        for marker in ["<em>", "[^1]", "[链接](", "![图]", "https://", "www.", "user@example.test"] {
            check(!tableText.contains(marker), "Markdown 表格不应保留可解析的标记 \(marker)")
        }

        // RFC 4180 CSV escaping checks
        // 本例仅末列带引号，按完整字段还原，避免按逗号或换行拆分字段内容。
        let csv = ReportExporter.toCSV(payload)
        let prefix = "标签,说明\r\n模拟甲,\""
        let suffix = "\"\r\n"
        check(csv.hasPrefix(prefix) && csv.hasSuffix(suffix), "CSV 表头、引号或行尾错误")
        let field = String(csv.dropFirst(prefix.count).dropLast(suffix.count))
        check(field.contains("\"\"Sample\"\"") && field.replacingOccurrences(of: "\"\"", with: "\"") == text,
              "CSV 引号转义或字段往返错误")

        let json = try ReportExporter.toJSON(payload)
        let decoded = try ReportExporter.fromJSON(json)
        check(decoded == payload, "JSON 往返改变了报告内容")
        do {
            _ = try ReportExporter.fromJSON(json.dropLast())
            check(false, "JSON 不应接受截断的报告")
        } catch is DecodingError {}

        let count = Int(Int32.max) + 1
        let summary = ReportExporter.transmissionSummary(sent: count, received: count, loss: 0)
        check(summary == "共发送 2147483648 次，收到 2147483648 次应答，综合丢包率 0.0%。",
              "统计超过 Int32 上限时文案错误")
        let ratio = ReportExporter.responseSummary(sent: count + 1, received: count, loss: 0.01)
        check(ratio == "2147483648/2147483649 次应答 · 丢包 0.0%", "联合报告应答数超过 Int32 上限")
        check(ReportExporter.transmissionSummary(sent: 3, received: 2, loss: 100.0 / 3) ==
              "共发送 3 次，收到 2 次应答，综合丢包率 33.3%。", "正常报告的百分比精度")
        // 用内存中的已编码统计量构造边界，不发包，也不需要循环数十亿次。
        func counters(_ sent: Int, _ received: Int) throws -> RollingPingStats {
            let data = try JSONEncoder().encode(RollingPingStats())
            guard var fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw Failure.mismatch
            }
            fields["sent"] = sent
            fields["received"] = received
            return try JSONDecoder().decode(RollingPingStats.self,
                                            from: JSONSerialization.data(withJSONObject: fields))
        }
        let complete = try counters(count, count)
        let half = try counters(count * 2, count)
        let endpoint = MTRDiagnostics.analyze(hops: [], endpoint: ("192.0.2.3", complete))
        check(endpoint.detail.contains("收到 2147483648/2147483648 次应答，丢包 0.0%"), "终点计数截断")
        let hops = [
            MTRHopItem(hop: 1, ip: "192.0.2.1", stats: half),
            MTRHopItem(hop: 2, ip: "192.0.2.2", stats: half),
            MTRHopItem(hop: 3, ip: "192.0.2.3", isTarget: true, stats: complete)
        ]
        let path = MTRDiagnostics.analyze(hops: hops)
        check(path.detail.contains("第 1 跳收到 2147483648/4294967296 次应答，丢包 50.0%"), "中间跳计数截断")
        check(path.detail.contains("对目标的 ICMP 探测收到 2147483648/2147483648 次应答"), "目标计数截断")
        if failed { throw Failure.mismatch }
    }

    private enum Failure: Error { case mismatch }
}

#if REPORT_OFFLINE_TESTS
@main
private enum ReportOfflineMain {
    static func main() {
        do {
            try ReportOfflineTests.run()
            print("报告离线测试通过")
        } catch {
            print("报告离线测试失败")
            exit(1)
        }
    }
}
#endif
#endif
