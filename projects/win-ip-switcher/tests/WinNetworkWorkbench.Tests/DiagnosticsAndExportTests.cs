using System.Net;
using System.Net.Sockets;
using System.Text.Json;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Native;
using WinNetworkWorkbench.Core.Services;
using Xunit;

namespace WinNetworkWorkbench.Tests;

public sealed class DiagnosticsAndExportTests : IDisposable
{
    private readonly string _tempDir;

    public DiagnosticsAndExportTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), "WinNetWBDiag-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try { if (Directory.Exists(_tempDir)) Directory.Delete(_tempDir, recursive: true); } catch { }
    }

    [Fact]
    public async Task UnprivilegedIcmpLoopbackSelfTestPasses()
    {
        var (ok, minRtt, err) = await IcmpProberSession.LoopbackSelfTestAsync();
        Assert.True(ok, $"Loopback ICMP failed: {err}");
        Assert.True(minRtt > 0);
    }

    [Fact]
    public void RollingStatsWelfordPrecisionAndCapacity()
    {
        var acc = new RollingStatsAccumulator(capacity: 10);
        var now = DateTimeOffset.UtcNow;
        double[] values = [10, 20, 30, 40];
        foreach (var v in values) acc.Record(v, now);
        acc.Record(null, now); // 1 timeout

        var snap = acc.Snapshot();
        Assert.Equal(5, snap.Sent);
        Assert.Equal(4, snap.Received);
        Assert.Equal(20.0, snap.LossPercent, 2);
        Assert.Equal(25.0, snap.AvgMs!.Value, 2);
        Assert.Equal(10.0, snap.MinMs!.Value, 2);
        Assert.Equal(40.0, snap.MaxMs!.Value, 2);
        Assert.Equal(Math.Sqrt(125.0), snap.StdDevMs!.Value, 2);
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
        var storage = new PingTopTargetGroupStorage(_tempDir);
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
    public void MtrDiagnosticsAttributionCases()
    {
        // Case 1: Intermediate hop rate-limited, destination healthy
        var rateLimited = new List<MtrHopRow>
        {
            new(1, "192.168.1.1", null, "私网 RFC1918", false, 1, 10, 10, 0, 1, 1, 1, 2, 0.2),
            new(2, "100.64.0.1", null, "共享地址 CGNAT", false, 5, 10, 6, 40.0, 5, 5, 4, 6, 0.5),
            new(3, "223.5.5.5", null, "公网", true, 12, 10, 10, 0.0, 12, 12, 11, 13, 0.4)
        };
        var d1 = MtrDiagnostics.Analyze(rateLimited, false);
        Assert.Equal(MtrDiagnosisSeverity.RateLimitedIntermediate, d1.Severity);
        Assert.Equal(2, d1.SuspectHop);

        // Case 2: Path degraded from hop 2 through target
        var degraded = new List<MtrHopRow>
        {
            new(1, "192.168.1.1", null, "私网 RFC1918", false, 1, 10, 10, 0, 1, 1, 1, 2, 0.2),
            new(2, "10.1.1.1", null, "私网 RFC1918", false, 5, 10, 8, 20.0, 5, 5, 4, 6, 0.5),
            new(3, "8.8.8.8", null, "公网", true, 12, 10, 8, 20.0, 12, 12, 11, 13, 0.4)
        };
        var d2 = MtrDiagnostics.Analyze(degraded, false);
        Assert.Equal(MtrDiagnosisSeverity.PathDegraded, d2.Severity);
        Assert.Equal(2, d2.SuspectHop);

        // Case 3: Target unreachable
        var unreach = new List<MtrHopRow>
        {
            new(1, "192.168.1.1", null, "私网 RFC1918", false, 1, 10, 10, 0, 1, 1, 1, 2, 0.2),
            new(2, "8.8.4.4", null, "公网", true, 10, 10, 0, 100.0, null, null, null, null, null)
        };
        var d3 = MtrDiagnostics.Analyze(unreach, false);
        Assert.Equal(MtrDiagnosisSeverity.TargetUnreachable, d3.Severity);
    }

    [Fact]
    public void ClashConnectionCorrelationMatchesStrictTupleAndFailsClosedOnAmbiguity()
    {
        var json = """
        {
          "connections": [
            {
              "metadata": { "network": "tcp", "sourceIP": "127.0.0.1", "sourcePort": "54321", "destinationPort": "443", "host": "github.com" },
              "rule": "DomainSuffix",
              "rulePayload": "github.com",
              "chains": ["JP-Node-01", "ProxyGroup", "AutoSelect"]
            }
          ]
        }
        """;
        var ev = ClashRouteChecker.CorrelateConnections("github.com", "127.0.0.1", 54321, json, @"\\.\pipe\verge-mihomo");
        Assert.Equal("DomainSuffix", ev.Rule);
        Assert.Equal(["AutoSelect", "ProxyGroup", "JP-Node-01"], ev.Chains);

        // Ambiguous duplicate connection must fail closed
        var dupJson = """
        {
          "connections": [
            { "metadata": { "network": "tcp", "sourceIP": "127.0.0.1", "sourcePort": "54321", "destinationPort": "443", "host": "github.com" }, "rule": "A", "chains": ["X"] },
            { "metadata": { "network": "tcp", "sourceIP": "127.0.0.1", "sourcePort": "54321", "destinationPort": "443", "host": "github.com" }, "rule": "B", "chains": ["Y"] }
          ]
        }
        """;
        Assert.Throws<InvalidOperationException>(() =>
            ClashRouteChecker.CorrelateConnections("github.com", "127.0.0.1", 54321, dupJson, @"\\.\pipe\verge-mihomo"));
    }

    [Fact]
    public void NmapXmlParserFiltersHosthintAndBlocksXxe()
    {
        var xml = """
        <?xml version="1.0"?>
        <nmaprun>
          <hosthint><status state="up"/><address addr="10.0.0.99" addrtype="ipv4"/></hosthint>
          <host>
            <status state="up" reason="syn-ack"/>
            <address addr="10.0.0.1" addrtype="ipv4"/>
            <hostnames><hostname name="core.lab"/></hostnames>
            <ports>
              <port protocol="tcp" portid="22"><state state="open" reason="syn-ack"/><service name="ssh" product="OpenSSH" version="9.6"/></port>
              <port protocol="tcp" portid="443"><state state="closed" reason="conn-refused"/><service name="https"/></port>
            </ports>
          </host>
        </nmaprun>
        """;
        var hosts = NmapXmlParser.Parse(xml);
        Assert.Single(hosts);
        Assert.Equal("10.0.0.1", hosts[0].Address);
        Assert.Equal(2, hosts[0].Ports.Count);
        Assert.Equal(PortStateKind.Open, hosts[0].Ports[0].State);
        Assert.Equal("OpenSSH 9.6", hosts[0].Ports[0].Version);

        // XXE DTD must be prohibited
        var xxe = "<!DOCTYPE foo [<!ENTITY xxe SYSTEM \"file:///c:/windows/win.ini\">]><nmaprun>&xxe;</nmaprun>";
        Assert.ThrowsAny<Exception>(() => NmapXmlParser.Parse(xxe));
    }

    [Fact]
    public void NmapSafetyAssessmentGuardsLargeScans()
    {
        var reject21 = NmapSafetyAssessment.Evaluate("10.0.0.0/21", NmapPresets.OpsCommon, "22,443", false, null);
        Assert.False(reject21.Allowed);

        var confirm23 = NmapSafetyAssessment.Evaluate("10.0.0.0/23", NmapPresets.OpsCommon, "22,443", false, null);
        Assert.True(confirm23.Allowed);
        Assert.True(confirm23.RequiresConfirmation);

        var okSingle = NmapSafetyAssessment.Evaluate("10.0.0.1", NmapPresets.OpsCommon, "22,443,10050", false, null);
        Assert.True(okSingle.Allowed);
        Assert.False(okSingle.RequiresConfirmation);
    }

    [Fact]
    public async Task TcpConnectFallbackDetectsOpenAndClosedLoopbackPorts()
    {
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        int openPort = ((IPEndPoint)listener.LocalEndpoint).Port;

        // Pick an ephemeral port and immediately release it for closed check
        int closedPort;
        using (var tmp = new TcpListener(IPAddress.Loopback, 0))
        {
            tmp.Start();
            closedPort = ((IPEndPoint)tmp.LocalEndpoint).Port;
            tmp.Stop();
        }

        var entries = await TcpConnectFallbackProber.ScanHostAsync("127.0.0.1", [openPort, closedPort], timeout: TimeSpan.FromSeconds(3));
        var openRes = entries.Single(e => e.Port == openPort);
        var closedRes = entries.Single(e => e.Port == closedPort);

        Assert.Equal(PortStateKind.Open, openRes.State);
        Assert.Equal("syn-ack", openRes.Reason);
        Assert.Equal(PortStateKind.Closed, closedRes.State);
    }

    [Fact]
    public void ReportExporterMarkdownJsonAndRfc4180Csv()
    {
        var payload = new DiagnosticReportPayload(
            GeneratedAt: DateTimeOffset.UtcNow,
            Module: "测试模块",
            LocalContextSummary: "系统自动选路",
            SampleCount: 10,
            EquivalentCommands: ["ping -n 4 10.0.0.1"],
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

    [Fact]
    public async Task SafeProcessRunnerCancelsCleanlyAndReclaimsChild()
    {
        var pingExe = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "PING.EXE");
        using var cts = new CancellationTokenSource(TimeSpan.FromMilliseconds(200));
        var res = await SafeProcessRunner.RunAsync(pingExe, ["127.0.0.1", "-n", "20"], TimeSpan.FromSeconds(10), cts.Token);
        Assert.Equal(ProcessOutcome.Cancelled, res.Outcome);
        Assert.Equal(0, ProcessRegistry.Shared.ActiveCount);
    }
}
