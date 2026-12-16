using System.Collections.Concurrent;
using System.Net;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Native;
using WinNetworkWorkbench.Core.Validation;

namespace WinNetworkWorkbench.Core.Services;

public static class MtrDiagnostics
{
    public static MtrDiagnosis Analyze(IReadOnlyList<MtrHopRow> hops, bool independentEndpointFallback)
    {
        if (independentEndpointFallback)
        {
            return new MtrDiagnosis(
                MtrDiagnosisSeverity.PartialBlind,
                "路径未完全到达终点（已补采目标直连样本）",
                "逐跳发现未确认到达目标主机，已对目标地址独立执行 ICMP 采样；由于中间跳点信息不全，无法准确定位故障位置。",
                null);
        }

        var target = hops.FirstOrDefault(h => h.IsTarget);
        if (hops.Count == 0 || target is null || target.Sent == 0)
        {
            return new MtrDiagnosis(
                MtrDiagnosisSeverity.PartialBlind,
                "证据不足，待核对",
                "当前尚未收集到足够的目标逐跳采样数据，请继续等待采样或检查目标是否屏蔽 ICMP。",
                null);
        }

        if (target.Received == 0)
        {
            return new MtrDiagnosis(
                MtrDiagnosisSeverity.TargetUnreachable,
                "终点无 ICMP 应答",
                $"目标（第 {target.Hop} 跳 {target.Address}）已发送 {target.Sent} 次探测均无应答，建议结合端口检测交叉核对是否禁 Ping 或策略阻断。",
                target.Hop);
        }

        var upToTarget = hops.Where(h => h.Hop <= target.Hop).OrderBy(h => h.Hop).ToList();
        int sampledHops = upToTarget.Count(h => !string.IsNullOrEmpty(h.Address) && h.Sent > 0);
        if (sampledHops < target.Hop)
        {
            return new MtrDiagnosis(
                MtrDiagnosisSeverity.PartialBlind,
                "存在匿名盲区跳点（故障位置待核对）",
                $"终点前共 {target.Hop} 跳中有 {target.Hop - sampledHops} 跳未返回地址（*）；当前终点丢包 {target.LossPercent:F1}%、平均延迟 {target.AvgMs:F1} ms。",
                null);
        }

        double targetLoss = target.LossPercent ?? 0.0;
        if (targetLoss >= 5.0)
        {
            int? suspect = null;
            for (int i = 0; i < upToTarget.Count; i++)
            {
                var h = upToTarget[i];
                if ((h.LossPercent ?? 0) >= 5.0)
                {
                    bool persists = true;
                    double floor = Math.Max(3.0, targetLoss * 0.5);
                    for (int j = i; j < upToTarget.Count; j++)
                    {
                        if ((upToTarget[j].LossPercent ?? 0) < floor)
                        {
                            persists = false;
                            break;
                        }
                    }
                    if (persists)
                    {
                        suspect = h.Hop;
                        break;
                    }
                }
            }

            return new MtrDiagnosis(
                MtrDiagnosisSeverity.PathDegraded,
                suspect is int sh ? $"路径劣化（疑似第 {sh} 跳起持续丢包）" : "路径劣化（终点持续丢包）",
                suspect is int s
                    ? $"自第 {s} 跳起至终点均出现持续丢包（终点丢包 {targetLoss:F1}%），高度疑似链路拥塞或转发异常。"
                    : $"终点丢包率达 {targetLoss:F1}%，建议结合各跳趋势与回程路径核对。",
                suspect);
        }

        // Sustained latency jump across >=3 responding hops
        var responding = upToTarget.Where(h => h.AvgMs is not null).ToList();
        if (responding.Count >= 3)
        {
            for (int i = 1; i < responding.Count; i++)
            {
                double prevAvg = responding[i - 1].AvgMs!.Value;
                double currAvg = responding[i].AvgMs!.Value;
                if (currAvg - prevAvg >= 25.0 && currAvg >= Math.Max(30.0, prevAvg * 2.0))
                {
                    bool sustained = true;
                    for (int j = i; j < responding.Count; j++)
                    {
                        if (responding[j].AvgMs!.Value < currAvg * 0.75)
                        {
                            sustained = false;
                            break;
                        }
                    }
                    if (sustained)
                    {
                        return new MtrDiagnosis(
                            MtrDiagnosisSeverity.PathDegraded,
                            $"路径延迟跃升（第 {responding[i].Hop} 跳起）",
                            $"平均延迟在第 {responding[i].Hop} 跳由 {prevAvg:F1} ms 跃升至 {currAvg:F1} ms 并持续至终点，请核查跨域绕路或链路拥塞。",
                            responding[i].Hop);
                    }
                }
            }
        }

        // Intermediate rate limiting checks when targetLoss < 2.0%
        if (targetLoss < 2.0)
        {
            var intermediate = upToTarget.Where(h => !h.IsTarget).ToList();
            var leaky = intermediate.Where(h => (h.LossPercent ?? 0) >= 2.0).ToList();
            if (leaky.Count == 1 && (leaky[0].LossPercent ?? 0) >= 10.0)
            {
                return new MtrDiagnosis(
                    MtrDiagnosisSeverity.RateLimitedIntermediate,
                    $"第 {leaky[0].Hop} 跳疑似控制面 ICMP 限速",
                    $"第 {leaky[0].Hop} 跳丢包 {leaky[0].LossPercent:F1}%，但终点丢包仅 {targetLoss:F1}%，属于典型的路由器控制面限速，不代表端到端转发丢包。",
                    leaky[0].Hop);
            }
            if (leaky.Count > 1 && leaky.Any(h => (h.LossPercent ?? 0) >= 10.0))
            {
                return new MtrDiagnosis(
                    MtrDiagnosisSeverity.RateLimitedIntermediate,
                    "多个中间跳疑似 ICMP 控制面限速",
                    $"多个中间跳出现高丢包但终点丢包仅 {targetLoss:F1}%，通常为中间设备 ICMP 限速而非数据面故障。",
                    null);
            }

            // Isolated intermediate latency spike
            if (responding.Count >= 3)
            {
                double destAvg = responding[^1].AvgMs!.Value;
                for (int i = 1; i < responding.Count - 1; i++)
                {
                    double prevAvg = responding[i - 1].AvgMs!.Value;
                    double currAvg = responding[i].AvgMs!.Value;
                    double nextAvg = responding[i + 1].AvgMs!.Value;
                    if (currAvg - prevAvg >= 25.0 &&
                        currAvg >= Math.Max(30.0, prevAvg * 2.0) &&
                        nextAvg <= currAvg * 0.65 &&
                        destAvg <= currAvg * 0.65)
                    {
                        return new MtrDiagnosis(
                            MtrDiagnosisSeverity.RateLimitedIntermediate,
                            $"第 {responding[i].Hop} 跳疑似孤立应答抖动/限速",
                            $"第 {responding[i].Hop} 跳延迟尖峰（{currAvg:F1} ms）未传递至后续跳点与终点（{destAvg:F1} ms），属于节点本地 ICMP 处理优先级低所致。",
                            responding[i].Hop);
                    }
                }
            }
        }

        return new MtrDiagnosis(
            MtrDiagnosisSeverity.Healthy,
            "路径平稳正常",
            $"已到达目标（第 {target.Hop} 跳），终点丢包 {targetLoss:F1}%，平均延迟 {target.AvgMs:F1} ms。",
            null);
    }
}

public sealed class MtrEngine : IDisposable
{
    private sealed class MutableHop
    {
        public int Hop { get; init; }
        public string? Address { get; set; }
        public string? Hostname { get; set; }
        public bool IsTarget { get; set; }
        public double? DiscoveryMs { get; set; }
        public RollingStatsAccumulator Stats { get; } = new(1000);
    }

    private readonly object _sync = new();
    private readonly IAdapterInventory _inventory;
    private readonly ConcurrentDictionary<string, string> _ptrCache = new(StringComparer.Ordinal);
    private readonly List<MutableHop> _hops = [];
    private CancellationTokenSource? _runCts;
    private CancellationTokenSource? _clashCts;

    private bool _running;
    private string _phase = "就绪";
    private string _targetInput = "";
    private string? _resolvedIP;
    private string? _selectedInterface;
    private string? _effectiveDevice;
    private string? _estimatedDevice;
    private int _currentRound;
    private int? _roundLimit = 100;
    private bool _resolvePtr;
    private MtrDiagnosis? _diagnosis;
    private ClashRouteEvidence? _clashEvidence;
    private bool _clashChecking;
    private string? _clashError;
    private string? _errorMessage;
    private bool _independentEndpointFallback;

    public event Action<MtrStateSnapshot>? StateChanged;

    public MtrEngine(IAdapterInventory inventory)
    {
        _inventory = inventory;
    }

    public bool IsRunning { get { lock (_sync) return _running; } }
    public string? SelectedInterface { get { lock (_sync) return _selectedInterface; } }

    public MtrStateSnapshot GetSnapshot()
    {
        lock (_sync) return BuildSnapshotLocked();
    }

    public void UpdateOptions(string? selectedInterface = null, bool updateInterface = false, bool? resolvePtr = null, int? roundLimit = null, bool updateRoundLimit = false)
    {
        bool triggerPtr = false;
        lock (_sync)
        {
            if (updateInterface)
                _selectedInterface = string.IsNullOrWhiteSpace(selectedInterface) ? null : selectedInterface.Trim();
            if (resolvePtr is bool ptr)
            {
                _resolvePtr = ptr;
                if (ptr) triggerPtr = true;
            }
            if (updateRoundLimit)
                _roundLimit = roundLimit;
            NotifyLocked();
        }
        if (triggerPtr) ResolveExistingHopsPtr();
    }

    public void Clear()
    {
        Stop();
        lock (_sync)
        {
            _hops.Clear();
            _effectiveDevice = _estimatedDevice = null;
            _targetInput = "";
            _resolvedIP = null;
            _currentRound = 0;
            _diagnosis = null;
            _errorMessage = null;
            _clashEvidence = null;
            _clashError = null;
            _phase = "就绪";
            _independentEndpointFallback = false;
            NotifyLocked();
        }
    }

    public void Start(string targetRaw, int? roundLimit)
    {
        Clear();
        var (norm, err) = TargetValidator.ValidateHostOrIP(targetRaw);
        if (norm is null)
        {
            lock (_sync)
            {
                _errorMessage = err ?? "请输入有效的 IPv4 或域名。";
                NotifyLocked();
            }
            return;
        }

        if (roundLimit is int rl && (rl < 1 || rl > 1000))
        {
            lock (_sync)
            {
                _errorMessage = "自定义轮次必须在 1 至 1000 之间。";
                NotifyLocked();
            }
            return;
        }

        CancellationToken token;
        lock (_sync)
        {
            _running = true;
            _targetInput = norm;
            _roundLimit = roundLimit;
            _resolvedIP = null;
            _hops.Clear();
            _currentRound = 0;
            _diagnosis = null;
            _errorMessage = null;
            _independentEndpointFallback = false;
            _phase = "正在解析目标…";
            _runCts = new CancellationTokenSource();
            token = _runCts.Token;
            NotifyLocked();
        }

        _ = Task.Run(() => RunTwoPhaseTraceAsync(norm, roundLimit, token));
    }

    public void Stop()
    {
        CancellationTokenSource? cts;
        lock (_sync)
        {
            cts = _runCts;
            _runCts = null;
            if (_running)
            {
                _running = false;
                _phase = "已停止";
                NotifyLocked();
            }
        }
        try { cts?.Cancel(); cts?.Dispose(); } catch { }
    }

    public async Task CheckClashAsync(string domainRaw)
    {
        CancellationTokenSource cts;
        lock (_sync)
        {
            _clashCts?.Cancel();
            _clashCts?.Dispose();
            cts = new CancellationTokenSource();
            _clashCts = cts;
            _clashChecking = true;
            _clashError = null;
            _clashEvidence = null;
            NotifyLocked();
        }

        try
        {
            var evidence = await ClashRouteChecker.CheckDomainAsync(domainRaw, cts.Token);
            lock (_sync)
            {
                _clashEvidence = evidence;
                _clashChecking = false;
                NotifyLocked();
            }
        }
        catch (OperationCanceledException)
        {
            lock (_sync)
            {
                _clashChecking = false;
                NotifyLocked();
            }
        }
        catch (Exception ex)
        {
            lock (_sync)
            {
                _clashError = ex.Message;
                _clashChecking = false;
                NotifyLocked();
            }
        }
    }

    /// <summary>
    /// Reusable unprivileged hop discovery via Windows IcmpSendEcho2Ex (TTL 1..30) with optional source IP binding.
    /// </summary>
    public static async Task<(IReadOnlyList<MtrHopRow> Hops, bool ReachedTarget)> DiscoverHopsAsync(
        string targetIP,
        string? sourceIP,
        int maxHops,
        Action<MtrHopRow>? onHop,
        CancellationToken ct)
    {
        using var prober = new IcmpProberSession(sourceIP, maxPacketsPerSecond: 100);
        var discovered = new List<MtrHopRow>();
        bool reached = false;
        int consecutiveTimeouts = 0;

        for (int ttl = 1; ttl <= maxHops; ttl++)
        {
            ct.ThrowIfCancellationRequested();
            var outcome = await prober.ProbeAsync(targetIP, TimeSpan.FromSeconds(1), (byte)ttl, ct);

            string? addr = outcome.ResponderIP;
            bool isTarget = outcome.Succeeded || (addr is not null && string.Equals(addr, targetIP, StringComparison.Ordinal));
            double? discMs = (outcome.Succeeded || outcome.Status == IcmpReplyStatus.TtlExpiredTransit) ? outcome.RttMs : null;

            if (addr is null) consecutiveTimeouts++;
            else consecutiveTimeouts = 0;

            var row = new MtrHopRow(
                Hop: ttl,
                Address: addr,
                Hostname: null,
                ScopeLabel: addr is not null ? IPv4Scope.Classify(addr) : null,
                IsTarget: isTarget,
                DiscoveryMs: discMs,
                Sent: 0,
                Received: 0,
                LossPercent: null,
                LastMs: null,
                AvgMs: null,
                BestMs: null,
                WorstMs: null,
                StdDevMs: null);

            discovered.Add(row);
            onHop?.Invoke(row);

            if (isTarget)
            {
                reached = true;
                break;
            }

            // Stop early if 6 consecutive final hops are blank after passing hop 12
            if (ttl >= 12 && consecutiveTimeouts >= 6)
            {
                break;
            }

            await Task.Delay(50, ct);
        }

        // Trim trailing all-blank hops if target was never reached, keeping up to 3 trailing blanks for visibility
        if (!reached && discovered.Count > 3)
        {
            int lastResponded = discovered.FindLastIndex(h => h.Address is not null);
            int keep = Math.Max(Math.Min(discovered.Count, 5), lastResponded + 2);
            if (keep < discovered.Count)
                discovered.RemoveRange(keep, discovered.Count - keep);
        }

        return (discovered, reached);
    }

    private async Task RunTwoPhaseTraceAsync(string target, int? roundLimit, CancellationToken ct)
    {
        try
        {
            var (ip, err) = await TargetValidator.ResolveIPv4Async(target, ct);
            if (ip is null)
            {
                lock (_sync)
                {
                    if (_runCts?.Token != ct) return;
                    _errorMessage = err ?? "无法解析目标 IPv4 地址。";
                    _running = false;
                    _phase = "解析失败";
                    NotifyLocked();
                }
                return;
            }

            string? iface;
            string? sourceIp;
            string? estDevice;
            lock (_sync)
            {
                if (_runCts?.Token != ct) return;
                _resolvedIP = ip;
                iface = _selectedInterface;
                sourceIp = WindowsAdapterInventory.ResolveSourceIPForInterface(_inventory, iface);
                estDevice = iface is null ? _inventory.EstimateOutboundInterface(ip) : null;
                _effectiveDevice = iface ?? estDevice;
                _estimatedDevice = estDevice;
                _phase = "阶段 1/2：逐跳路径发现中…";
                NotifyLocked();
            }

            if (iface is not null && sourceIp is null)
            {
                lock (_sync)
                {
                    if (_runCts?.Token != ct) return;
                    _errorMessage = $"所选出接口「{iface}」当前无可用运行 IPv4，请重新选择接口或切换系统自动选路。";
                    _running = false;
                    _phase = "接口不可用";
                    NotifyLocked();
                }
                return;
            }

            var (_, reached) = await DiscoverHopsAsync(ip, sourceIp, 30, hopRow =>
            {
                lock (_sync)
                {
                    if (_runCts?.Token != ct) return;
                    var mh = new MutableHop
                    {
                        Hop = hopRow.Hop,
                        Address = hopRow.Address,
                        IsTarget = hopRow.IsTarget,
                        DiscoveryMs = hopRow.DiscoveryMs,
                        Hostname = hopRow.Address is not null && _ptrCache.TryGetValue(hopRow.Address, out var cached) ? cached : null
                    };
                    _hops.Add(mh);
                    NotifyLocked();
                }
                if (_resolvePtr && hopRow.Address is not null)
                    QueuePtrLookup(hopRow.Address);
            }, ct);

            // If target was not reached in Phase 1, add an independent target endpoint row for direct ICMP sampling
            bool independentFallback = !reached;
            if (independentFallback)
            {
                lock (_sync)
                {
                    if (_runCts?.Token != ct) return;
                    _independentEndpointFallback = true;
                    _hops.Add(new MutableHop
                    {
                        Hop = _hops.Count + 1,
                        Address = ip,
                        IsTarget = true,
                        DiscoveryMs = null
                    });
                    NotifyLocked();
                }
                if (_resolvePtr) QueuePtrLookup(ip);
            }

            lock (_sync)
            {
                if (_runCts?.Token != ct) return;
                _phase = "阶段 2/2：并发逐跳采样中…";
                NotifyLocked();
            }

            using var prober = new IcmpProberSession(sourceIp, maxPacketsPerSecond: 100);
            int round = 0;
            while (!ct.IsCancellationRequested && (roundLimit is null || round < roundLimit.Value))
            {
                round++;
                List<(int Hop, string Addr, bool IsTarget)> targets;
                lock (_sync)
                {
                    if (_runCts?.Token != ct) return;
                    _currentRound = round;
                    targets = _hops
                        .Where(h => !string.IsNullOrEmpty(h.Address))
                        .Select(h => (h.Hop, h.Address!, h.IsTarget))
                        .ToList();
                }

                var roundResults = new ConcurrentBag<(int Hop, double? Rtt)>();
                var tasks = targets.Select(t => Task.Run(async () =>
                {
                    var res = await prober.ProbeAsync(t.Addr, TimeSpan.FromMilliseconds(900), 128, ct);
                    bool match = res.Succeeded && (!t.IsTarget || string.Equals(res.ResponderIP, t.Addr, StringComparison.Ordinal));
                    roundResults.Add((t.Hop, match ? res.RttMs : null));
                }, ct));

                await Task.WhenAll(tasks);

                var nowUtc = DateTimeOffset.UtcNow;
                lock (_sync)
                {
                    if (_runCts?.Token != ct) return;
                    foreach (var rr in roundResults)
                    {
                        var mh = _hops.FirstOrDefault(h => h.Hop == rr.Hop);
                        mh?.Stats.Record(rr.Rtt, nowUtc);
                    }
                    _diagnosis = MtrDiagnostics.Analyze(BuildHopRowsLocked(), _independentEndpointFallback);
                    NotifyLocked();
                }

                if (roundLimit is null || round < roundLimit.Value)
                {
                    await Task.Delay(1000, ct);
                }
            }

            lock (_sync)
            {
                if (_runCts?.Token != ct) return;
                _running = false;
                _phase = "已完成";
                _diagnosis = MtrDiagnostics.Analyze(BuildHopRowsLocked(), _independentEndpointFallback);
                NotifyLocked();
            }
        }
        catch (OperationCanceledException)
        {
            lock (_sync)
            {
                if (_runCts?.Token != ct) return;
                _running = false;
                _phase = "已停止";
                if (_hops.Count > 0)
                    _diagnosis = MtrDiagnostics.Analyze(BuildHopRowsLocked(), _independentEndpointFallback);
                NotifyLocked();
            }
        }
        catch (Exception ex)
        {
            lock (_sync)
            {
                if (_runCts?.Token != ct) return;
                _running = false;
                _phase = "执行失败";
                _errorMessage = ex.Message;
                NotifyLocked();
            }
        }
    }

    private void ResolveExistingHopsPtr()
    {
        List<string> addrs;
        lock (_sync)
        {
            addrs = _hops.Where(h => !string.IsNullOrEmpty(h.Address)).Select(h => h.Address!).Distinct().ToList();
        }
        foreach (var a in addrs) QueuePtrLookup(a);
    }

    private void QueuePtrLookup(string ip)
    {
        if (_ptrCache.TryGetValue(ip, out var cached))
        {
            ApplyPtr(ip, cached);
            return;
        }

        _ = Task.Run(async () =>
        {
            try
            {
                var entry = await Dns.GetHostEntryAsync(ip);
                if (!string.IsNullOrWhiteSpace(entry.HostName) && !string.Equals(entry.HostName, ip, StringComparison.Ordinal))
                {
                    _ptrCache[ip] = entry.HostName;
                    ApplyPtr(ip, entry.HostName);
                }
            }
            catch
            {
                // No PTR record
            }
        });
    }

    private void ApplyPtr(string ip, string host)
    {
        lock (_sync)
        {
            bool changed = false;
            foreach (var h in _hops)
            {
                if (string.Equals(h.Address, ip, StringComparison.Ordinal) && h.Hostname != host)
                {
                    h.Hostname = host;
                    changed = true;
                }
            }
            if (changed) NotifyLocked();
        }
    }

    private List<MtrHopRow> BuildHopRowsLocked() =>
        _hops.Select(h =>
        {
            var st = h.Stats.Snapshot();
            return new MtrHopRow(
                Hop: h.Hop,
                Address: h.Address,
                Hostname: h.Hostname,
                ScopeLabel: h.Address is not null ? IPv4Scope.Classify(h.Address) : null,
                IsTarget: h.IsTarget,
                DiscoveryMs: h.DiscoveryMs,
                Sent: st.Sent,
                Received: st.Received,
                LossPercent: st.Sent > 0 ? Math.Round(st.LossPercent, 1) : null,
                LastMs: st.LastMs,
                AvgMs: st.AvgMs,
                BestMs: st.MinMs,
                WorstMs: st.MaxMs,
                StdDevMs: st.StdDevMs);
        }).ToList();

    private void NotifyLocked() => StateChanged?.Invoke(BuildSnapshotLocked());

    private MtrStateSnapshot BuildSnapshotLocked()
    {
        var ipOrTarget = _resolvedIP ?? _targetInput;
        var eqCmd = string.IsNullOrEmpty(ipOrTarget)
            ? ""
            : _selectedInterface is not null
                ? $"tracert -d -h 30 -w 1000 {ipOrTarget}  # 注：本工具使用 IcmpSendEcho2Ex 绑定出接口「{_selectedInterface}」逐跳发现"
                : $"tracert -d -h 30 -w 1000 {ipOrTarget}";

        return new MtrStateSnapshot(
            Running: _running,
            Phase: _phase,
            TargetInput: _targetInput,
            ResolvedIP: _resolvedIP,
            SelectedInterface: _selectedInterface,
            EffectiveDevice: _effectiveDevice,
            EstimatedDevice: _estimatedDevice,
            EngineMode: "原生免管理员双阶段（IcmpSendEcho2Ex）",
            CurrentRound: _currentRound,
            RoundLimit: _roundLimit,
            ResolvePtr: _resolvePtr,
            Hops: BuildHopRowsLocked(),
            Diagnosis: _diagnosis,
            ClashEvidence: _clashEvidence,
            ClashChecking: _clashChecking,
            ClashError: _clashError,
            ErrorMessage: _errorMessage,
            EquivalentCommand: eqCmd,
            IndependentEndpointFallback: _independentEndpointFallback);
    }

    public void Dispose()
    {
        Stop();
        try { _clashCts?.Cancel(); _clashCts?.Dispose(); } catch { }
    }
}
