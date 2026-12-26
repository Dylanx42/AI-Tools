using System.Diagnostics;
using System.Text;
using System.Text.Json;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Native;
using WinNetworkWorkbench.Core.Services;
using Xunit;

namespace WinNetworkWorkbench.Tests;

public sealed class EngineRedTests
{
    private const string Ip = "192.0.2.1";
    private const string GroupFile = "ping-top-target-groups-v1.json";
    private static readonly TimeSpan Limit = TimeSpan.FromSeconds(10);
    private static readonly LocalNetworkContext Context = new(DateTimeOffset.UnixEpoch, DefaultExit.Absent(), [], [], null);

    private sealed class Inventory : IAdapterInventory
    {
        public IReadOnlyList<AdapterService> EnumerateAdapters() => [];
        public IReadOnlyList<TunnelInterfaceInfo> EnumerateTunnels() => [];
        public IReadOnlyList<KernelRouteEntry> ReadKernelRoutes() => [];
        public DefaultExit ReadDefaultExit() => DefaultExit.Absent();
        public InterfaceRuntime ObserveRuntime(AdapterService service, bool expiredWindow) => throw new NotSupportedException();
        public LocalNetworkContext CaptureContext(string? selectedInterface = null) => Context;
        public string? EstimateOutboundInterface(string targetIPv4) => null;
    }

    [Theory]
    [InlineData("")]
    [InlineData("  ")]
    [InlineData("relative")]
    public void UnavailableStorageDoesNotUseCurrentDirectory(string directory)
    {
        using var engine = new PingTopEngine(new Inventory(), directory);
        var snapshot = engine.GetSnapshot();
        Assert.Contains("读取目标组失败", snapshot.StatusMessage);
        Assert.Throws<InvalidOperationException>(() => engine.SaveGroup("sample", ["192.0.2.10"]));
    }

    private sealed class Session(Func<string, byte, CancellationToken, Task<IcmpProbeOutcome>> probe) : IIcmpSession
    {
        public Task<IcmpProbeOutcome> ProbeAsync(string ip, TimeSpan timeout, byte ttl, CancellationToken ct) =>
            probe(ip, ttl, ct);
        public void Dispose() { }
    }

    private static ProbeServices Simulate(IIcmpSession session) => new(
        (target, _) => Task.FromResult<(string?, string?)>((target, null)),
        (_, _) => throw new InvalidOperationException("测试不应请求反向解析。"),
        _ => session);

    private static TaskCompletionSource<T> Signal<T>() => new(TaskCreationOptions.RunContinuationsAsynchronously);
    private static IcmpProbeOutcome Reply(string ip, double ms = 1) =>
        new(true, ms, ip, IcmpReplyStatus.Success, null, Stopwatch.GetTimestamp());

    [Theory]
    [InlineData("")]
    [InlineData("null")]
    [InlineData("[")]
    [InlineData("[null]")]
    [InlineData("""[{"id":"a","name":"甲","name":"乙","targets":["192.0.2.1"]}]""")]
    [InlineData("""[{"id":"a","name":"甲","targets":[null]}]""")]
    [InlineData("""[{"id":"a","name":"甲","targets":["192.0.2.1"]},{"id":"a","name":"乙","targets":["192.0.2.2"]}]""")]
    public void InvalidGroupsNeverBecomeAnEmptyWritableStore(string original)
    {
        using var dir = new TestSettingsDirectory();
        var path = Path.Combine(dir.Root, GroupFile);
        File.WriteAllText(path, original, Encoding.UTF8);
        var before = File.ReadAllBytes(path);
        using var ping = new PingTopEngine(new Inventory(), dir.Root);
        Assert.Contains("读取目标组失败", ping.GetSnapshot().StatusMessage);
        Assert.Throws<InvalidOperationException>(() => ping.SaveGroup("新组", [Ip]));
        Assert.Throws<InvalidOperationException>(() => ping.DeleteGroup("a"));
        Assert.Empty(ping.GetSnapshot().Groups);
        Assert.Equal(before, File.ReadAllBytes(path));
        Assert.Single(Directory.GetFiles(dir.Root));
    }

    [Fact]
    public void LegacyGroupWhitespaceIsNormalizedWithoutRewritingOnRead()
    {
        using var dir = new TestSettingsDirectory();
        var path = Path.Combine(dir.Root, GroupFile);
        File.WriteAllText(path, """[{"id":"id","name":" A ","targets":["192.0.2.1"]}]""");
        var original = File.ReadAllBytes(path);
        using var ping = new PingTopEngine(new Inventory(), dir.Root);
        Assert.True(ping.TryLoadGroupByName(" a "));
        Assert.Equal(Ip, Assert.Single(ping.GetSnapshot().Items).TargetInput);
        Assert.Equal("A", Assert.Single(ping.GetSnapshot().Groups).Name);
        Assert.Throws<InvalidOperationException>(() => ping.SaveGroup("a", [Ip]));
        Assert.Equal(original, File.ReadAllBytes(path));
    }

    [Fact]
    public void FailedReadStaysBlockedAfterSharingViolationEnds()
    {
        using var dir = new TestSettingsDirectory();
        var path = Path.Combine(dir.Root, GroupFile);
        File.WriteAllText(path, "[]", Encoding.UTF8);
        var original = File.ReadAllBytes(path);
        using var held = File.Open(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None);
        using var ping = new PingTopEngine(new Inventory(), dir.Root);
        held.Dispose();
        Assert.Contains("读取目标组失败", ping.GetSnapshot().StatusMessage);
        Assert.Throws<InvalidOperationException>(() => ping.SaveGroup("甲", [Ip]));
        Assert.Equal(original, File.ReadAllBytes(path));
        using var reloaded = new PingTopEngine(new Inventory(), dir.Root);
        reloaded.SaveGroup("乙", [Ip]);
        Assert.Equal("乙", Assert.Single(new PingTopTargetGroupStorage(dir.Root).Load()).Name);
    }

    [Fact]
    public void StaleCreationAndSameLengthEditCannotClobberOtherInstance()
    {
        using var dir = new TestSettingsDirectory();
        var path = Path.Combine(dir.Root, GroupFile);
        using var first = new PingTopEngine(new Inventory(), dir.Root);
        using var stale = new PingTopEngine(new Inventory(), dir.Root);
        var group = first.SaveGroup("A", [Ip]);
        var before = File.ReadAllBytes(path);
        Assert.Throws<InvalidOperationException>(() => stale.SaveGroup("新组", [Ip]));
        Assert.Empty(stale.GetSnapshot().Groups);
        Assert.Equal(before, File.ReadAllBytes(path));

        using var second = new PingTopEngine(new Inventory(), dir.Root);
        first.RenameGroup(group.Id, "B");
        var changed = File.ReadAllBytes(path);
        Assert.Equal(before.Length, changed.Length);
        Assert.Throws<InvalidOperationException>(() => second.RenameGroup(group.Id, "C"));
        Assert.Throws<InvalidOperationException>(() => second.DeleteGroup(group.Id));
        Assert.Throws<InvalidOperationException>(() => second.SaveGroup("另一个组", [Ip]));
        Assert.Equal("A", Assert.Single(second.GetSnapshot().Groups).Name);
        Assert.Equal("B", Assert.Single(new PingTopTargetGroupStorage(dir.Root).Load()).Name);
        Assert.Equal(changed, File.ReadAllBytes(path));
        Assert.Empty(Directory.GetFiles(dir.Root, "*.tmp"));
    }

    [Fact]
    public void WriteLockFailureLeavesAllThreeMutationsUnpublished()
    {
        using var dir = new TestSettingsDirectory();
        var path = Path.Combine(dir.Root, GroupFile);
        using var ping = new PingTopEngine(new Inventory(), dir.Root);
        var original = ping.SaveGroup("原组", [Ip]);
        var bytes = File.ReadAllBytes(path);
        int changes = 0;
        ping.StateChanged += _ => changes++;
        using (File.Open(path + ".lock", FileMode.Open, FileAccess.ReadWrite, FileShare.None))
        {
            Assert.ThrowsAny<IOException>(() => ping.SaveGroup("新增", [Ip]));
            Assert.ThrowsAny<IOException>(() => ping.RenameGroup(original.Id, "改名"));
            Assert.ThrowsAny<IOException>(() => ping.DeleteGroup(original.Id));
        }
        Assert.Equal(0, changes);
        Assert.Equal(original, Assert.Single(ping.GetSnapshot().Groups));
        Assert.Equal(bytes, File.ReadAllBytes(path));
        Assert.Empty(Directory.GetFiles(dir.Root, "*.tmp"));
        ping.DeleteGroup(original.Id);
        Assert.Empty(new PingTopTargetGroupStorage(dir.Root).Load());
    }

    [Fact]
    public void WindowsDeniedReplaceCleansOnlyItsOwnTemporaryFile()
    {
        if (!OperatingSystem.IsWindows()) return;
        using var dir = new TestSettingsDirectory();
        var path = Path.Combine(dir.Root, GroupFile);
        using var ping = new PingTopEngine(new Inventory(), dir.Root);
        var group = ping.SaveGroup("甲", [Ip]);
        var original = File.ReadAllBytes(path);
        // 允许版本复读，但禁止替换文件。
        using (File.Open(path, FileMode.Open, FileAccess.Read, FileShare.Read))
        {
            var error = Record.Exception(() => ping.RenameGroup(group.Id, "乙"));
            Assert.True(error is IOException or UnauthorizedAccessException);
        }
        Assert.Equal(original, File.ReadAllBytes(path));
        Assert.Equal(group, Assert.Single(ping.GetSnapshot().Groups));
        Assert.Empty(Directory.GetFiles(dir.Root, "*.tmp"));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task RevokedRequestsDoNotSendAfterQueueOpensOrReviveOnResume(bool global)
    {
        var queued = Signal<bool>();
        var release = Signal<bool>();
        var resumed = Signal<PingTopSnapshot>();
        int calls = 0, oldSends = 0;
        var tokens = new Dictionary<string, CancellationToken>();
        var session = new Session(async (ip, _, ct) =>
        {
            if (Interlocked.Increment(ref calls) > 64) return Reply(ip);
            // 同一批由引擎依次入队，模拟限速闸门，放行时才检查令牌。
            tokens.Add(ip, ct);
            if (tokens.Count == 64) queued.TrySetResult(true);
            await release.Task;
            ct.ThrowIfCancellationRequested();
            Interlocked.Increment(ref oldSends);
            return Reply(ip, 77);
        });
        using var ping = new PingTopEngine(new Inventory(), Simulate(session));
        ping.UpdateSettings(probeIntervalSeconds: 0.5);
        Assert.Equal(64, ping.AddTargetsFromText(string.Join("\n", Enumerable.Range(1, 64).Select(i => $"192.0.2.{i}"))).Added);
        var targets = ping.GetSnapshot().Items;
        ping.StateChanged += s =>
        {
            if (s.Items[0].Stats.LastMs == 1) resumed.TrySetResult(s);
        };
        ping.StartMonitoring();
        try
        {
            await queued.Task.WaitAsync(Limit);
            if (global)
            {
                ping.PauseOrResumeGlobal();
                ping.StartMonitoring();
                Assert.All(tokens.Values, token => Assert.True(token.IsCancellationRequested));
            }
            else
            {
                ping.ToggleHostPaused(targets[0].Id);
                ping.RemoveHost(targets[1].Id);
                ping.ToggleHostPaused(targets[0].Id);
                Assert.True(tokens[targets[0].TargetInput].IsCancellationRequested);
                Assert.True(tokens[targets[1].TargetInput].IsCancellationRequested);
                Assert.False(tokens[targets[2].TargetInput].IsCancellationRequested);
            }
            release.SetResult(true);
            var snapshot = await resumed.Task.WaitAsync(Limit);
            Assert.Equal(global ? 0 : 62, oldSends);
            Assert.Equal(global ? 64 : 63, snapshot.TotalCount);
            Assert.Equal(1, snapshot.Items[0].Stats.Sent);
            Assert.Equal(global ? 1 : 2, snapshot.Items[^1].Stats.Sent);
            if (!global) Assert.DoesNotContain(snapshot.Items, h => h.Id == targets[1].Id);
        }
        finally
        {
            release.TrySetResult(true);
            ping.StopMonitoring();
            await ping.Completion.WaitAsync(Limit);
        }
    }

    [Fact]
    public async Task SlowResolutionCannotHoldBatchOrTurnIntoPacketLoss()
    {
        var dns = Signal<(string?, string?)>();
        var entered = Signal<CancellationToken>();
        int sends = 0;
        var session = new Session((ip, _, _) =>
        {
            Interlocked.Increment(ref sends);
            return Task.FromResult(Reply(ip));
        });
        using var ping = new PingTopEngine(new Inventory(), Simulate(session) with
        {
            Resolve = (_, ct) =>
            {
                entered.TrySetResult(ct);
                return dns.Task;
            }
        });
        ping.AddTargetsFromText($"slow.invalid {Ip}");
        ping.StateChanged += s =>
        {
            if (s.Monitoring && s.Items[0].State == HostMonitorState.ResolveError)
                ping.StopPreservingResults();
        };
        ping.StartMonitoring();
        try
        {
            var token = await entered.Task.WaitAsync(Limit);
            await ping.Completion.WaitAsync(Limit);
            Assert.True(token.IsCancellationRequested);
            dns.SetResult(("192.0.2.2", null));
            var snapshot = ping.GetSnapshot();
            Assert.Equal(1, sends);
            var failed = snapshot.Items[0];
            Assert.Contains("超时", failed.ResolveError);
            Assert.Null(failed.ResolvedIP);
            Assert.Equal(0, failed.LocalFailures);
            Assert.Equal(0, failed.Stats.Sent);
            Assert.Equal(1, snapshot.Items[1].Stats.Received);
            Assert.True(failed.LastCompletedRoundDuration >= TimeSpan.FromSeconds(1));
            Assert.Equal(failed.LastCompletedRoundDuration, snapshot.Items[1].LastCompletedRoundDuration);
        }
        finally { dns.TrySetCanceled(); }
    }

    [Theory]
    [InlineData(Ip)]
    [InlineData("192.0.2.2")]
    [InlineData(null)]
    public async Task RestartResolvesNameBeforeSendingAndDropsOldAddressHistory(string? nextIp)
    {
        var sends = new List<string>();
        var session = new Session((ip, _, _) =>
        {
            sends.Add(ip);
            return Task.FromResult(Reply(ip, sends.Count == 1 ? 77 : 2));
        });
        int resolutions = 0;
        using var ping = new PingTopEngine(new Inventory(), Simulate(session) with
        {
            Resolve = (_, _) => Task.FromResult<(string?, string?)>(++resolutions == 1
                ? (Ip, null) : (nextIp, nextIp is null ? "模拟解析失败" : null))
        });
        ping.AddTargetsFromText("host.invalid");
        ping.MarkBaseline();
        PingHostItem? starting = null;
        ping.StateChanged += s =>
        {
            if (!s.Monitoring) return;
            if (s.PendingCount == 1) starting = s.Items[0];
            else ping.StopPreservingResults();
        };
        ping.StartMonitoring();
        await ping.Completion.WaitAsync(Limit);
        var history = Assert.Single(ping.GetSnapshot().Items);
        Assert.Equal(Ip, history.ResolvedIP);
        Assert.Equal(1, history.IntervalReceived);

        starting = null;
        ping.StartMonitoring();
        await ping.Completion.WaitAsync(Limit);
        Assert.NotNull(starting);
        Assert.Null(starting.ResolvedIP);
        Assert.Empty(starting.Stats.Samples);
        Assert.Null(starting.IntervalSent);
        var item = Assert.Single(ping.GetSnapshot().Items);
        Assert.Equal(2, resolutions);
        Assert.Equal(nextIp, item.ResolvedIP);
        Assert.Null(item.PreviousLatestMs);
        Assert.Null(item.IntervalSent);
        Assert.False(PingHandoverBuilder.IsClean(item, true));
        if (nextIp is null)
        {
            Assert.Equal(Ip, Assert.Single(sends));
            Assert.Equal(HostMonitorState.ResolveError, item.State);
            Assert.Equal(0, item.Stats.Sent);
            Assert.Equal("模拟解析失败", PingHandoverBuilder.ReviewReason(item, true));
        }
        else
        {
            Assert.Equal(new[] { Ip, nextIp }, sends);
            Assert.Equal(2d, Assert.Single(item.Stats.Samples).RttMs);
            Assert.Equal(2d, item.Stats.AvgMs);
        }
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task PreservingStopRestoresDnsErrorWhilePausedOrWaitingForResume(bool resume)
    {
        const string error = "模拟域名解析失败";
        var session = new Session((_, _, _) => throw new InvalidOperationException("解析失败不应发送。"));
        using var ping = new PingTopEngine(new Inventory(), Simulate(session) with
        {
            Resolve = (_, _) => Task.FromResult<(string?, string?)>((null, error))
        });
        ping.AddTargetsFromText("host.invalid");
        PingHostItem? paused = null, waiting = null;
        // 在首次错误的发布回调内完成切换，确保停止前没有下一轮解析。
        ping.StateChanged += s =>
        {
            if (paused is not null || s.Items[0].State != HostMonitorState.ResolveError) return;
            ping.PauseOrResumeGlobal();
            paused = ping.GetSnapshot().Items[0];
            if (resume)
            {
                ping.StartMonitoring();
                waiting = ping.GetSnapshot().Items[0];
            }
            ping.StopPreservingResults();
        };
        ping.StartMonitoring();
        await ping.Completion.WaitAsync(Limit);
        Assert.NotNull(paused);
        Assert.Equal(HostMonitorState.Paused, paused.State);
        var pausedReport = ReportExporter.BuildPingTopPayload([paused], Context, null, 1, null);
        Assert.Contains("已暂停", pausedReport.Conclusions[0]);
        Assert.DoesNotContain("连通 0 台", pausedReport.Conclusions[0]);
        if (resume)
        {
            Assert.NotNull(waiting);
            Assert.Equal(HostMonitorState.Pending, waiting.State);
            Assert.Contains("等待恢复", PingHandoverBuilder.ReviewReason(waiting, false));
        }
        var snapshot = ping.GetSnapshot();
        Assert.False(snapshot.Monitoring);
        Assert.Equal(1, snapshot.AbnormalCount);
        var report = ReportExporter.BuildPingTopPayload(snapshot.Items, Context, null, 1, null);
        var cells = Assert.Single(report.Rows).Cells;
        Assert.Equal("解析失败", cells["状态"]);
        Assert.Equal(error, cells["累计核对"]);
        Assert.Contains(error, PingHandoverBuilder.Build(snapshot.Items, null, "全部", "全部").TsvText);
    }

    [Fact]
    public async Task PreservingStopInFirstBatchDoesNotSendNextBatchOrPublishOldRound()
    {
        int sends = 0;
        var session = new Session((ip, _, _) =>
        {
            Interlocked.Increment(ref sends);
            return Task.FromResult(Reply(ip));
        });
        using var ping = new PingTopEngine(new Inventory(), Simulate(session));
        ping.AddTargetsFromText(string.Join(" ", Enumerable.Range(1, 65).Select(i => $"192.0.2.{i}")));
        ping.MarkBaseline();
        ping.StateChanged += s =>
        {
            if (s.Monitoring && s.OnlineCount == 64) ping.StopPreservingResults();
        };
        var seen = new List<bool>();
        ping.StateChanged += s => { if (s.OnlineCount > 0) seen.Add(s.Monitoring); };
        ping.StartMonitoring();
        await ping.Completion.WaitAsync(Limit);
        var snapshot = ping.GetSnapshot();
        Assert.False(Assert.Single(seen));
        Assert.Equal(64, sends);
        Assert.Equal(64, snapshot.OnlineCount);
        Assert.Equal(1, snapshot.PendingCount);
        Assert.Equal(0, snapshot.Items[^1].IntervalSent);
        Assert.All(snapshot.Items, h => Assert.Null(h.LastCompletedRoundDuration));
        var report = ReportExporter.BuildPingTopPayload(snapshot.Items, Context, null, 1, snapshot.BaselineDate);
        Assert.Equal(64, report.SampleCount);
        Assert.Equal("—", report.Rows[^1].Cells["最近样本时间（UTC）"]);
    }

    [Fact]
    public async Task MeasuredIntervalUsesPerHostSendTicksAcrossBatches()
    {
        var start = DateTimeOffset.UnixEpoch;
        int sends = 0;
        var session = new Session((ip, _, _) =>
        {
            int index = Interlocked.Increment(ref sends) - 1;
            int ms = index / 65 * 10210 + index % 65 * 10;
            return Task.FromResult(Reply(ip) with
            {
                SentUtc = start.AddMilliseconds(ms),
                SentTimestampTicks = 1 + Stopwatch.Frequency * ms / 1000
            });
        });
        using var ping = new PingTopEngine(new Inventory(), Simulate(session));
        ping.AddTargetsFromText(string.Join(" ", Enumerable.Range(1, 65).Select(i => $"192.0.2.{i}")));
        var firstBatch = Signal<PingTopSnapshot>();
        ping.StateChanged += s =>
        {
            if (s.OnlineCount == 64) firstBatch.TrySetResult(s);
            if (s.Monitoring && s.Items[^1].Stats.Sent == 2) ping.StopPreservingResults();
        };
        ping.StartMonitoring();
        await ping.Completion.WaitAsync(Limit);
        var partial = await firstBatch.Task.WaitAsync(Limit);
        Assert.Null(partial.Items[0].LastCompletedRoundDuration);
        Assert.Null(partial.Items[0].LastSampleInterval);
        var snapshot = ping.GetSnapshot();
        Assert.Equal(130, sends);
        Assert.Equal(start.AddMilliseconds(10210), snapshot.Items[0].Stats.Samples[^1].TimestampUtc);
        Assert.Equal(start.AddMilliseconds(10850), snapshot.Items[^1].Stats.Samples[^1].TimestampUtc);
        var report = ReportExporter.BuildPingTopPayload(snapshot.Items, Context, null, snapshot.ProbeIntervalSeconds, null);
        Assert.All(report.Rows, row =>
        {
            Assert.Equal("1", row.Cells["配置周期（秒）"]);
            Assert.Equal(10.21d.ToString("F3"), row.Cells["最近实测间隔（秒）"]);
            Assert.NotEqual("—", row.Cells["最近完整轮次耗时（秒）"]);
        });
        Assert.Equal(start.AddMilliseconds(10210).ToString("O"), report.Rows[0].Cells["最近样本时间（UTC）"]);
        Assert.DoesNotContain("采样间隔 1 秒", ReportExporter.ToMarkdown(report));
        ping.AddTargetsFromText("192.0.2.66");
        Assert.Null(ping.GetSnapshot().Items[^1].LastCompletedRoundDuration);
        ping.ClearStats();
        Assert.All(ping.GetSnapshot().Items, item =>
        {
            Assert.Null(item.LastCompletedRoundDuration);
            Assert.Null(item.LastSampleInterval);
        });
    }

    [Fact]
    public async Task PauseDuringSynchronousSendDropsReplyAndPreventsResourceRetry()
    {
        var entered = Signal<bool>();
        var next = Signal<(PingTopSnapshot Snapshot, int Sends)>();
        using var release = new ManualResetEventSlim();
        int sends = 0;
        var session = new IcmpProberSession(null, 100, (ip, _, _, _) =>
        {
            if (Interlocked.Increment(ref sends) == 1)
            {
                entered.TrySetResult(true);
                release.Wait();
                return new(false, IcmpReplyStatus.NoResources, null, 0, null, 0);
            }
            return new(true, IcmpReplyStatus.Success, ip, 1, 128, 0);
        });
        using var ping = new PingTopEngine(new Inventory(), Simulate(session));
        ping.AddTargetsFromText(Ip);
        ping.UpdateSettings(probeIntervalSeconds: 0.5);
        ping.StateChanged += s => { if (s.OnlineCount == 1) next.TrySetResult((s, sends)); };
        ping.StartMonitoring();
        try
        {
            await entered.Task.WaitAsync(Limit);
            ping.PauseOrResumeGlobal();
            ping.PauseOrResumeGlobal();
            release.Set();
            var result = await next.Task.WaitAsync(Limit);
            Assert.Equal(1, Assert.Single(result.Snapshot.Items).Stats.Sent);
            Assert.Equal(2, result.Sends);
        }
        finally
        {
            release.Set();
            ping.StopMonitoring();
            await ping.Completion.WaitAsync(Limit);
        }
    }

    [Fact]
    public async Task ExpiredTtlFromDestinationDoesNotEndDiscovery()
    {
        int discovery = 0;
        var session = new Session((ip, ttl, _) =>
        {
            if (ttl != 128 && Interlocked.Increment(ref discovery) == 1)
                return Task.FromResult(new IcmpProbeOutcome(false, 1, ip, IcmpReplyStatus.TtlExpiredTransit, null, 1));
            return Task.FromResult(Reply(ip));
        });
        using var trace = new MtrEngine(new Inventory(), Simulate(session));
        trace.Start(Ip, 1);
        await trace.Completion.WaitAsync(Limit);
        var snapshot = trace.GetSnapshot();
        Assert.Equal(2, discovery);
        Assert.False(snapshot.IndependentEndpointFallback);
        Assert.False(snapshot.Hops[0].IsTarget);
        Assert.Equal(2, Assert.Single(snapshot.Hops, h => h.IsTarget).Hop);
    }

    [Theory]
    [InlineData(0d, true)]
    [InlineData(-1d, false)]
    [InlineData(double.NaN, false)]
    [InlineData(double.PositiveInfinity, false)]
    public async Task SyntheticLoopbackAcceptsOnlyFiniteNonNegativeTimes(double ms, bool ok)
    {
        using var session = new Session((ip, _, _) => Task.FromResult(Reply(ip, ms)));
        var result = await IcmpProberSession.CheckLoopbackAsync(session, CancellationToken.None).WaitAsync(Limit);
        Assert.Equal(ok, result.Ok);
        Assert.Equal(ok, result.Error is null);
        if (ok) Assert.Equal(0d, result.MinRttMs);
    }

    [Fact]
    public async Task AnonymousTailProducesIndependentEndpointInEveryExport()
    {
        int discovery = 0, reverseCalls = 0;
        var session = new Session((ip, ttl, _) =>
        {
            if (ttl == 128) return Task.FromResult(Reply(ip));
            discovery++;
            return Task.FromResult(new IcmpProbeOutcome(false, null, null, IcmpReplyStatus.ReqTimedOut, null, 1));
        });
        var services = Simulate(session) with
        {
            Reverse = (ip, _) =>
            {
                Interlocked.Increment(ref reverseCalls);
                return Task.FromResult(ip);
            }
        };
        using var trace = new MtrEngine(new Inventory(), services);
        trace.Start(Ip, 1);
        await trace.Completion.WaitAsync(Limit);
        Assert.Equal(0, Volatile.Read(ref reverseCalls));
        var snapshot = trace.GetSnapshot();
        Assert.Equal(12, discovery);
        Assert.True(snapshot.IndependentEndpointFallback);
        var target = Assert.Single(snapshot.Hops, h => h.IsTarget);
        Assert.True(target.Hop < discovery);
        var report = ReportExporter.BuildMtrPayload(snapshot, Context);
        Assert.Equal(1, report.SampleCount);
        Assert.Equal("1", report.Rows[0].Cells["跳数"]);
        const string label = "独立补采（实际跳数未知）";
        var json = JsonSerializer.Deserialize<DiagnosticReportPayload>(ReportExporter.ToJson(report), SettingsStore.JsonOptions);
        Assert.NotNull(json);
        Assert.Equal(label, json.Rows[^1].Cells["跳数"]);
        Assert.Equal("目标独立补采", json.Rows[^1].Cells["采样来源"]);
        Assert.Equal(Assert.Single(json.Conclusions), json.Rows[^1].Cells["诊断结论"]);
        foreach (var text in new[] { ReportExporter.ToCsv(report), ReportExporter.ToMarkdown(report) })
        {
            Assert.Contains(label, text);
            Assert.Contains("目标独立补采", text);
            Assert.Contains(Assert.Single(report.Conclusions), text);
            Assert.DoesNotContain($"{target.Hop} (目标)", text);
        }
        var normal = ReportExporter.BuildMtrPayload(snapshot with { IndependentEndpointFallback = false, Diagnosis = null }, Context);
        Assert.Equal($"{target.Hop} (目标)", normal.Rows[^1].Cells["跳数"]);
    }

    [Theory]
    [InlineData(IcmpReplyStatus.GeneralFailure, HostMonitorState.ProbeError, "本地失败", 0, 1, "本地探测失败")]
    [InlineData(IcmpReplyStatus.DestHostUnreachable, HostMonitorState.NetworkUnreachable, "网络不可达", 1, 0, "DestHostUnreachable")]
    [InlineData(IcmpReplyStatus.DestNetUnreachable, HostMonitorState.NetworkUnreachable, "网络不可达", 1, 0, "DestNetUnreachable")]
    [InlineData(IcmpReplyStatus.DestUnreachable, HostMonitorState.NetworkUnreachable, "网络不可达", 1, 0, "DestUnreachable")]
    [InlineData(IcmpReplyStatus.ReqTimedOut, HostMonitorState.Unreachable, "ICMP 无响应", 1, 0, "超时")]
    [InlineData(IcmpReplyStatus.TtlExpiredTransit, HostMonitorState.IcmpError, "ICMP 异常", 1, 0, "TtlExpiredTransit")]
    [InlineData(IcmpReplyStatus.Success, HostMonitorState.UnexpectedResponder, "应答地址异常", 1, 0, "应答地址与目标不一致")]
    public async Task FirstFailureHasConsistentAttributionAndExports(IcmpReplyStatus status, HostMonitorState state,
        string label, int sent, int localFailures, string reason)
    {
        var session = new IcmpProberSession(null, 100, (_, _, _, _) =>
            new(status == IcmpReplyStatus.Success, status, "192.0.2.2", 1, 128, (int)status));
        using var ping = new PingTopEngine(new Inventory(), Simulate(session));
        ping.AddTargetsFromText(Ip);
        ping.MarkBaseline();
        ping.StateChanged += s =>
        {
            if (s.Monitoring && s.AbnormalCount == 1) ping.StopPreservingResults();
        };
        ping.StartMonitoring();
        await ping.Completion.WaitAsync(Limit);
        var snapshot = ping.GetSnapshot();
        var item = Assert.Single(snapshot.Items);
        Assert.Equal(state, item.State);
        Assert.Equal(label, item.State.DisplayLabel());
        Assert.Equal(0, snapshot.OnlineCount);
        Assert.Equal(sent, item.Stats.Sent);
        Assert.Equal(0, item.Stats.Received);
        Assert.Equal(sent, item.Stats.Lost);
        Assert.Equal(sent, item.IntervalSent);
        Assert.Equal(localFailures, item.LocalFailures);
        Assert.Equal(localFailures, item.IntervalLocalFailures);
        Assert.Equal(localFailures > 0, item.ProbeFailure is not null);
        var report = ReportExporter.BuildPingTopPayload(snapshot.Items, Context, null, 1, snapshot.BaselineDate);
        var cells = Assert.Single(report.Rows).Cells;
        Assert.Equal(label, cells["状态"]);
        Assert.Equal(sent.ToString(), cells["发送"]);
        Assert.Equal("0", cells["接收"]);
        Assert.Equal(sent == 0 ? "—" : $"{100d:F1}%", cells["丢包率"]);
        Assert.Equal(localFailures.ToString(), cells["累计本地失败次数"]);
        if (localFailures == 0) Assert.Equal("—", cells["最近本地失败原因"]);
        Assert.Contains(reason, cells["累计核对"]);
        Assert.Contains(reason, cells["区间核对"]);
        Assert.Contains(label, ReportExporter.ToCsv(report));
        Assert.Contains(reason, ReportExporter.ToMarkdown(report));
        var handover = PingHandoverBuilder.Build(snapshot.Items, snapshot.BaselineDate, "全部", "全部");
        Assert.Equal(0, handover.CleanCount);
        Assert.Contains(reason, handover.TsvText);

        ping.MarkBaseline();
        var marked = ping.GetSnapshot();
        var after = ReportExporter.BuildPingTopPayload(marked.Items, Context, null, 1, marked.BaselineDate);
        var markedCells = Assert.Single(after.Rows).Cells;
        Assert.Equal("0", markedCells["起点后发送"]);
        Assert.Equal("起点后尚无样本", markedCells["区间核对"]);
        Assert.Contains(reason, markedCells["累计核对"]);
    }

    [Theory]
    [InlineData(IcmpReplyStatus.NoResources)]
    [InlineData(IcmpReplyStatus.GeneralFailure)]
    [InlineData(IcmpReplyStatus.BadReq)]
    [InlineData(IcmpReplyStatus.BadOption)]
    [InlineData(IcmpReplyStatus.HwError)]
    public async Task LocalErrorsStayReviewableButDoNotCountAsLossAfterRecovery(IcmpReplyStatus status)
    {
        int sends = 0;
        int failures = status == IcmpReplyStatus.NoResources ? 2 : 1;
        var session = new IcmpProberSession(null, 100, (ip, _, _, _) =>
            Interlocked.Increment(ref sends) <= failures
                ? new(false, status, null, 0, null, 123)
                : new(true, IcmpReplyStatus.Success, ip, 3, 128, 0));
        using var ping = new PingTopEngine(new Inventory(), Simulate(session));
        ping.AddTargetsFromText(Ip);
        ping.UpdateSettings(probeIntervalSeconds: 0.5);
        ping.MarkBaseline();
        var failed = Signal<PingHostItem>();
        var recovered = Signal<PingTopSnapshot>();
        ping.StateChanged += s =>
        {
            if (s.Items[0].State == HostMonitorState.ProbeError) failed.TrySetResult(s.Items[0]);
            if (s.OnlineCount == 1) recovered.TrySetResult(s);
        };
        ping.StartMonitoring();
        var first = await failed.Task.WaitAsync(Limit);
        Assert.Equal(0, first.Stats.Sent);
        Assert.Empty(first.Stats.Samples);
        Assert.Equal(0, first.IntervalSent);
        Assert.Null(first.IntervalLossPercent);
        var snapshot = await recovered.Task.WaitAsync(Limit);
        var item = Assert.Single(snapshot.Items);
        Assert.Equal(1, item.LocalFailures);
        Assert.Equal(1, item.IntervalLocalFailures);
        Assert.Contains(status.ToString(), item.LastLocalFailure);
        Assert.Equal(1, item.Stats.Sent);
        Assert.Equal(1, item.Stats.Received);
        Assert.Equal(0, item.Stats.Lost);
        Assert.Single(item.Stats.Samples);
        Assert.Equal(1, item.IntervalSent);
        Assert.Equal(1, item.IntervalReceived);
        Assert.Equal(0d, item.IntervalLossPercent);
        Assert.True(PingHandoverBuilder.IsOnline(item));
        foreach (bool baseline in new[] { false, true })
        {
            Assert.False(PingHandoverBuilder.IsClean(item, baseline));
            Assert.True(PingHandoverBuilder.MatchesFilter(item, PingResultFilter.Review, baseline));
            DateTimeOffset? start = baseline ? snapshot.BaselineDate : null;
            var sheet = PingHandoverBuilder.Build([item], start, "全部", "全部");
            Assert.Equal(1, sheet.ReviewCount);
            Assert.Contains("本地探测失败 1 次", sheet.TsvText);
            var report = ReportExporter.BuildPingTopPayload([item], Context, null, 0.5, start);
            Assert.Equal(1, report.SampleCount);
            Assert.Contains(status.ToString(), Assert.Single(report.Rows).Cells[baseline ? "区间核对" : "累计核对"]);
            Assert.Contains("不计入丢包", ReportExporter.ToCsv(report));
            Assert.Contains(status.ToString(), ReportExporter.ToJson(report));
            Assert.Contains(status.ToString(), ReportExporter.ToMarkdown(report));
        }
        ping.PauseOrResumeGlobal();
        ping.ClearStats();
        var cleared = Assert.Single(ping.GetSnapshot().Items);
        Assert.Equal(0, cleared.LocalFailures);
        Assert.Null(cleared.LastLocalFailure);
        ping.StopMonitoring();
        await ping.Completion.WaitAsync(Limit);
    }

    [Fact]
    public async Task PreBaselineLocalErrorIsCumulativeOnlyAndLaterTimeoutStillCounts()
    {
        int calls = 0;
        var entered = Signal<bool>();
        var release = Signal<bool>();
        var success = Signal<PingHostItem>();
        var timeout = Signal<PingHostItem>();
        var session = new Session(async (ip, _, ct) =>
        {
            switch (Interlocked.Increment(ref calls))
            {
                case 1:
                    entered.TrySetResult(true);
                    await release.Task.WaitAsync(ct);
                    return new(false, null, null, IcmpReplyStatus.GeneralFailure, "本地错误", 0);
                case 2: return Reply(ip);
                default: return new(false, null, null, IcmpReplyStatus.ReqTimedOut, null, Stopwatch.GetTimestamp());
            }
        });
        using var ping = new PingTopEngine(new Inventory(), Simulate(session));
        ping.AddTargetsFromText(Ip);
        ping.UpdateSettings(probeIntervalSeconds: 0.5);
        ping.StateChanged += s =>
        {
            if (s.Items[0].Stats.Sent == 1) success.TrySetResult(s.Items[0]);
            if (s.Items[0].Stats.Sent == 2) timeout.TrySetResult(s.Items[0]);
        };
        ping.StartMonitoring();
        try
        {
            await entered.Task.WaitAsync(Limit);
            ping.MarkBaseline();
            release.SetResult(true);
        }
        finally { release.TrySetCanceled(); }
        var good = await success.Task.WaitAsync(Limit);
        Assert.Equal(1, good.LocalFailures);
        Assert.Equal(0, good.IntervalLocalFailures);
        Assert.False(PingHandoverBuilder.IsClean(good, false));
        Assert.True(PingHandoverBuilder.IsClean(good, true));
        var lost = await timeout.Task.WaitAsync(Limit);
        Assert.Equal(1, lost.Stats.Lost);
        Assert.Equal(50d, lost.IntervalLossPercent);
        Assert.Equal(1, lost.LocalFailures);
        ping.StopMonitoring();
        await ping.Completion.WaitAsync(Limit);
    }

    private static MtrHopRow Hop(int n, double ms, int lost = 0, bool target = false) =>
        new(n, $"192.0.2.{n}", null, null, target, ms, 10, 10 - lost, lost * 10, ms, ms, ms, ms, 0);

    [Theory]
    [InlineData(4, 3)]
    [InlineData(5, 80)]
    public void RepeatedTargetCannotEstablishUpstreamLossOrLatencyBaseline(int received, int targetMs)
    {
        var endpoint = Hop(2, targetMs, target: true) with { Sent = 5, Received = 5 };
        var earlier = Hop(1, 2) with
        {
            Address = endpoint.Address, Sent = 5, Received = received, LossPercent = (5 - received) * 20
        };

        var result = MtrDiagnostics.Analyze([earlier, endpoint], false);

        Assert.Equal(MtrDiagnosisSeverity.PartialBlind, result.Severity);
        Assert.Null(result.SuspectHop);
        Assert.Contains("终点地址重复", result.Title);
    }

    [Theory]
    [InlineData(2, 2)]
    [InlineData(80, 0)]
    public void OnlyDistinctIntermediateCanSuggestRateLimiting(int ms, int lost)
    {
        var endpoint = Hop(3, 3, target: true);
        var middle = Hop(2, ms, lost);
        var duplicate = middle with { Address = endpoint.Address };
        var result = MtrDiagnostics.Analyze([Hop(1, 1), duplicate, endpoint], false);
        Assert.Equal(MtrDiagnosisSeverity.PartialBlind, result.Severity);
        Assert.Null(result.SuspectHop);

        var mixed = MtrDiagnostics.Analyze(
            [Hop(1, 1), middle, duplicate with { Hop = 3 }, endpoint with { Hop = 4 }], false);
        Assert.Equal(MtrDiagnosisSeverity.RateLimitedIntermediate, mixed.Severity);
        Assert.Equal(2, mixed.SuspectHop);
    }

    [Theory]
    [InlineData(2, 3)]
    [InlineData(0, 70)]
    public void EndpointAloneCannotLocateAPathFault(int lost, int ms)
    {
        var endpoint = Hop(3, ms, lost, true);
        var result = MtrDiagnostics.Analyze([Hop(1, 1), Hop(2, 2), endpoint], false);
        Assert.Null(result.SuspectHop);
        Assert.Contains("终点", result.Title);
        Assert.Contains("核对", result.Title);
        Assert.DoesNotContain("拥塞", result.Summary);
        Assert.DoesNotContain("转发异常", result.Summary);
        var corroborated = MtrDiagnostics.Analyze([Hop(1, 1), Hop(2, ms, lost), endpoint], false);
        Assert.Equal(2, corroborated.SuspectHop);
        Assert.Contains("独立采样", corroborated.Summary);
        Assert.DoesNotContain("拥塞", corroborated.Summary);
    }

    [Theory]
    [InlineData(0, MtrDiagnosisSeverity.TargetUnreachable)]
    [InlineData(1, MtrDiagnosisSeverity.PartialBlind)]
    [InlineData(5, MtrDiagnosisSeverity.PartialBlind)]
    public void AnEarlierReplyFromTheSameEndpointRulesOutBlanketSilence(
        int earlierReplies, MtrDiagnosisSeverity expected)
    {
        var target = Hop(2, 0, 10, true) with { Sent = 5, Received = 0, AvgMs = null };
        var earlier = Hop(1, 2) with
        {
            Address = target.Address, Sent = 5, Received = earlierReplies,
            LossPercent = (5 - earlierReplies) * 20
        };
        var diagnosis = MtrDiagnostics.Analyze([earlier, target], false);
        Assert.Equal(expected, diagnosis.Severity);
        Assert.Null(diagnosis.SuspectHop);
        if (earlierReplies > 0)
        {
            Assert.Contains("不一致", diagnosis.Title);
            Assert.DoesNotContain("终点无 ICMP 应答", diagnosis.Title);
        }
        var other = earlier with { Address = "192.0.2.9" };
        Assert.Equal(MtrDiagnosisSeverity.TargetUnreachable, MtrDiagnostics.Analyze([other, target], false).Severity);
    }

    [Fact]
    public void LastRespondingIntermediateCannotConfirmSustainedLatency()
    {
        var endpoint = Hop(4, 3, target: true) with { AvgMs = null };
        var result = MtrDiagnostics.Analyze([Hop(1, 1), Hop(2, 2), Hop(3, 80), endpoint], false);
        Assert.Equal(MtrDiagnosisSeverity.PartialBlind, result.Severity);
        Assert.Null(result.SuspectHop);
        Assert.DoesNotContain("跃升", result.Title);
        var silent = MtrDiagnostics.Analyze([Hop(1, 1), Hop(2, 2, 10, true) with { AvgMs = null }], false);
        Assert.Equal(MtrDiagnosisSeverity.TargetUnreachable, silent.Severity);
        Assert.Null(silent.SuspectHop);
    }

    [Theory]
    [InlineData("=1", true)]
    [InlineData(" \u200B+1", true)]
    [InlineData("\uFEFF-1", true)]
    [InlineData("\u0001@1", true)]
    [InlineData("　＝1", true)]
    [InlineData("\u2060＋1", true)]
    [InlineData("－1", true)]
    [InlineData("＠1", true)]
    [InlineData("\t=1", true)]
    [InlineData("\r\n=1,\"备注\"", true)]
    [InlineData("普通文本", false)]
    [InlineData("'=1", false)]
    public void CsvAndTsvProtectTheSameUntrustedFields(string value, bool protect)
    {
        var item = new PingHostItem("a", 1, value, value, null, value, false, false,
            HostMonitorState.ProbeError, RollingPingStats.Empty, null, null, null, null, null, null, null, null, null);
        var sheet = PingHandoverBuilder.Build([item], null, value, "全部");
        var lines = sheet.TsvText.Split(Environment.NewLine);
        Assert.Equal(2, lines.Length);
        var cells = lines[1].Split('\t');
        Assert.Equal(lines[0].Split('\t').Length, cells.Length);
        var expected = protect ? "'" + value : value;
        foreach (int i in new[] { 0, 1, 4, 7 })
            Assert.Equal(expected.Replace('\t', ' ').Replace('\r', ' ').Replace('\n', ' '), cells[i]);
        var csv = ReportExporter.ToCsv(ReportExporter.BuildPingTopPayload([item], Context, null, 1, null));
        if (expected.IndexOfAny([',', '"', '\r', '\n']) >= 0) expected = "\"" + expected.Replace("\"", "\"\"") + "\"";
        Assert.Contains($"\r\n{expected},{expected},", csv);
        Assert.EndsWith($",{expected}\r\n", csv);
    }

    [Fact]
    public async Task DelayedRefreshReadsLatestRunAfterRestartAndLateOldReply()
    {
        var firstEntered = Signal<bool>();
        var release = Signal<bool>();
        var current = Signal<bool>();
        var session = new Session(async (ip, _, _) =>
        {
            if (ip != Ip) return Reply(ip, 2);
            firstEntered.TrySetResult(true);
            await release.Task;
            return Reply(ip, 77);
        });
        using var ping = new PingTopEngine(new Inventory(), Simulate(session));
        ping.AddTargetsFromText(Ip);
        // 模拟 WinUI 只标记待刷新，延迟到绘制时再向引擎取快照。
        var delayed = Signal<Func<PingTopSnapshot>>();
        ping.StateChanged += s =>
        {
            if (s.Monitoring) delayed.TrySetResult(ping.GetSnapshot);
            if (s.OnlineCount == 1) current.TrySetResult(true);
        };
        ping.StartMonitoring();
        var oldRun = ping.Completion;
        try
        {
            await firstEntered.Task.WaitAsync(Limit);
            var refresh = await delayed.Task.WaitAsync(Limit);
            ping.ClearAllTargets();
            ping.AddTargetsFromText("192.0.2.2");
            ping.StartMonitoring();
            await current.Task.WaitAsync(Limit);
            release.SetResult(true);
            await oldRun.WaitAsync(Limit);
            var item = Assert.Single(refresh().Items);
            Assert.Equal("192.0.2.2", item.TargetInput);
            Assert.Equal(2d, item.Stats.LastMs);
            Assert.DoesNotContain(item.Stats.Samples, s => s.RttMs == 77);
        }
        finally
        {
            release.TrySetResult(true);
            ping.StopMonitoring();
            await Task.WhenAll(oldRun, ping.Completion).WaitAsync(Limit);
        }
    }
}
