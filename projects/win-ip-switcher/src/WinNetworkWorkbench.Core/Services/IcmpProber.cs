using System.Diagnostics;
using WinNetworkWorkbench.Core.Native;

namespace WinNetworkWorkbench.Core.Services;

public sealed record IcmpProbeOutcome(
    bool Succeeded,
    double? RttMs,
    string? ResponderIP,
    IcmpReplyStatus Status,
    string? ErrorMessage,
    long SentTimestampTicks);

/// <summary>
/// High-concurrency, rate-paced unprivileged Windows ICMP prober built on IcmpSendEcho2Ex.
/// Supports optional source IPv4 binding and custom TTL (1..255).
/// </summary>
public sealed class IcmpProberSession : IDisposable
{
    private readonly string? _sourceIP;
    private readonly long _minIntervalTicks;
    private readonly object _paceLock = new();
    private long _nextSendTicks;
    private bool _disposed;

    public IcmpProberSession(string? sourceIP = null, int maxPacketsPerSecond = 100)
    {
        _sourceIP = string.IsNullOrWhiteSpace(sourceIP) ? null : sourceIP.Trim();
        int pps = Math.Max(1, maxPacketsPerSecond);
        _minIntervalTicks = Math.Max(1, Stopwatch.Frequency / pps);
        _nextSendTicks = Stopwatch.GetTimestamp();
    }

    public long SampleBoundary()
    {
        lock (_paceLock)
        {
            return Stopwatch.GetTimestamp();
        }
    }

    public async Task<IcmpProbeOutcome> ProbeAsync(
        string destinationIP,
        TimeSpan timeout,
        byte ttl = 128,
        CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ct.ThrowIfCancellationRequested();

        long reservedTicks = await PaceAsync(ct);

        return await Task.Run(() =>
        {
            ct.ThrowIfCancellationRequested();
            long sentTicks = Stopwatch.GetTimestamp();
            var reply = IpHelperNative.SendIcmpEcho(
                destinationIP: destinationIP,
                sourceIP: _sourceIP,
                timeoutMs: (int)Math.Clamp(timeout.TotalMilliseconds, 100, 10000),
                ttl: ttl);

            if (reply.Status == IcmpReplyStatus.NoResources)
            {
                Thread.Sleep(15);
                if (!ct.IsCancellationRequested)
                {
                    sentTicks = Stopwatch.GetTimestamp();
                    reply = IpHelperNative.SendIcmpEcho(
                        destinationIP: destinationIP,
                        sourceIP: _sourceIP,
                        timeoutMs: (int)Math.Clamp(timeout.TotalMilliseconds, 100, 10000),
                        ttl: ttl);
                }
            }

            if (reply.Succeeded)
            {
                return new IcmpProbeOutcome(true, reply.RttMs, reply.ResponderIP, reply.Status, null, Math.Min(reservedTicks, sentTicks));
            }

            if (reply.Status == IcmpReplyStatus.TtlExpiredTransit)
            {
                return new IcmpProbeOutcome(false, reply.RttMs, reply.ResponderIP, reply.Status, null, Math.Min(reservedTicks, sentTicks));
            }

            string? err = reply.Status == IcmpReplyStatus.ReqTimedOut
                ? null
                : $"ICMP 状态 {reply.Status} (Win32={reply.Win32Error})";
            return new IcmpProbeOutcome(false, null, reply.ResponderIP, reply.Status, err, Math.Min(reservedTicks, sentTicks));
        }, ct);
    }

    private async Task<long> PaceAsync(CancellationToken ct)
    {
        long delayTicks;
        long reserved;
        lock (_paceLock)
        {
            long now = Stopwatch.GetTimestamp();
            if (now >= _nextSendTicks)
            {
                reserved = now;
                _nextSendTicks = now + _minIntervalTicks;
                delayTicks = 0;
            }
            else
            {
                reserved = _nextSendTicks;
                delayTicks = _nextSendTicks - now;
                _nextSendTicks += _minIntervalTicks;
            }
        }

        if (delayTicks > 0)
        {
            int delayMs = (int)Math.Ceiling(delayTicks * 1000.0 / Stopwatch.Frequency);
            if (delayMs > 0)
            {
                await Task.Delay(delayMs, ct);
            }
        }
        return reserved;
    }

    public static async Task<(bool Ok, double MinRttMs, string? Error)> LoopbackSelfTestAsync(CancellationToken ct = default)
    {
        using var session = new IcmpProberSession(sourceIP: null, maxPacketsPerSecond: 100);
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        cts.CancelAfter(TimeSpan.FromMilliseconds(2500));

        double? best = null;
        string? lastErr = null;
        for (int i = 0; i < 2; i++)
        {
            var res = await session.ProbeAsync("127.0.0.1", TimeSpan.FromSeconds(1), 128, cts.Token);
            if (res.Succeeded && res.RttMs is double rtt && rtt > 0)
            {
                best = best is null ? rtt : Math.Min(best.Value, rtt);
            }
            else
            {
                lastErr = res.ErrorMessage ?? $"Status={res.Status}";
            }
        }

        return best is double okRtt
            ? (true, okRtt, null)
            : (false, 0, lastErr ?? "127.0.0.1 环回 ICMP 自检无响应。");
    }

    public void Dispose() => _disposed = true;
}
