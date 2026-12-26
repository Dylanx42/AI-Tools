using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Services;
using WinNetworkWorkbench.Core.Validation;
using Xunit;

namespace WinNetworkWorkbench.Tests;

public sealed class PreviewTests
{
    private static readonly LocalNetworkContext Context = new(DateTimeOffset.UnixEpoch, DefaultExit.Absent(), [], [], null);

    private static PingHostItem Target(int i) => new(
        $"id{i}", i, $"192.0.2.{i}", $"192.0.2.{i}", null, null, false, false,
        HostMonitorState.Pending, RollingPingStats.Empty, null, null, null, null, null,
        null, null, null, "192.0.2.0/24");

    [Fact]
    public void MtrExportUsesOnlyCurrentSnapshotAndAttributableSamples()
    {
        var hop = new MtrHopRow(1, null, null, null, false, null, 4, 0, null, null, null, null, null, null);
        var target = new MtrHopRow(2, "192.0.2.1", "target.test", "文档示例", true, 2, 4, 4, 0, 2, 2, 2, 2, 0);
        var snapshot = new MtrStateSnapshot(
            false, "已完成", "target.test", target.Address, null, null, null, "预览", 4, 4, false,
            [hop, target], null, new ClashRouteEvidence("private.test", "192.0.2.2", 1, "规则", "", [], "", DateTimeOffset.UnixEpoch),
            false, "内部错误", null, "内部字段", false);
        var report = ReportExporter.BuildMtrPayload(snapshot, Context);
        Assert.Equal(4, report.SampleCount);
        Assert.Equal("*", report.Rows[0].Cells["地址"]);
        Assert.Empty(report.Conclusions);
        var csv = ReportExporter.ToCsv(report);
        Assert.Contains("target.test", csv);
        Assert.Contains(report.GeneratedAt.ToString("O"), csv);
        Assert.DoesNotContain("private.test", ReportExporter.ToJson(report));
        Assert.DoesNotContain("内部字段", ReportExporter.ToMarkdown(report));

        var empty = ReportExporter.BuildMtrPayload(snapshot with { TargetInput = "invalid!", Hops = [] }, Context);
        Assert.Empty(empty.Rows);
        Assert.Equal(0, empty.SampleCount);
        Assert.DoesNotContain("target.test", ReportExporter.ToCsv(empty));
    }

    [Fact]
    public void PingReportUsesDisplayedItemsAndBaselineOnlyWhenSupplied()
    {
        var item = Target(1) with
        {
            State = HostMonitorState.Alive,
            Stats = new RollingPingStats(10, 9, 2, 1, 2, 3, 1, []),
            IntervalSent = 3,
            IntervalReceived = 3
        };
        var cumulative = ReportExporter.BuildPingTopPayload([item], Context, null, 1, null);
        Assert.Equal(10, cumulative.SampleCount);
        Assert.DoesNotContain("区间核对", cumulative.Headers);
        var baseline = ReportExporter.BuildPingTopPayload([item], Context, null, 1, DateTimeOffset.UnixEpoch);
        var cells = Assert.Single(baseline.Rows).Cells;
        Assert.Equal("区间零丢包", cells["区间核对"]);
        Assert.Equal("3", cells["起点后发送"]);
        Assert.Equal(baseline.Headers.Count, cells.Count);
    }

    [Fact]
    public void ConfiguredPeriodDoesNotFillMissingMeasurements()
    {
        var report = ReportExporter.BuildPingTopPayload([Target(1)], Context, null, 1, null);
        var row = Assert.Single(report.Rows);
        Assert.Equal("1", row.Cells["配置周期（秒）"]);
        Assert.Equal("—", row.Cells["最近实测间隔（秒）"]);
        Assert.Equal("—", row.Cells["最近样本时间（UTC）"]);
        Assert.Equal("—", row.Cells["最近完整轮次耗时（秒）"]);
        Assert.Contains("配置周期 1 秒", ReportExporter.ToMarkdown(report));
        Assert.Contains("最近实测间隔（秒）", ReportExporter.ToCsv(report));
        Assert.Equal(report.Headers.Count, row.Cells.Count);
    }

    [Fact]
    public void LoopbackAndMixedImportsKeepDraft()
    {
        const string draft = "192.0.2.2\ninvalid!";
        Assert.Equal(draft, PingPreview.DraftAfterImport(draft, true, 0));
        var mixed = CIDRExpander.ParseTargetList(draft);
        Assert.Single(mixed.Targets);
        Assert.Single(mixed.Rejected);
        Assert.Equal(draft, PingPreview.DraftAfterImport(draft, false, mixed.Rejected.Count));
        Assert.Empty(PingPreview.DraftAfterImport("192.0.2.3", false, 0));
    }

    [Fact]
    public void PageFiveContainsTarget101AndEmptyFilterResetsPage()
    {
        var rows = Enumerable.Range(1, 101).Select(Target).ToArray();
        var last = PingPreview.GetPage(rows, 4);
        Assert.Equal(5, last.Pages);
        Assert.Equal("192.0.2.101", Assert.Single(last.Rows).TargetInput);
        var empty = PingPreview.GetPage([], 4);
        Assert.Empty(empty.Rows);
        Assert.Equal(0, empty.Page);
    }
}
