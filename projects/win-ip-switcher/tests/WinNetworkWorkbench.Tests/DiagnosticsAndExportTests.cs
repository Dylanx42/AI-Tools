using System.Text.Json;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Services;
using Xunit;

namespace WinNetworkWorkbench.Tests;

public sealed class DiagnosticsAndExportTests
{
    [Fact]
    public void RollingStatsWelfordPrecisionAndCapacity()
    {
        var acc = new RollingStatsAccumulator(capacity: 10);
        var now = DateTimeOffset.UnixEpoch;
        double[] values = [10, 20, 30, 40];
        foreach (var v in values) acc.Record(v, now);
        acc.Record(null, now);

        var snap = acc.Snapshot();
        Assert.Equal(5, snap.Sent);
        Assert.Equal(4, snap.Received);
        Assert.Equal(20.0, snap.LossPercent, 2);
        Assert.Equal(25.0, snap.AvgMs!.Value, 2);
        Assert.Equal(10.0, snap.MinMs!.Value, 2);
        Assert.Equal(40.0, snap.MaxMs!.Value, 2);
        Assert.Equal(Math.Sqrt(125.0), snap.StdDevMs!.Value, 2);
        for (int i = 0; i < 10; i++) acc.Record(i, now);
        var full = acc.Snapshot();
        Assert.Equal(15, full.Sent);
        Assert.Equal(10, full.Samples.Count);
        Assert.Equal(6, full.Samples[0].Seq);
    }

    [Fact]
    public void PingChecklistMatcherHandlesExcelTabsCsvQuotesAndQuoteErrors()
    {
        var items = new List<PingHostItem>
        {
            new("id1", 1, "10.0.0.1", "10.0.0.1", null, null, false, false, HostMonitorState.Alive, RollingPingStats.Empty, null, null, null, null, null, null, null, null, "10.0.0.0/24"),
            new("id2", 2, "web.lab", "10.0.0.2", null, null, false, false, HostMonitorState.Alive, RollingPingStats.Empty, null, null, null, null, null, null, null, null, "10.0.0.0/24")
        };

        var res = PingChecklistMatcher.Match("\"10.0.0.1\",10.0.0.2\t10.0.0.3\n10.0.0.1,bad@host", items);
        Assert.Equal(0, res.QuoteErrorCount);
        Assert.Equal(1, res.QuotedCount);
        Assert.Equal(3, res.ValidEntries);
        Assert.Equal(2, res.MatchedCount);
        Assert.Equal(1, res.UnmatchedCount);
        Assert.Equal(["10.0.0.3"], res.UnmatchedTargets);
        Assert.Equal(1, res.DuplicateCount);
        Assert.Equal(1, res.InvalidCount);

        var broken = PingChecklistMatcher.Match("\"10.0.0.1", items);
        Assert.True(broken.QuoteErrorCount > 0);
    }

    [Fact]
    public void PingTargetGroupStorageRoundTrip()
    {
        using var folder = new TestSettingsDirectory();
        var storage = new PingTopTargetGroupStorage(folder.Root);
        var groups = new List<PingTopTargetGroup>
        {
            new(Guid.NewGuid().ToString(), "核心链路", ["10.0.0.1", "10.0.0.2"])
        };
        storage.Save(groups);
        var loaded = storage.Load();
        Assert.Single(loaded);
        Assert.Equal("核心链路", loaded[0].Name);
        Assert.Equal(["10.0.0.1", "10.0.0.2"], loaded[0].Targets);
    }

    [Fact]
    public void SharedStorageRejectsStaleVersionsAndPreservesWinningBytes()
    {
        using var folder = new TestSettingsDirectory();
        var storage = new PingTopTargetGroupStorage(folder.Root);
        var path = Path.Combine(folder.Root, "ping-top-target-groups-v1.json");
        storage.Save([new("id", "初始", ["192.0.2.1"])]);
        storage.Save([new("id", " A ", ["192.0.2.1"])]);
        var left = Assert.Single(storage.Load(out var first));
        var right = Assert.Single(storage.Load(out var second));
        Assert.Equal("A", left.Name);
        Assert.Equal(first, second);
        var next = storage.Save([left with { Name = " B " }], first);
        var winner = File.ReadAllBytes(path);
        Assert.Throws<InvalidOperationException>(() => storage.Save([right with { Name = "C" }], second));
        Assert.Equal(winner, File.ReadAllBytes(path));
        Assert.Equal("B", Assert.Single(storage.Load(out _)).Name);
        storage.Save([left with { Name = "D" }], next);

        var old = Assert.Single(storage.Load());
        var stale = Assert.Single(storage.Load());
        storage.Save([old with { Name = "E" }]);
        winner = File.ReadAllBytes(path);
        Assert.Throws<InvalidOperationException>(() => storage.Save([stale with { Name = "F" }]));
        Assert.Equal(winner, File.ReadAllBytes(path));
        Assert.Empty(Directory.GetFiles(folder.Root, "*.tmp"));
        Assert.Equal("E", Assert.Single(storage.Load()).Name);
        storage.Save([old with { Name = "G" }]);
        storage.Save([old with { Name = "H" }]);
        Assert.Equal("H", Assert.Single(storage.Load()).Name);
        var other = new PingTopTargetGroupStorage(folder.Root);
        var outside = Assert.Single(other.Load());
        other.Save([outside with { Name = "I" }]);
        var changed = File.ReadAllBytes(path);
        Assert.Equal("I", Assert.Single(storage.Load()).Name);
        Assert.Throws<InvalidOperationException>(() => storage.Save([old with { Name = "J" }]));
        Assert.Equal(changed, File.ReadAllBytes(path));
    }

    [Fact]
    public void MtrDiagnosticsAttributionCases()
    {
        // 中间跳限速，目标正常
        var rateLimited = new List<MtrHopRow>
        {
            new(1, "192.168.1.1", null, "私网 RFC1918", false, 1, 10, 10, 0, 1, 1, 1, 2, 0.2),
            new(2, "100.64.0.1", null, "共享地址 CGNAT", false, 5, 10, 6, 40.0, 5, 5, 4, 6, 0.5),
            new(3, "192.0.2.5", null, "文档示例", true, 12, 10, 10, 0.0, 12, 12, 11, 13, 0.4)
        };
        var d1 = MtrDiagnostics.Analyze(rateLimited, false);
        Assert.Equal(MtrDiagnosisSeverity.RateLimitedIntermediate, d1.Severity);
        Assert.Equal(2, d1.SuspectHop);

        // 第 2 跳起持续丢包
        var degraded = new List<MtrHopRow>
        {
            new(1, "192.168.1.1", null, "私网 RFC1918", false, 1, 10, 10, 0, 1, 1, 1, 2, 0.2),
            new(2, "10.1.1.1", null, "私网 RFC1918", false, 5, 10, 8, 20.0, 5, 5, 4, 6, 0.5),
            new(3, "192.0.2.8", null, "文档示例", true, 12, 10, 8, 20.0, 12, 12, 11, 13, 0.4)
        };
        var d2 = MtrDiagnostics.Analyze(degraded, false);
        Assert.Equal(MtrDiagnosisSeverity.PathDegraded, d2.Severity);
        Assert.Equal(2, d2.SuspectHop);

        // 目标无应答
        var unreach = new List<MtrHopRow>
        {
            new(1, "192.168.1.1", null, "私网 RFC1918", false, 1, 10, 10, 0, 1, 1, 1, 2, 0.2),
            new(2, "192.0.2.4", null, "文档示例", true, 10, 10, 0, 100.0, null, null, null, null, null)
        };
        var d3 = MtrDiagnostics.Analyze(unreach, false);
        Assert.Equal(MtrDiagnosisSeverity.TargetUnreachable, d3.Severity);
    }

    [Fact]
    public void ReportExporterMarkdownJsonAndRfc4180Csv()
    {
        var payload = new DiagnosticReportPayload(
            GeneratedAt: DateTimeOffset.UtcNow,
            Module: "测试模块",
            LocalContextSummary: "系统自动选路",
            SampleCount: 10,
            Headers: ["对象", "备注"],
            Rows: [new DiagnosticReportRow(new Dictionary<string, string> { ["对象"] = "10.0.0.1", ["备注"] = "含逗号, \"引号\" 和|竖线" })],
            Conclusions: ["正常"],
            Disclaimer: ReportExporter.FixedDisclaimer);

        var md = ReportExporter.ToMarkdown(payload);
        Assert.Contains("和\\|竖线", md);
        Assert.Contains(ReportExporter.FixedDisclaimer, md);

        var json = ReportExporter.ToJson(payload);
        var roundTrip = JsonSerializer.Deserialize<DiagnosticReportPayload>(json, SettingsStore.JsonOptions);
        Assert.NotNull(roundTrip);
        Assert.Equal("测试模块", roundTrip!.Module);

        var csv = ReportExporter.ToCsv(payload);
        Assert.Contains("\r\n", csv);
        Assert.Contains("\"含逗号, \"\"引号\"\" 和|竖线\"", csv);
    }
}
