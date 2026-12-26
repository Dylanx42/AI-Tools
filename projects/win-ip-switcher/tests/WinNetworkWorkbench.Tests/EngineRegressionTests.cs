using System.Diagnostics;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Native;
using WinNetworkWorkbench.Core.Services;
using Xunit;

namespace WinNetworkWorkbench.Tests;

public sealed class EngineRegressionTests
{
    private const string A = "192.0.2.1";
    private const string B = "192.0.2.2";
    private static readonly TimeSpan Limit = TimeSpan.FromSeconds(5);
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

    private static TaskCompletionSource<T> Signal<T>() => new(TaskCreationOptions.RunContinuationsAsynchronously);

    private static IcmpProbeOutcome Reply(string ip, double ms = 1, long ticks = 1) =>
        new(true, ms, ip, IcmpReplyStatus.Success, null, ticks);

    private sealed class Session(Func<string, byte, CancellationToken, Task<IcmpProbeOutcome>> probe) : IIcmpSession
    {
        public int Disposals { get; private set; }
        public Task<IcmpProbeOutcome> ProbeAsync(string destinationIP, TimeSpan timeout, byte ttl, CancellationToken ct) =>
            probe(destinationIP, ttl, ct);
        public void Dispose() => Disposals++;
    }

    // 故意忽略取消，模拟已进入原生调用的旧请求。
    private sealed class Pending : IDisposable
    {
        public TaskCompletionSource<CancellationToken> Entered { get; } = Signal<CancellationToken>();
        public TaskCompletionSource<IcmpProbeOutcome> Result { get; } = Signal<IcmpProbeOutcome>();
        public TaskCompletionSource<bool> Consumed { get; } = Signal<bool>();

        public async Task<IcmpProbeOutcome> Hold(string ip, byte ttl, CancellationToken ct)
        {
            Entered.TrySetResult(ct);
            try { return await Result.Task; }
            finally { Consumed.TrySetResult(true); }
        }

        public void Dispose() => Result.TrySetCanceled();
    }

    private static ProbeServices Fakes(params Session[] sessions)
    {
        int index = -1;
        return new(
            (target, _) => Task.FromResult<(string?, string?)>((target, null)),
            (ip, _) => Task.FromResult(ip),
            _ => sessions[Interlocked.Increment(ref index)]);
    }

    private static Session Success() => new((ip, _, _) => Task.FromResult(Reply(ip)));

    [Theory]
    [InlineData("", 1)]
    [InlineData("无效!", 1)]
    [InlineData(B, 0)]
    [InlineData(B, 1001)]
    public async Task InvalidTraceClearsCompletedReport(string target, int rounds)
    {
        var session = Success();
        using var trace = new MtrEngine(new Inventory(), Fakes(session));
        trace.Start(A, 1);
        await trace.Completion.WaitAsync(Limit);
        Assert.Equal(1, Assert.Single(trace.GetSnapshot().Hops).Received);
        Assert.Equal(1, session.Disposals);

        trace.Start(target, rounds);
        var snapshot = trace.GetSnapshot();
        Assert.False(snapshot.Running);
        Assert.NotNull(snapshot.ErrorMessage);
        Assert.Empty(snapshot.TargetInput);
        Assert.Null(snapshot.ResolvedIP);
        Assert.Null(snapshot.Diagnosis);
        Assert.Empty(snapshot.EquivalentCommand);
        Assert.Equal(0, snapshot.CurrentRound);
        Assert.Empty(ReportExporter.BuildMtrPayload(snapshot, Context).Rows);
        Assert.Null(snapshot.ClashEvidence);
        Assert.False(snapshot.ClashChecking);
        Assert.Null(snapshot.ClashError);
    }

    [Fact]
    public async Task TraceFailureAfterDiscoveryDropsPartialRowsAndCanRestart()
    {
        var broken = new Session((ip, ttl, _) => ttl == 128
            ? Task.FromException<IcmpProbeOutcome>(new InvalidOperationException("模拟采样故障"))
            : Task.FromResult(Reply(ip)));
        using var trace = new MtrEngine(new Inventory(), Fakes(broken, Success()));
        trace.Start(A, 1);
        await trace.Completion.WaitAsync(Limit);
        var failed = trace.GetSnapshot();
        Assert.False(failed.Running);
        Assert.Equal("模拟采样故障", failed.ErrorMessage);
        Assert.Empty(failed.Hops);
        Assert.Null(failed.ResolvedIP);
        Assert.Equal(1, broken.Disposals);

        trace.Start(B, 1);
        await trace.Completion.WaitAsync(Limit);
        var report = ReportExporter.BuildMtrPayload(trace.GetSnapshot(), Context);
        Assert.Equal(B, Assert.Single(report.Rows).Cells["追踪目标"]);
        Assert.DoesNotContain(A, ReportExporter.ToCsv(report));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task TraceHopFailureKeepsOnlyCompletedRounds(bool throws)
    {
        using var failure = new Pending();
        int targetSamples = 0;
        var session = new Session((ip, ttl, ct) =>
        {
            if (ttl == 1)
                return Task.FromResult(new IcmpProbeOutcome(false, 1, B, IcmpReplyStatus.TtlExpiredTransit, null, 1));
            if (ttl == 128 && ip == A && ++targetSamples == 2)
                return failure.Hold(ip, ttl, ct);
            return Task.FromResult(Reply(ip, 3));
        });
        using var trace = new MtrEngine(new Inventory(), Fakes(session));
        trace.Start(A, 3);
        var token = await failure.Entered.Task.WaitAsync(Limit);
        var before = trace.GetSnapshot();
        Assert.Equal(1, before.CurrentRound);
        Assert.Equal(2, before.Hops.Count);
        Assert.NotNull(before.Diagnosis);

        // 第二轮中间跳已应答，终点本地失败，整轮都不能计入统计。
        if (throws) failure.Result.SetException(new InvalidOperationException("模拟采样异常"));
        else failure.Result.SetResult(new IcmpProbeOutcome(false, null, null, IcmpReplyStatus.GeneralFailure, null, 1));
        await trace.Completion.WaitAsync(Limit);

        var after = trace.GetSnapshot();
        Assert.False(after.Running);
        Assert.True(token.IsCancellationRequested);
        Assert.Contains("已停止", after.Phase);
        Assert.Contains("已停止，已保留前 1 轮结果", after.ErrorMessage);
        Assert.Contains(throws ? "模拟采样异常" : "本地 ICMP 采样失败", after.ErrorMessage);
        Assert.Equal(A, after.ResolvedIP);
        Assert.Equal(1, after.CurrentRound);
        Assert.Equal(before.Hops, after.Hops);
        Assert.Equal(before.Diagnosis, after.Diagnosis);
        Assert.Equal(2, ReportExporter.BuildMtrPayload(after, Context).SampleCount);
    }

    [Fact]
    public async Task LateTraceAndPtrCannotChangeSameAddressAfterRestart()
    {
        using var pending = new Pending();
        var reverseStarted = Signal<bool>();
        var reverse = Signal<string>();
        var reverseConsumed = Signal<bool>();
        var old = new Session((ip, ttl, ct) => ttl == 128
            ? pending.Hold(ip, ttl, ct) : Task.FromResult(Reply(ip)));
        int lookups = 0;
        var services = Fakes(old, Success()) with
        {
            Reverse = async (ip, _) =>
            {
                if (Interlocked.Increment(ref lookups) != 1) return ip;
                reverseStarted.TrySetResult(true);
                try { return await reverse.Task; }
                finally { reverseConsumed.TrySetResult(true); }
            }
        };
        using var trace = new MtrEngine(new Inventory(), services);
        trace.UpdateOptions(resolvePtr: true);
        trace.Start(A, 1);
        var first = trace.Completion;
        int lateEvents = 0;
        try
        {
            var token = await pending.Entered.Task.WaitAsync(Limit);
            await reverseStarted.Task.WaitAsync(Limit);
            trace.Stop();
            Assert.True(token.IsCancellationRequested);
            Assert.Empty(trace.GetSnapshot().Hops);
            trace.Start(A, 1);
            await trace.Completion.WaitAsync(Limit);
            trace.StateChanged += _ => Interlocked.Increment(ref lateEvents);
            reverse.SetResult("old.invalid");
            pending.Result.SetException(new InvalidOperationException("过期故障"));
            await Task.WhenAll(first, pending.Consumed.Task, reverseConsumed.Task).WaitAsync(Limit);
        }
        finally
        {
            reverse.TrySetCanceled();
        }

        var latest = trace.GetSnapshot();
        Assert.Equal(0, lateEvents);
        Assert.Equal(1, old.Disposals);
        Assert.Null(latest.ErrorMessage);
        Assert.Equal("已完成", latest.Phase);
        Assert.Null(Assert.Single(latest.Hops).Hostname);
        Assert.DoesNotContain("old.invalid", ReportExporter.ToCsv(ReportExporter.BuildMtrPayload(latest, Context)));
    }

    [Fact]
    public async Task TracePreservingStopKeepsPublishedRoundAndRejectsLateProbeAndPtr()
    {
        using var late = new Pending();
        var reverse = Signal<string>();
        var started = Signal<CancellationToken>();
        var consumed = Signal<bool>();
        int rounds = 0;
        var session = new Session((ip, ttl, ct) => ttl == 128 && Interlocked.Increment(ref rounds) > 1
            ? late.Hold(ip, ttl, ct) : Task.FromResult(Reply(ip, 3)));
        using var trace = new MtrEngine(new Inventory(), Fakes(session) with
        {
            Reverse = async (_, ct) =>
            {
                started.TrySetResult(ct);
                try { return await reverse.Task; }
                finally { consumed.TrySetResult(true); }
            }
        });
        trace.UpdateOptions(resolvePtr: true);
        trace.Start(A, 3);
        try
        {
            var ptrToken = await started.Task.WaitAsync(Limit);
            var token = await late.Entered.Task.WaitAsync(Limit);
            var before = trace.GetSnapshot();
            trace.StopPreservingResults();
            Assert.True(token.IsCancellationRequested);
            Assert.True(ptrToken.IsCancellationRequested);
            Assert.False(trace.IsRunning);
            int events = 0;
            trace.StateChanged += _ => Interlocked.Increment(ref events);
            trace.StopPreservingResults();
            reverse.SetResult("late.invalid");
            late.Result.SetResult(Reply(A, 77));
            await Task.WhenAll(trace.Completion, late.Consumed.Task, consumed.Task).WaitAsync(Limit);
            var after = trace.GetSnapshot();
            Assert.Equal(0, events);
            Assert.Equal(1, after.CurrentRound);
            Assert.Equal(before.Diagnosis, after.Diagnosis);
            Assert.Equal(Assert.Single(before.Hops), Assert.Single(after.Hops));
            Assert.Equal(A, after.ResolvedIP);
            Assert.Equal(1, ReportExporter.BuildMtrPayload(after, Context).SampleCount);
        }
        finally { reverse.TrySetCanceled(); }
    }

    [Fact]
    public async Task EmptyRestartInvalidatesPendingResolutionBeforeAnySessionOpens()
    {
        var entered = Signal<bool>();
        var resolve = Signal<(string?, string?)>();
        int opens = 0;
        var services = Fakes() with
        {
            Resolve = (_, _) =>
            {
                entered.TrySetResult(true);
                return resolve.Task;
            },
            Open = _ => { Interlocked.Increment(ref opens); return Success(); }
        };
        using var trace = new MtrEngine(new Inventory(), services);
        trace.Start("first.invalid", 1);
        var old = trace.Completion;
        try
        {
            await entered.Task.WaitAsync(Limit);
            trace.Start("  ", 1);
            resolve.SetResult((A, null));
        }
        finally
        {
            resolve.TrySetCanceled();
        }
        await old.WaitAsync(Limit);
        Assert.Equal(0, opens);
        Assert.False(trace.IsRunning);
        Assert.Empty(trace.GetSnapshot().Hops);
        Assert.NotNull(trace.GetSnapshot().ErrorMessage);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task PingRestartRejectsOldBatchAndItsFailure(bool fail)
    {
        using var first = new Pending();
        using var second = new Pending();
        var old = new Session(first.Hold);
        var current = new Session(second.Hold);
        using var ping = new PingTopEngine(new Inventory(), Fakes(old, current));
        ping.AddTargetsFromText(A);
        ping.StartMonitoring();
        var oldTask = ping.Completion;
        var token = await first.Entered.Task.WaitAsync(Limit);
        ping.StopMonitoring();
        Assert.True(token.IsCancellationRequested);
        ping.StartMonitoring();
        await second.Entered.Task.WaitAsync(Limit);
        if (fail) first.Result.SetException(new InvalidOperationException("旧任务失败"));
        else first.Result.SetResult(Reply(A, 77));
        await first.Consumed.Task.WaitAsync(Limit);
        await oldTask.WaitAsync(Limit);
        var snapshot = ping.GetSnapshot();
        Assert.True(snapshot.Monitoring);
        Assert.Equal(1, snapshot.PendingCount);
        Assert.Equal(0, Assert.Single(snapshot.Items).Stats.Sent);
        Assert.Equal(1, old.Disposals);
        Assert.Equal(0, current.Disposals);

        ping.StopMonitoring();
        second.Result.SetResult(Reply(A));
        await second.Consumed.Task.WaitAsync(Limit);
        await ping.Completion.WaitAsync(Limit);
        Assert.Equal(1, current.Disposals);
        Assert.Equal(0, ping.GetSnapshot().OnlineCount);
    }

    [Fact]
    public async Task PingPreservingStopFreezesSamplesBaselineAndSelection()
    {
        using var held = new Pending();
        int calls = 0;
        var session = new Session((ip, ttl, ct) => Interlocked.Increment(ref calls) == 1
            ? Task.FromResult(Reply(ip, 3, Stopwatch.GetTimestamp())) : held.Hold(ip, ttl, ct));
        using var ping = new PingTopEngine(new Inventory(), Fakes(session) with
        {
            Resolve = (_, _) => Task.FromResult<(string?, string?)>((A, null))
        });
        ping.AddTargetsFromText("host.invalid bad!");
        ping.SetHostChecked(Assert.Single(ping.GetSnapshot().Items).Id, true);
        ping.MarkBaseline();
        ping.UpdateSettings(probeIntervalSeconds: 0.5);
        ping.StartMonitoring();
        var token = await held.Entered.Task.WaitAsync(Limit);
        var before = ping.GetSnapshot();
        ping.StopPreservingResults();
        Assert.False(ping.IsMonitoring);
        Assert.True(token.IsCancellationRequested);
        int events = 0;
        ping.StateChanged += _ => Interlocked.Increment(ref events);
        ping.StopPreservingResults();
        held.Result.SetResult(Reply(A, 77));
        await Task.WhenAll(held.Consumed.Task, ping.Completion).WaitAsync(Limit);
        var snapshot = ping.GetSnapshot();
        Assert.Equal(0, events);
        Assert.Equal(1, session.Disposals);
        Assert.NotNull(snapshot.BaselineDate);
        Assert.Equal(before.BaselineDate, snapshot.BaselineDate);
        Assert.Single(snapshot.LastRejectedInputs);
        var item = Assert.Single(snapshot.Items);
        Assert.True(item.Checked);
        Assert.Equal(A, item.ResolvedIP);
        Assert.Equal(3d, Assert.Single(item.Stats.Samples).RttMs);
        Assert.Equal(1, item.IntervalSent);
        Assert.Equal(1, item.IntervalReceived);
        Assert.Equal(Assert.Single(before.Items).LastCompletedRoundDuration, item.LastCompletedRoundDuration);
        var report = ReportExporter.BuildPingTopPayload(snapshot.Items, Context, null, 0.5, snapshot.BaselineDate);
        Assert.Equal("区间零丢包", Assert.Single(report.Rows).Cells["区间核对"]);
    }

    [Theory]
    [InlineData("暂停主机")]
    [InlineData("全局恢复")]
    [InlineData("开始恢复")]
    [InlineData("保留后重启")]
    public async Task ResumeRequiresFreshResultBeforeOnlineOrClean(string mode)
    {
        using var next = new Pending();
        var good = Signal<PingTopSnapshot>();
        var lost = Signal<PingHostItem>();
        int calls = 0;
        var session = new Session((ip, ttl, ct) => Interlocked.Increment(ref calls) == 1
            ? Task.FromResult(Reply(ip, 2, Stopwatch.GetTimestamp())) : next.Hold(ip, ttl, ct));
        using var ping = new PingTopEngine(new Inventory(), Fakes(session, new Session(next.Hold)));
        ping.AddTargetsFromText(A);
        ping.MarkBaseline();
        ping.UpdateSettings(probeIntervalSeconds: 0.5);
        ping.StateChanged += s =>
        {
            if (s.OnlineCount == 1) good.TrySetResult(s);
            if (s.Items[0].Stats.Lost > 0) lost.TrySetResult(s.Items[0]);
        };
        ping.StartMonitoring();
        var originalRun = ping.Completion;
        var before = await good.Task.WaitAsync(Limit);
        var original = Assert.Single(before.Items);
        Assert.True(PingHandoverBuilder.IsClean(original, true));
        if (mode == "暂停主机")
        {
            ping.ToggleHostPaused(original.Id);
            ping.ToggleHostPaused(original.Id);
        }
        else if (mode == "保留后重启")
        {
            ping.StopPreservingResults();
            ping.StartMonitoring();
        }
        else
        {
            ping.PauseOrResumeGlobal();
            if (mode == "开始恢复") ping.StartMonitoring();
            else ping.PauseOrResumeGlobal();
        }
        var resumed = ping.GetSnapshot();
        var item = Assert.Single(resumed.Items);
        Assert.Equal(HostMonitorState.Pending, item.State);
        Assert.Equal(1, resumed.PendingCount);
        Assert.Equal(0, resumed.OnlineCount);
        Assert.Equal(1, item.Stats.Received);
        Assert.Equal(1, item.IntervalReceived);
        Assert.Equal(before.BaselineDate, resumed.BaselineDate);
        Assert.False(PingHandoverBuilder.MatchesFilter(item, PingResultFilter.Online, true));
        Assert.False(PingHandoverBuilder.MatchesFilter(item, PingResultFilter.Clean, true));
        Assert.False(PingHandoverBuilder.IsClean(item, false));
        var cells = Assert.Single(ReportExporter.BuildPingTopPayload([item], Context, null, 0.5, resumed.BaselineDate).Rows).Cells;
        Assert.Contains("等待", cells["累计核对"]);
        Assert.Contains("等待", cells["区间核对"]);
        await next.Entered.Task.WaitAsync(Limit);
        next.Result.SetResult(new(false, null, null, IcmpReplyStatus.ReqTimedOut, null, Stopwatch.GetTimestamp()));
        var current = await lost.Task.WaitAsync(Limit);
        Assert.False(PingHandoverBuilder.IsOnline(current));
        Assert.Equal(2, current.Stats.Sent);
        Assert.Equal(1, current.Stats.Lost);
        Assert.NotEqual(HostMonitorState.Pending, current.State);
        ping.StopMonitoring();
        await Task.WhenAll(originalRun, ping.Completion).WaitAsync(Limit);
    }

    [Fact]
    public async Task ClearDuringResolutionDoesNotProbeOrExportOldTarget()
    {
        var entered = Signal<bool>();
        var resolution = Signal<(string?, string?)>();
        int probes = 0;
        var session = new Session((ip, _, _) =>
        {
            Interlocked.Increment(ref probes);
            return Task.FromResult(Reply(ip));
        });
        var services = Fakes(session) with
        {
            Resolve = (_, _) =>
            {
                entered.TrySetResult(true);
                return resolution.Task;
            }
        };
        using var ping = new PingTopEngine(new Inventory(), services);
        ping.AddTargetsFromText("old.invalid bad!");
        ping.MarkBaseline();
        ping.StartMonitoring();
        try
        {
            await entered.Task.WaitAsync(Limit);
            ping.ClearAllTargets();
            ping.AddTargetsFromText(B);
            resolution.SetResult((A, null));
        }
        finally
        {
            resolution.TrySetCanceled();
        }
        await ping.Completion.WaitAsync(Limit);

        var snapshot = ping.GetSnapshot();
        Assert.Equal(0, probes);
        Assert.Null(snapshot.BaselineDate);
        Assert.Empty(snapshot.LastRejectedInputs);
        var report = ReportExporter.BuildPingTopPayload(snapshot.Items, Context, null, 1, snapshot.BaselineDate);
        Assert.Equal(B, Assert.Single(report.Rows).Cells["目标"]);
        Assert.DoesNotContain("old.invalid", ReportExporter.ToCsv(report));
        Assert.Equal(0, report.SampleCount);
    }

    [Theory]
    [InlineData("清零")]
    [InlineData("暂停主机")]
    [InlineData("全局暂停")]
    public async Task ResetOrPauseInvalidatesInFlightSampleEvenAfterResume(string operation)
    {
        using var first = new Pending();
        using var second = new Pending();
        int calls = 0;
        var session = new Session((ip, ttl, ct) =>
            (Interlocked.Increment(ref calls) == 1 ? first : second).Hold(ip, ttl, ct));
        using var ping = new PingTopEngine(new Inventory(), Fakes(session));
        ping.AddTargetsFromText(A);
        ping.UpdateSettings(probeIntervalSeconds: 0.5);
        ping.StartMonitoring();
        await first.Entered.Task.WaitAsync(Limit);
        if (operation == "清零") ping.ClearStats();
        else if (operation == "暂停主机")
        {
            string id = Assert.Single(ping.GetSnapshot().Items).Id;
            ping.ToggleHostPaused(id);
            ping.ToggleHostPaused(id);
        }
        else
        {
            ping.PauseOrResumeGlobal();
            ping.StartMonitoring();
        }
        first.Result.SetResult(Reply(A, 77));
        await second.Entered.Task.WaitAsync(Limit);
        var item = Assert.Single(ping.GetSnapshot().Items);
        Assert.Empty(item.Stats.Samples);
        Assert.Null(item.PreviousLatestMs);
        ping.RemoveHost(item.Id);
        second.Result.SetResult(Reply(A));
        await ping.Completion.WaitAsync(Limit);
        Assert.False(ping.IsMonitoring);
        Assert.Empty(ping.GetSnapshot().Items);
    }

    [Fact]
    public async Task BaselineExcludesEarlierSendAndStopDropsResolvedNameAndSamples()
    {
        using var held = new Pending();
        var sample = Signal<PingTopSnapshot>();
        var services = Fakes(new Session(held.Hold)) with
        {
            Resolve = (_, _) => Task.FromResult<(string?, string?)>((A, null))
        };
        using var ping = new PingTopEngine(new Inventory(), services);
        ping.AddTargetsFromText("host.invalid");
        ping.StateChanged += s =>
        {
            if (s.OnlineCount == 1) sample.TrySetResult(s);
        };
        ping.StartMonitoring();
        await held.Entered.Task.WaitAsync(Limit);
        ping.MarkBaseline();
        held.Result.SetResult(Reply(A, ticks: 0));
        var captured = await sample.Task.WaitAsync(Limit);
        var row = Assert.Single(captured.Items);
        Assert.Equal(1, row.Stats.Sent);
        Assert.Equal(0, row.IntervalSent);
        Assert.False(PingHandoverBuilder.IsClean(row, true));
        Assert.True(PingHandoverBuilder.IsClean(row, false));
        ping.StopMonitoring();
        await ping.Completion.WaitAsync(Limit);
        var stopped = ping.GetSnapshot();
        Assert.Null(stopped.BaselineDate);
        var stoppedRow = Assert.Single(stopped.Items);
        Assert.Equal(row.Id, stoppedRow.Id);
        Assert.Null(stoppedRow.ResolvedIP);
        Assert.Equal(0, stoppedRow.Stats.Sent);
        Assert.Empty(stoppedRow.Stats.Samples);
        Assert.Equal(0, stopped.OnlineCount);
        Assert.Equal(1, row.Stats.Sent);
        Assert.Single(row.Stats.Samples);
    }

    [Fact]
    public async Task UnavailableInterfaceAndUnexpectedCancellationAreVisibleFailures()
    {
        int opens = 0;
        var session = new Session((_, _, _) => throw new OperationCanceledException("模拟意外取消"));
        var services = Fakes() with { Open = _ => { Interlocked.Increment(ref opens); return session; } };
        using var ping = new PingTopEngine(new Inventory(), services);
        ping.AddTargetsFromText(A);
        ping.UpdateSettings(selectedInterface: "不存在的网卡", updateInterface: true);
        ping.StartMonitoring();
        await ping.Completion.WaitAsync(Limit);
        Assert.False(ping.IsMonitoring);
        Assert.Contains("出接口", ping.GetSnapshot().StatusMessage);
        Assert.Equal(0, opens);

        ping.UpdateSettings(updateInterface: true);
        ping.StartMonitoring();
        await ping.Completion.WaitAsync(Limit);
        Assert.False(ping.IsMonitoring);
        Assert.Contains("模拟意外取消", ping.GetSnapshot().StatusMessage);
        Assert.Equal(1, session.Disposals);
    }

    [Fact]
    public async Task EmptyImportAndDisabledDiscoveryNeverOpenSession()
    {
        int opens = 0;
        using var ping = new PingTopEngine(new Inventory(), Fakes() with
        {
            Open = _ => { Interlocked.Increment(ref opens); return Success(); }
        });
        Assert.Equal(1, ping.AddTargetsFromText("bad!").Rejected);
        Assert.Equal((0, 0, 0), ping.AddTargetsFromText(" \n# 空输入"));
        Assert.Empty(ping.GetSnapshot().LastRejectedInputs);
        Assert.Equal("未输入目标。", ping.GetSnapshot().StatusMessage);
        ping.StartMonitoring();
        Assert.False(ping.IsMonitoring);
        var result = await ping.StartCidrDiscoveryAsync("192.0.2.0/30");
        Assert.NotNull(result.Error);
        Assert.False(ping.IsDiscovering);
        Assert.Empty(ping.GetSnapshot().Items);
        Assert.Equal(0, opens);
    }

    [Fact]
    public async Task ReentrantStopAndThrowingSubscriberDoNotPublishStaleSnapshot()
    {
        using var ping = new PingTopEngine(new Inventory(), Fakes(Success()));
        ping.AddTargetsFromText(A);
        var seen = new List<bool>();
        ping.StateChanged += _ => throw new InvalidOperationException("模拟订阅失败");
        ping.StateChanged += snapshot => { if (snapshot.Monitoring) ping.StopMonitoring(); };
        ping.StateChanged += snapshot => seen.Add(snapshot.Monitoring);
        ping.StartMonitoring();
        await ping.Completion.WaitAsync(Limit);
        Assert.False(Assert.Single(seen));
        ping.Dispose();
        Assert.Throws<ObjectDisposedException>(() => ping.StartMonitoring());
    }

    [Fact]
    public async Task DisposedSessionRejectsLateReplyAndNeverRetries()
    {
        int sends = 0;
        var entered = Signal<bool>();
        using var release = new ManualResetEventSlim();
        using var session = new IcmpProberSession(null, 100, (_, _, _, _) =>
        {
            Interlocked.Increment(ref sends);
            entered.TrySetResult(true);
            release.Wait();
            return new NativeIcmpReply(false, IcmpReplyStatus.NoResources, null, 0, null, 0);
        });
        var task = session.ProbeAsync(A, TimeSpan.FromSeconds(1));
        try
        {
            await entered.Task.WaitAsync(Limit);
            session.Dispose();
        }
        finally { release.Set(); }
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => task.WaitAsync(Limit));
        await Assert.ThrowsAsync<ObjectDisposedException>(() => session.ProbeAsync(A, TimeSpan.FromSeconds(1)));
        Assert.Equal(1, sends);
    }

    [Fact]
    public async Task UnexpectedResponderIsNeitherAnOnlineHostNorANewTraceTarget()
    {
        int calls = 0;
        var wrong = new Session((_, _, _) =>
        {
            Interlocked.Increment(ref calls);
            return Task.FromResult(Reply(B));
        });
        using var trace = new MtrEngine(new Inventory(), Fakes(wrong));
        trace.Start(A, 1);
        await trace.Completion.WaitAsync(Limit);
        Assert.Equal(1, calls);
        Assert.Empty(trace.GetSnapshot().Hops);
        Assert.NotNull(trace.GetSnapshot().ErrorMessage);

        using var ping = new PingTopEngine(new Inventory(), Fakes(new Session((_, _, _) => Task.FromResult(Reply(B)))));
        var sample = Signal<PingTopSnapshot>();
        ping.AddTargetsFromText(A);
        ping.StateChanged += snapshot =>
        {
            if (snapshot.Items[0].Stats.Sent > 0) sample.TrySetResult(snapshot);
        };
        ping.StartMonitoring();
        var first = await sample.Task.WaitAsync(Limit);
        ping.StopMonitoring();
        await ping.Completion.WaitAsync(Limit);
        Assert.Equal(HostMonitorState.UnexpectedResponder, Assert.Single(first.Items).State);
        Assert.Equal(0, first.OnlineCount);
        Assert.Equal(1, first.AbnormalCount);
    }

    [Fact]
    public async Task ReentrantDisposalStopsNotificationChain()
    {
        using var trace = new MtrEngine(new Inventory(), Fakes(Success()));
        int calls = 0;
        trace.StateChanged += _ => trace.Dispose();
        trace.StateChanged += _ => calls++;
        trace.Start(A, 1);
        await trace.Completion.WaitAsync(Limit);
        Assert.Equal(0, calls);
        Assert.False(trace.IsRunning);
        Assert.Throws<ObjectDisposedException>(() => trace.Start(B, 1));
    }

    [Fact]
    public async Task PreCancelledProbeDoesNotSendAndResourceRetryIsBounded()
    {
        int sends = 0;
        using var session = new IcmpProberSession(null, 100, (_, _, _, _) =>
        {
            Interlocked.Increment(ref sends);
            return new NativeIcmpReply(false, IcmpReplyStatus.NoResources, null, 0, null, 0);
        });
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            session.ProbeAsync(A, TimeSpan.FromSeconds(1), ct: new CancellationToken(true)));
        Assert.Equal(0, sends);
        var outcome = await session.ProbeAsync(A, TimeSpan.FromSeconds(1)).WaitAsync(Limit);
        Assert.Equal(2, sends);
        Assert.False(outcome.Succeeded);
        Assert.NotNull(outcome.ErrorMessage);
    }

    [Fact]
    public void FilterBeforePagingPreservesOrderAndReportScope()
    {
        using var ping = new PingTopEngine(new Inventory(), Fakes());
        ping.AddTargetsFromText(string.Join("\n", Enumerable.Range(1, 52).Select(i => $"192.0.2.{i}")));
        var stats = new RollingStatsAccumulator();
        stats.Record(2, DateTimeOffset.UnixEpoch);
        var items = ping.GetSnapshot().Items.Select((item, i) => item with
        {
            State = i % 2 == 0 ? HostMonitorState.Alive : HostMonitorState.ProbeError,
            Stats = stats.Snapshot(),
            IntervalSent = i == 0 ? 0 : 1,
            IntervalReceived = i == 0 ? 0 : 1
        }).ToArray();
        PingHostItem[] Filter(PingResultFilter f) =>
            items.Where(item => PingHandoverBuilder.MatchesFilter(item, f, true)).ToArray();

        var online = Filter(PingResultFilter.Online);
        Assert.Equal(26, online.Length);
        var first = PingPreview.GetPage(online, int.MinValue);
        var last = PingPreview.GetPage(online, int.MaxValue);
        Assert.Equal(0, first.Page);
        Assert.Equal(2, last.Pages);
        Assert.Equal(1, last.Page);
        Assert.Equal("192.0.2.51", Assert.Single(last.Rows).TargetInput);
        Assert.Equal(online, first.Rows.Concat(last.Rows).ToArray());

        var clean = Filter(PingResultFilter.Clean);
        Assert.Equal(25, clean.Length);
        Assert.Equal(1, PingPreview.GetPage(clean, 1).Pages);
        Assert.Equal(27, Filter(PingResultFilter.Review).Length);
        Assert.Equal(26, Filter(PingResultFilter.Abnormal).Length);
        var empty = PingPreview.GetPage(Filter((PingResultFilter)99), 9);
        Assert.Equal((0, 1), (empty.Page, empty.Pages));
        Assert.Empty(empty.Rows);
        var report = ReportExporter.BuildPingTopPayload(online, Context, null, 1, DateTimeOffset.UnixEpoch);
        Assert.Equal(online.Select(i => i.TargetInput), report.Rows.Select(r => r.Cells["目标"]));
    }
}
