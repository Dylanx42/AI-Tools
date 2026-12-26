using System.Text;
using System.Text.Json;
using WinNetworkWorkbench.Core.Models;

namespace WinNetworkWorkbench.Core.Services;

public static class ReportExporter
{
    public const string FixedDisclaimer =
        "报告仅反映本次采样。ICMP 无响应不代表主机断电，单跳丢包不代表端到端故障。";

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
        headers.AddRange(["配置周期（秒）", "最近样本时间（UTC）", "最近实测间隔（秒）", "最近完整轮次耗时（秒）",
            "累计本地失败次数", "最近本地失败原因", "累计核对"]);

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
                ["抖动 ms"] = Fmt(item.Stats.StdDevMs),
                ["配置周期（秒）"] = probeIntervalSec.ToString("0.###"),
                ["最近样本时间（UTC）"] = item.Stats.Samples.LastOrDefault()?.TimestampUtc.ToUniversalTime().ToString("O") ?? "—",
                ["最近实测间隔（秒）"] = item.LastSampleInterval?.TotalSeconds.ToString("F3") ?? "—",
                ["最近完整轮次耗时（秒）"] = item.LastCompletedRoundDuration?.TotalSeconds.ToString("F3") ?? "—",
                ["累计本地失败次数"] = item.LocalFailures.ToString(),
                ["最近本地失败原因"] = item.LastLocalFailure ?? "—",
                ["累计核对"] = PingHandoverBuilder.IsClean(item, false)
                    ? "零丢包"
                    : PingHandoverBuilder.ReviewReason(item, false)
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

        return new DiagnosticReportPayload(
            GeneratedAt: DateTimeOffset.Now,
            Module: "批量 Ping (PingTop)",
            LocalContextSummary: context.DiagnosticRouteScope(selectedInterface),
            SampleCount: totalSent,
            Headers: headers,
            Rows: rows,
            Conclusions:
            [
                displayedItems.Count > 0 && displayedItems.All(item => item.State == HostMonitorState.Paused)
                    ? $"当前导出的 {displayedItems.Count} 台目标均已暂停。保留历史统计，暂不判断当前连通性。"
                    : $"当前导出包含 {displayedItems.Count} 台目标：连通 {online} 台，{(hasBaseline ? "区间零丢包" : "零丢包")} {clean} 台，异常 {abnormal} 台。",
                $"配置周期 {probeIntervalSec} 秒。实测间隔取同一目标最近两次计入统计的发送时间差。整轮耗时包含解析、排队和探测，不含轮间等待。",
                hasBaseline ? $"核对起点时间：{baselineDate:yyyy-MM-dd HH:mm:ss}。" : "未标记核对起点，按累计样本统计。"
            ],
            Disclaimer: FixedDisclaimer);
    }

    public static DiagnosticReportPayload BuildMtrPayload(MtrStateSnapshot snap, LocalNetworkContext context)
    {
        var generated = DateTimeOffset.Now;
        var headers = new List<string> { "追踪目标", "导出时间", "跳数", "采样来源", "地址", "主机名", "地址类型", "丢包率", "发送", "发现 ms", "最近 ms", "平均 ms", "最小 ms", "最大 ms", "抖动 ms", "诊断结论" };
        var rows = new List<DiagnosticReportRow>(snap.Hops.Count);
        var diagnosis = snap.IndependentEndpointFallback
            ? MtrDiagnostics.Analyze(snap.Hops, true) : snap.Diagnosis;
        string? conclusion = diagnosis is null ? null : $"{diagnosis.Title}：{diagnosis.Summary}";
        int attributedSent = 0;

        foreach (var h in snap.Hops)
        {
            bool independent = snap.IndependentEndpointFallback && h.IsTarget;
            if (h.LossPercent is not null) attributedSent += h.Sent;
            rows.Add(new DiagnosticReportRow(new Dictionary<string, string>
            {
                ["追踪目标"] = snap.TargetInput,
                ["导出时间"] = generated.ToString("O"),
                ["跳数"] = independent ? "独立补采（实际跳数未知）" : h.IsTarget ? $"{h.Hop} (目标)" : h.Hop.ToString(),
                ["采样来源"] = independent ? "目标独立补采" : h.Address is null ? "逐跳发现（未响应）" : "逐跳发现后按地址采样",
                ["地址"] = h.Address ?? "*",
                ["主机名"] = h.Hostname ?? "—",
                ["地址类型"] = h.ScopeLabel ?? "—",
                ["丢包率"] = h.LossPercent is double l ? $"{l:F1}%" : "—",
                ["发送"] = h.Sent > 0 ? h.Sent.ToString() : "—",
                ["发现 ms"] = independent ? "—" : Fmt(h.DiscoveryMs),
                ["最近 ms"] = Fmt(h.LastMs),
                ["平均 ms"] = Fmt(h.AvgMs),
                ["最小 ms"] = Fmt(h.BestMs),
                ["最大 ms"] = Fmt(h.WorstMs),
                ["抖动 ms"] = Fmt(h.StdDevMs),
                ["诊断结论"] = h.IsTarget ? conclusion ?? "—" : "—"
            }));
        }

        var conclusions = new List<string>();
        if (conclusion is not null) conclusions.Add(conclusion);
        return new DiagnosticReportPayload(
            GeneratedAt: generated,
            Module: "路径追踪 (MTR)",
            LocalContextSummary: context.DiagnosticRouteScope(snap.SelectedInterface),
            SampleCount: attributedSent,
            Headers: headers,
            Rows: rows,
            Conclusions: conclusions,
            Disclaimer: FixedDisclaimer);
    }

    public static string ToMarkdown(DiagnosticReportPayload payload)
    {
        var sb = new StringBuilder();
        sb.AppendLine($"# 网络工作台诊断报告 · {EscMd(payload.Module)}");
        sb.AppendLine();
        sb.AppendLine($"- **生成时间**：{payload.GeneratedAt:yyyy-MM-dd HH:mm:ss zzz}");
        sb.AppendLine($"- **本机网络上下文**：{EscMd(payload.LocalContextSummary)}");
        sb.AppendLine($"- **有效样本数**：{payload.SampleCount}");
        sb.AppendLine();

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
            foreach (var c in payload.Conclusions) sb.AppendLine($"- {EscMd(c)}");
            sb.AppendLine();
        }

        sb.AppendLine($"> {EscMd(payload.Disclaimer)}");
        return sb.ToString();
    }

    public static string ToJson(DiagnosticReportPayload payload) =>
        JsonSerializer.Serialize(payload, SettingsStore.JsonOptions);

    /// <summary>按列名输出，保留字段内换行，记录之间使用 CRLF。</summary>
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

    private static string EscMd(string? value)
    {
        var text = (value ?? "").ReplaceLineEndings(" ");
        var result = new StringBuilder(text.Length);
        foreach (char c in text)
        {
            if (c is '\\' or '|' or '[' or ']' or '*' or '_' or '`' or '~')
                result.Append('\\');
            result.Append(c switch
            {
                '&' => "&amp;",
                '<' => "&lt;",
                '>' => "&gt;",
                _ => c.ToString()
            });
        }
        return result.ToString();
    }

    internal static string ProtectSpreadsheetText(string? value)
    {
        var text = value ?? "";
        // 引号只保护字段边界。电子表格还可能跳过空白、控制字符和不可见格式符。
        foreach (char c in text)
        {
            if (c is '=' or '+' or '-' or '@' or '＝' or '＋' or '－' or '＠' or '\t' or '\r' or '\n')
            {
                text = "'" + text;
                break;
            }
            if (!char.IsWhiteSpace(c) && !char.IsControl(c) &&
                char.GetUnicodeCategory(c) != System.Globalization.UnicodeCategory.Format)
                break;
        }
        return text;
    }

    private static string EscCsv(string? value)
    {
        var text = ProtectSpreadsheetText(value);
        if (text.Contains(',') || text.Contains('"') || text.Contains('\n') || text.Contains('\r'))
            return "\"" + text.Replace("\"", "\"\"") + "\"";
        return text;
    }

    private static string Fmt(double? v) => v is double d ? d.ToString("F2") : "—";
}
