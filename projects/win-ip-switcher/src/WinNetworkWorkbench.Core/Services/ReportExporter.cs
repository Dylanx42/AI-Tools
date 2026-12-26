using System.Text;
using System.Text.Json;
using WinNetworkWorkbench.Core.Models;

namespace WinNetworkWorkbench.Core.Services;

public static class ReportExporter
{
    public const string FixedDisclaimer =
        "工具输出仅为证据拼图，未验证边界说明：ICMP 无响应不等同主机断电，单跳丢包不等同端到端故障，端口状态需结合 ACL/防火墙、服务监听与回程路由综合核实。";

    public static DiagnosticReportPayload BuildPingTopPayload(
        IReadOnlyList<PingHostItem> displayedItems,
        LocalNetworkContext context,
        string? selectedInterface,
        double probeIntervalSec,
        DateTimeOffset? baselineDate)
    {
        bool hasBaseline = baselineDate is not null;
        var headers = new List<string> { "目标", "解析 IP", "状态", "发送", "接收", "丢包率", "最近 ms", "平均 ms", "最小 ms", "最大 ms", "抖动 ms" };
        if (hasBaseline)
        {
            string bHeader = displayedItems.Count == 0
                ? $"核对起点（{baselineDate:yyyy-MM-dd HH:mm:ss}）"
                : "核对起点";
            headers.AddRange([bHeader, "起点后发送", "起点后接收", "区间核对"]);
        }

        var rows = new List<DiagnosticReportRow>(displayedItems.Count);
        int totalSent = 0;
        foreach (var item in displayedItems)
        {
            totalSent += item.Stats.Sent;
            var cells = new Dictionary<string, string>
            {
                ["目标"] = item.TargetInput,
                ["解析 IP"] = item.ResolvedIP ?? "—",
                ["状态"] = item.State.DisplayLabel(),
                ["发送"] = item.Stats.Sent.ToString(),
                ["接收"] = item.Stats.Received.ToString(),
                ["丢包率"] = item.Stats.Sent > 0 ? $"{item.Stats.LossPercent:F1}%" : "—",
                ["最近 ms"] = Fmt(item.Stats.LastMs),
                ["平均 ms"] = Fmt(item.Stats.AvgMs),
                ["最小 ms"] = Fmt(item.Stats.MinMs),
                ["最大 ms"] = Fmt(item.Stats.MaxMs),
                ["抖动 ms"] = Fmt(item.Stats.StdDevMs)
            };

            if (hasBaseline)
            {
                cells[headers[11]] = baselineDate!.Value.ToString("yyyy-MM-dd HH:mm:ss");
                cells["起点后发送"] = item.IntervalSent?.ToString() ?? "—";
                cells["起点后接收"] = item.IntervalReceived?.ToString() ?? "—";
                cells["区间核对"] = PingHandoverBuilder.IsClean(item, true)
                    ? "区间零丢包"
                    : PingHandoverBuilder.ReviewReason(item, true);
            }

            rows.Add(new DiagnosticReportRow(cells));
        }

        int online = displayedItems.Count(PingHandoverBuilder.IsOnline);
        int clean = displayedItems.Count(i => PingHandoverBuilder.IsClean(i, hasBaseline));
        int abnormal = displayedItems.Count(i => i.State.IsAbnormal());

        var eqCmds = new List<string>();
        if (displayedItems.Count > 0)
        {
            var sampleTargets = string.Join(" ", displayedItems.Take(20).Select(i => i.TargetInput));
            eqCmds.Add($"# PowerShell 批量复核示例（间隔 {probeIntervalSec}s）\n" +
                       $"@({string.Join(", ", displayedItems.Take(20).Select(i => $"'{i.TargetInput}'"))}) | ForEach-Object {{ Test-Connection -TargetName $_ -Count 4 }}");
        }

        return new DiagnosticReportPayload(
            GeneratedAt: DateTimeOffset.Now,
            Module: "批量 Ping (PingTop)",
            LocalContextSummary: context.DiagnosticRouteScope(selectedInterface),
            SampleCount: totalSent,
            EquivalentCommands: eqCmds,
            Headers: headers,
            Rows: rows,
            Conclusions:
            [
                $"当前导出包含 {displayedItems.Count} 台目标：连通 {online} 台，{(hasBaseline ? "区间零丢包" : "零丢包")} {clean} 台，异常 {abnormal} 台。",
                hasBaseline ? $"核对起点时间：{baselineDate:yyyy-MM-dd HH:mm:ss}。" : "未标记核对起点，按累计样本统计。"
            ],
            Disclaimer: FixedDisclaimer);
    }

    public static DiagnosticReportPayload BuildMtrPayload(MtrStateSnapshot snap, LocalNetworkContext context)
    {
        var generated = DateTimeOffset.Now;
        var headers = new List<string> { "追踪目标", "导出时间", "跳数", "地址", "主机名", "地址类型", "丢包率", "发送", "发现 ms", "最近 ms", "平均 ms", "最小 ms", "最大 ms", "抖动 ms" };
        var rows = new List<DiagnosticReportRow>(snap.Hops.Count);
        int attributedSent = 0;

        foreach (var h in snap.Hops)
        {
            if (h.LossPercent is not null) attributedSent += h.Sent;
            rows.Add(new DiagnosticReportRow(new Dictionary<string, string>
            {
                ["追踪目标"] = snap.TargetInput,
                ["导出时间"] = generated.ToString("O"),
                ["跳数"] = h.IsTarget ? $"{h.Hop} (目标)" : h.Hop.ToString(),
                ["地址"] = h.Address ?? "*",
                ["主机名"] = h.Hostname ?? "—",
                ["地址类型"] = h.ScopeLabel ?? "—",
                ["丢包率"] = h.LossPercent is double l ? $"{l:F1}%" : "—",
                ["发送"] = h.Sent > 0 ? h.Sent.ToString() : "—",
                ["发现 ms"] = Fmt(h.DiscoveryMs),
                ["最近 ms"] = Fmt(h.LastMs),
                ["平均 ms"] = Fmt(h.AvgMs),
                ["最小 ms"] = Fmt(h.BestMs),
                ["最大 ms"] = Fmt(h.WorstMs),
                ["抖动 ms"] = Fmt(h.StdDevMs)
            }));
        }

        var conclusions = new List<string>();
        if (snap.Diagnosis is not null)
            conclusions.Add($"{snap.Diagnosis.Title}：{snap.Diagnosis.Summary}");
        if (snap.ClashEvidence is not null)
            conclusions.Add($"Clash 分流核对（{snap.ClashEvidence.Domain}）：规则 {snap.ClashEvidence.Rule}" +
                            $"{(string.IsNullOrEmpty(snap.ClashEvidence.RulePayload) ? "" : $" ({snap.ClashEvidence.RulePayload})")}，" +
                            $"链路 {string.Join(" → ", snap.ClashEvidence.Chains)}");

        return new DiagnosticReportPayload(
            GeneratedAt: generated,
            Module: "路径追踪 (MTR)",
            LocalContextSummary: context.DiagnosticRouteScope(snap.SelectedInterface),
            SampleCount: attributedSent,
            EquivalentCommands: string.IsNullOrEmpty(snap.EquivalentCommand) ? [] : [snap.EquivalentCommand],
            Headers: headers,
            Rows: rows,
            Conclusions: conclusions,
            Disclaimer: FixedDisclaimer);
    }

    public static DiagnosticReportPayload BuildNmapPayload(NmapStateSnapshot snap, LocalNetworkContext context)
    {
        var headers = new List<string> { "主机地址", "主机名", "主机状态", "端口", "协议", "端口状态", "服务", "版本", "判定依据" };
        var rows = new List<DiagnosticReportRow>();
        int sampleCount = 0;

        foreach (var h in snap.Hosts)
        {
            if (h.Ports.Count == 0)
            {
                sampleCount++;
                rows.Add(new DiagnosticReportRow(new Dictionary<string, string>
                {
                    ["主机地址"] = h.Address,
                    ["主机名"] = h.Hostname ?? "—",
                    ["主机状态"] = h.Status,
                    ["端口"] = "—",
                    ["协议"] = "—",
                    ["端口状态"] = "—",
                    ["服务"] = "—",
                    ["版本"] = "—",
                    ["判定依据"] = string.IsNullOrEmpty(h.StatusReason) ? "—" : h.StatusReason
                }));
            }
            else
            {
                foreach (var p in h.Ports)
                {
                    sampleCount++;
                    rows.Add(new DiagnosticReportRow(new Dictionary<string, string>
                    {
                        ["主机地址"] = h.Address,
                        ["主机名"] = h.Hostname ?? "—",
                        ["主机状态"] = h.Status,
                        ["端口"] = p.Port.ToString(),
                        ["协议"] = p.Protocol,
                        ["端口状态"] = p.StateRaw,
                        ["服务"] = string.IsNullOrEmpty(p.Service) ? "—" : p.Service,
                        ["版本"] = string.IsNullOrEmpty(p.Version) ? "—" : p.Version,
                        ["判定依据"] = string.IsNullOrEmpty(p.Reason) ? "—" : p.Reason
                    }));
                }
            }
        }

        return new DiagnosticReportPayload(
            GeneratedAt: DateTimeOffset.Now,
            Module: "端口检测 (Nmap)",
            LocalContextSummary: context.DiagnosticRouteScope(snap.ResultInterface ?? snap.SelectedInterface),
            SampleCount: sampleCount,
            EquivalentCommands: string.IsNullOrEmpty(snap.EquivalentCommand) ? [] : [snap.EquivalentCommand],
            Headers: headers,
            Rows: rows,
            Conclusions: string.IsNullOrEmpty(snap.Summary) ? [] : [$"引擎：{snap.EngineLabel}；{snap.Summary}"],
            Disclaimer: FixedDisclaimer);
    }

    public static DiagnosticReportPayload BuildJointPayload(JointStateSnapshot snap)
    {
        var headers = new List<string> { "阶段", "对象", "指标/状态", "详情" };
        var rows = new List<DiagnosticReportRow>();
        int sampleCount = 0;

        if (snap.PingStats is not null)
        {
            sampleCount += snap.PingStats.Sent;
            rows.Add(new DiagnosticReportRow(new Dictionary<string, string>
            {
                ["阶段"] = "连通性",
                ["对象"] = snap.ResolvedIP ?? snap.TargetInput,
                ["指标/状态"] = $"{snap.PingStats.Received}/{snap.PingStats.Sent} 响应（丢包 {snap.PingStats.LossPercent:F1}%）",
                ["详情"] = $"最小 {Fmt(snap.PingStats.MinMs)} / 平均 {Fmt(snap.PingStats.AvgMs)} / 最大 {Fmt(snap.PingStats.MaxMs)} / 抖动 {Fmt(snap.PingStats.StdDevMs)} ms"
            }));
        }

        foreach (var h in snap.Hops)
        {
            if (h.LossPercent is not null) sampleCount += h.Sent;
            rows.Add(new DiagnosticReportRow(new Dictionary<string, string>
            {
                ["阶段"] = "路径",
                ["对象"] = $"第 {h.Hop} 跳 {(h.Address ?? "*")}",
                ["指标/状态"] = h.LossPercent is double l ? $"丢包 {l:F1}% · 平均 {Fmt(h.AvgMs)} ms" : "无应答",
                ["详情"] = h.ScopeLabel ?? "—"
            }));
        }

        if (snap.PortResult is not null)
        {
            foreach (var p in snap.PortResult.Ports)
            {
                sampleCount++;
                rows.Add(new DiagnosticReportRow(new Dictionary<string, string>
                {
                    ["阶段"] = "端口",
                    ["对象"] = $"{snap.PortResult.Address}:{p.Port}/{p.Protocol}",
                    ["指标/状态"] = p.StateRaw,
                    ["详情"] = $"{(string.IsNullOrEmpty(p.Service) ? "—" : p.Service)} ({p.Reason})"
                }));
            }
        }

        var conclusions = new List<string>();
        if (snap.Conclusion is not null)
        {
            conclusions.Add($"综合结论：{snap.Conclusion.OverallSummary}");
            conclusions.Add($"连通层：{snap.Conclusion.ReachabilityLayer}");
            conclusions.Add($"路径层：{snap.Conclusion.PathLayer}");
            conclusions.Add($"服务层：{snap.Conclusion.ServiceLayer}");
            conclusions.AddRange(snap.Conclusion.FalsePositiveChecks);
        }

        var ctxSummary = snap.CapturedContext?.DiagnosticRouteScope(snap.SelectedInterface) ?? "未采集网络上下文";
        return new DiagnosticReportPayload(
            GeneratedAt: DateTimeOffset.Now,
            Module: "综合诊断",
            LocalContextSummary: ctxSummary,
            SampleCount: sampleCount,
            EquivalentCommands: snap.EquivalentCommands,
            Headers: headers,
            Rows: rows,
            Conclusions: conclusions,
            Disclaimer: FixedDisclaimer);
    }

    public static string ToMarkdown(DiagnosticReportPayload payload)
    {
        var sb = new StringBuilder();
        sb.AppendLine($"# 网络工作台诊断报告 · {payload.Module}");
        sb.AppendLine();
        sb.AppendLine($"- **生成时间**：{payload.GeneratedAt:yyyy-MM-dd HH:mm:ss zzz}");
        sb.AppendLine($"- **本机网络上下文**：{payload.LocalContextSummary}");
        sb.AppendLine($"- **有效样本数**：{payload.SampleCount}");
        sb.AppendLine();

        if (payload.EquivalentCommands.Count > 0)
        {
            sb.AppendLine("## 等效复核命令");
            sb.AppendLine();
            sb.AppendLine("```powershell");
            foreach (var cmd in payload.EquivalentCommands) sb.AppendLine(cmd);
            sb.AppendLine("```");
            sb.AppendLine();
        }

        sb.AppendLine("## 结构化结果");
        sb.AppendLine();
        if (payload.Headers.Count > 0)
        {
            sb.AppendLine("| " + string.Join(" | ", payload.Headers.Select(EscMd)) + " |");
            sb.AppendLine("| " + string.Join(" | ", payload.Headers.Select(_ => "---")) + " |");
            foreach (var row in payload.Rows)
            {
                var cols = payload.Headers.Select(h => row.Cells.TryGetValue(h, out var v) ? EscMd(v) : "—");
                sb.AppendLine("| " + string.Join(" | ", cols) + " |");
            }
            sb.AppendLine();
        }

        if (payload.Conclusions.Count > 0)
        {
            sb.AppendLine("## 诊断结论与核对提示");
            sb.AppendLine();
            foreach (var c in payload.Conclusions) sb.AppendLine($"- {c}");
            sb.AppendLine();
        }

        sb.AppendLine($"> {payload.Disclaimer}");
        return sb.ToString();
    }

    public static string ToJson(DiagnosticReportPayload payload) =>
        JsonSerializer.Serialize(payload, SettingsStore.JsonOptions);

    /// <summary>
    /// RFC 4180 compliant CSV with CRLF line endings and UTF-8 compatible escaping.
    /// </summary>
    public static string ToCsv(DiagnosticReportPayload payload)
    {
        var sb = new StringBuilder();
        sb.Append(string.Join(",", payload.Headers.Select(EscCsv))).Append("\r\n");
        foreach (var row in payload.Rows)
        {
            var cols = payload.Headers.Select(h => row.Cells.TryGetValue(h, out var v) ? EscCsv(v) : "");
            sb.Append(string.Join(",", cols)).Append("\r\n");
        }
        return sb.ToString();
    }

    private static string EscMd(string s) =>
        (s ?? "").Replace("\\", "\\\\").Replace("|", "\\|").Replace("\r", "").Replace("\n", " ");

    private static string EscCsv(string s)
    {
        var text = s ?? "";
        if (text.Contains(',') || text.Contains('"') || text.Contains('\n') || text.Contains('\r'))
            return "\"" + text.Replace("\"", "\"\"") + "\"";
        return text;
    }

    private static string Fmt(double? v) => v is double d ? d.ToString("F2") : "—";
}
