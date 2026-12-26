using System.Diagnostics;
using System.Net;
using WinNetworkWorkbench.Core.Native;
using WinNetworkWorkbench.Core.Validation;

[assembly: System.Runtime.CompilerServices.InternalsVisibleTo("WinNetworkWorkbench.Tests")]

namespace WinNetworkWorkbench.Core.Services;

public sealed record IcmpProbeOutcome(
    bool Succeeded,
    double? RttMs,
    string? ResponderIP,
    IcmpReplyStatus Status,
    string? ErrorMessage,
    long SentTimestampTicks)
{
    internal bool IsEcho => Succeeded && Status == IcmpReplyStatus.Success;
    internal DateTimeOffset? SentUtc { get; init; }
    internal bool IsDestinationUnreachable => Status is IcmpReplyStatus.DestNetUnreachable
        or IcmpReplyStatus.DestHostUnreachable or IcmpReplyStatus.DestProtUnreachable
        or IcmpReplyStatus.DestPortUnreachable or IcmpReplyStatus.DestUnreachable;
    internal bool IsLocalFailure => Status is IcmpReplyStatus.NoResources or IcmpReplyStatus.GeneralFailure
        or IcmpReplyStatus.BadReq or IcmpReplyStatus.BadOption or IcmpReplyStatus.HwError;
}

internal interface IIcmpSession : IDisposable
{
    Task<IcmpProbeOutcome> ProbeAsync(string destinationIP, TimeSpan timeout, byte ttl, CancellationToken ct);
}

// 测试必须同时提供正向解析、反向解析和会话工厂，避免遗漏某条真实网络路径。
internal sealed record ProbeServices(
    Func<string, CancellationToken, Task<(string? IP, string? Error)>> Resolve,
    Func<string, CancellationToken, Task<string>> Reverse,
    Func<string?, IIcmpSession> Open)
{
    internal static readonly ProbeServices Windows = new(
        TargetValidator.ResolveIPv4Async,
        async (ip, ct) => (await Dns.GetHostEntryAsync(ip, ct)).HostName,
        source => new IcmpProberSession(source, maxPacketsPerSecond: 100));
}

// 引擎在锁内撤销当前任务的写入资格。只有任务本身在退出后释放取消源。
internal sealed class ProbeRun : IAsyncDisposable
{
    private readonly CancellationTokenSource _source = new();
    private Task _cancellation = Task.CompletedTask;
    internal CancellationToken Token => _source.Token;

    internal void Cancel()
    {
        if (!_source.IsCancellationRequested)
            _cancellation = _source.CancelAsync();
    }

    public async ValueTask DisposeAsync()
    {
        try { await _cancellation.ConfigureAwait(false); }
        catch (Exception ex) { Trace.TraceError($"取消采样回调失败：{ex}"); }
        finally { _source.Dispose(); }
    }
}

// 与引擎共用状态锁。订阅者重入停止或重启时，后续订阅者不能再收到旧快照。
internal sealed class SnapshotPublisher<T>
{
    private long _version;

    internal void Invalidate() => _version++;

    internal void Publish(Action<T>? handlers, Func<T> snapshot)
    {
        long version = ++_version;
        if (handlers is null) return;
        var value = snapshot();
        foreach (Action<T> handler in handlers.GetInvocationList())
        {
            if (version != _version) break;
            try { handler(value); }
            catch (Exception ex) { Trace.TraceError($"状态通知失败：{ex}"); }
        }
    }
}

public sealed class IcmpProberSession : IIcmpSession
{
    private readonly string? _sourceIP;
    private readonly long _minIntervalTicks;
    private readonly object _paceLock = new();
    private readonly SemaphoreSlim _pacer = new(1, 1);
    private int _active;
    private readonly CancellationTokenSource _lifetime = new();
    private readonly Func<string, string?, int, byte, NativeIcmpReply> _send;
    private long _nextSendTicks;
    private bool _disposed;

    public IcmpProberSession(string? sourceIP = null, int maxPacketsPerSecond = 100)
        : this(sourceIP, maxPacketsPerSecond,
            static (ip, source, timeout, ttl) => IpHelperNative.SendIcmpEcho(ip, source, timeout, ttl)) { }

    internal IcmpProberSession(string? sourceIP, int maxPacketsPerSecond,
        Func<string, string?, int, byte, NativeIcmpReply> send)
    {
        _sourceIP = string.IsNullOrWhiteSpace(sourceIP) ? null : sourceIP.Trim();
        _send = send;
        _minIntervalTicks = (long)Math.Ceiling((double)Stopwatch.Frequency / Math.Max(1, maxPacketsPerSecond));
    }

    public long SampleBoundary()
    {
        return Stopwatch.GetTimestamp();
    }

    public async Task<IcmpProbeOutcome> ProbeAsync(
        string destinationIP,
        TimeSpan timeout,
        byte ttl = 128,
        CancellationToken ct = default)
    {
        CancellationTokenSource linked;
        lock (_paceLock)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            linked = CancellationTokenSource.CreateLinkedTokenSource(ct, _lifetime.Token);
            _active++;
        }

        try
        {
            var token = linked.Token;
            int timeoutMs = (int)Math.Clamp(timeout.TotalMilliseconds, 100, 10000);
            return await Task.Run(async () =>
            {
                for (int attempt = 0; ; attempt++)
                {
                    ct.ThrowIfCancellationRequested();
                    await PaceAsync(token).ConfigureAwait(false);
                    token.ThrowIfCancellationRequested();
                    long sentTicks = Stopwatch.GetTimestamp();
                    var sentUtc = DateTimeOffset.UtcNow;
                    // CancelAsync 会延后传播到链接令牌，放行后直接检查本次采样令牌。
                    ct.ThrowIfCancellationRequested();
                    var reply = _send(destinationIP, _sourceIP, timeoutMs, ttl);
                    ct.ThrowIfCancellationRequested();
                    token.ThrowIfCancellationRequested();

                    if (attempt == 0 && reply.Status == IcmpReplyStatus.NoResources)
                    {
                        await Task.Delay(15, token).ConfigureAwait(false);
                        continue;
                    }

                    bool timed = reply.Succeeded || reply.Status == IcmpReplyStatus.TtlExpiredTransit;
                    string? error = timed || reply.Status == IcmpReplyStatus.ReqTimedOut
                        ? null : $"ICMP 状态 {reply.Status} (Win32={reply.Win32Error})";
                    return new IcmpProbeOutcome(reply.Succeeded, timed ? reply.RttMs : null,
                        reply.ResponderIP, reply.Status, error, sentTicks) { SentUtc = sentUtc };
                }
            }, token).ConfigureAwait(false);
        }
        finally
        {
            linked.Dispose();
            lock (_paceLock)
            {
                if (--_active == 0 && _disposed) _pacer.Dispose();
            }
        }
    }

    private async Task PaceAsync(CancellationToken ct)
    {
        // 只让队首等待发送时刻，重试同样排队。原生调用在放行后独立执行。
        await _pacer.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            while (true)
            {
                ct.ThrowIfCancellationRequested();
                long now = Stopwatch.GetTimestamp();
                long remaining = _nextSendTicks - now;
                if (remaining <= 0)
                {
                    _nextSendTicks = now + _minIntervalTicks;
                    return;
                }
                int delayMs = (int)Math.Ceiling(remaining * 1000.0 / Stopwatch.Frequency);
                await Task.Delay(delayMs, ct).ConfigureAwait(false);
            }
        }
        finally { _pacer.Release(); }
    }

    public static async Task<(bool Ok, double MinRttMs, string? Error)> LoopbackSelfTestAsync(CancellationToken ct = default)
    {
        using var session = new IcmpProberSession(sourceIP: null, maxPacketsPerSecond: 100);
        return await CheckLoopbackAsync(session, ct);
    }

    internal static async Task<(bool Ok, double MinRttMs, string? Error)> CheckLoopbackAsync(
        IIcmpSession session, CancellationToken ct)
    {
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        cts.CancelAfter(TimeSpan.FromMilliseconds(2500));

        double? best = null;
        string? lastErr = null;
        for (int i = 0; i < 2; i++)
        {
            var res = await session.ProbeAsync("127.0.0.1", TimeSpan.FromSeconds(1), 128, cts.Token);
            if (res.IsEcho && res.ResponderIP == "127.0.0.1" &&
                res.RttMs is double rtt && double.IsFinite(rtt) && rtt >= 0)
            {
                best = best is null ? rtt : Math.Min(best.Value, rtt);
            }
            else
            {
                lastErr = res.ErrorMessage ?? (res.IsEcho ? "环回应答地址或延迟无效。" : $"ICMP 状态 {res.Status}");
            }
        }

        return best is double okRtt
            ? (true, okRtt, null)
            : (false, 0, lastErr ?? "127.0.0.1 环回 ICMP 自检无响应。");
    }

    public void Dispose()
    {
        lock (_paceLock)
        {
            if (_disposed) return;
            _disposed = true;
            if (_active == 0) _pacer.Dispose();
        }
        try { _lifetime.Cancel(); }
        finally { _lifetime.Dispose(); }
    }
}
