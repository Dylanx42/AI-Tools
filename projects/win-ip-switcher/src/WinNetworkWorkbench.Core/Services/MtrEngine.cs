using System.Diagnostics;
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
                "逐跳发现未确认到达终点",
                "目标为独立补采（实际跳数未知），无法据此定位故障位置。",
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
            // 同一终点可能先返回 TTL 耗尽。各行随后独立采样，不能忽略同址的成功应答。
            if (!string.IsNullOrEmpty(target.Address) && hops.Any(h => !h.IsTarget
                && h.Hop < target.Hop && h.Address == target.Address && h.Received > 0))
            {
                return new MtrDiagnosis(
                    MtrDiagnosisSeverity.PartialBlind,
                    "同一终点的采样不一致",
                    "终点行未收到应答，但同址的其他行收到过应答。请保留逐行统计并复核。",
                    null);
            }
            return new MtrDiagnosis(
                MtrDiagnosisSeverity.TargetUnreachable,
                "终点无 ICMP 应答",
                $"目标（第 {target.Hop} 跳 {target.Address}）已发送 {target.Sent} 次探测均无应答，建议结合端口检测交叉核对是否禁 Ping 或策略阻断。",
                null);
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

        // 同址的 TTL 耗尽记录保留在逐跳统计中，但不能作为独立的上游证据或延迟基线。
        bool repeatedTarget = upToTarget.RemoveAll(h => !h.IsTarget && h.Address == target.Address) > 0;
        double targetLoss = target.LossPercent ?? 0.0;
        if (targetLoss >= 5.0)
        {
            int? suspect = null;
            for (int i = 0; i < upToTarget.Count - 1; i++)
            {
                var h = upToTarget[i];
                if (h.Hop < target.Hop && (h.LossPercent ?? 0) >= 5.0)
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
                suspect.HasValue ? MtrDiagnosisSeverity.PathDegraded : MtrDiagnosisSeverity.PartialBlind,
                suspect is int sh ? $"第 {sh} 跳起多个地址出现丢包" : "终点丢包，位置待核对",
                suspect is int s
                    ? $"第 {s} 跳至终点的地址均有丢包（终点 {targetLoss:F1}%）。各地址独立采样，转发路径可能不同，故障位置待核对。"
                    : $"终点丢包率为 {targetLoss:F1}%，缺少后续跳点佐证，请核对终点应答策略与回程路径。",
                suspect);
        }

        // 第二阶段分别探测各地址。只有终点也响应时，才能比较延迟是否持续到终点。
        if (target.AvgMs is null)
            return new MtrDiagnosis(MtrDiagnosisSeverity.PartialBlind,
                "终点延迟待核对", "缺少终点平均延迟，无法判断延迟升高是否持续到终点。", null);
        var responding = upToTarget.Where(h => h.Received > 0 && h.AvgMs is not null).ToList();
        if (responding.Count >= 2 && responding[^1].IsTarget)
        {
            for (int i = 1; i < responding.Count; i++)
            {
                double prevAvg = responding[i - 1].AvgMs!.Value;
                double currAvg = responding[i].AvgMs!.Value;
                if (currAvg - prevAvg >= 25.0 && currAvg >= Math.Max(30.0, prevAvg * 2.0))
                {
                    if (responding[i].IsTarget)
                        return new MtrDiagnosis(
                            MtrDiagnosisSeverity.PartialBlind,
                            "终点延迟升高，位置待核对",
                            $"终点平均延迟 {currAvg:F1} ms，上一响应地址为 {prevAvg:F1} ms。缺少后续跳点佐证，请核对终点负载与回程路径。",
                            null);
                    if (responding[i].Hop >= target.Hop) continue;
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
                            $"第 {responding[i].Hop} 跳起多个地址延迟升高",
                            $"第 {responding[i].Hop} 跳平均延迟由 {prevAvg:F1} ms 升至 {currAvg:F1} ms，后续响应地址也偏高。各地址独立采样，转发路径可能不同，故障位置待核对。",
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
                    $"第 {leaky[0].Hop} 跳丢包 {leaky[0].LossPercent:F1}%，终点丢包 {targetLoss:F1}%，请核对该节点的 ICMP 应答策略。",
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
            if (responding.Count >= 3 && responding[^1].IsTarget)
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
                            $"第 {responding[i].Hop} 跳延迟偏高（{currAvg:F1} ms），后续跳点与终点（{destAvg:F1} ms）未见相同升幅，请核对节点应答策略。",
                            responding[i].Hop);
                    }
                }
            }
        }

        if (repeatedTarget)
            return new MtrDiagnosis(MtrDiagnosisSeverity.PartialBlind,
                "终点地址重复出现，路径待核对",
                $"终点前有跳点与终点地址相同，无法独立判断该跳状态。终点丢包 {targetLoss:F1}%，平均延迟 {target.AvgMs:F1} ms。",
                null);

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

    private sealed class TraceRun
    {
        public ProbeRun Lifetime { get; } = new();
        public HashSet<string> Pending { get; } = new(StringComparer.Ordinal);
        public List<Task> Lookups { get; } = [];
        public int PtrVersion { get; set; }
    }

    private readonly object _sync = new();
    private readonly IAdapterInventory _inventory;
    private readonly ProbeServices _probes;
    private readonly SnapshotPublisher<MtrStateSnapshot> _publisher = new();
    private readonly List<MutableHop> _hops = [];
    private TraceRun? _run;
    private bool _disposed;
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
    private string? _errorMessage;
    private bool _independentEndpointFallback;

    public event Action<MtrStateSnapshot>? StateChanged;
    internal Task Completion { get; private set; } = Task.CompletedTask;

    public MtrEngine(IAdapterInventory inventory) : this(inventory, ProbeServices.Windows) { }

    internal MtrEngine(IAdapterInventory inventory, ProbeServices probes)
    {
        _inventory = inventory;
        _probes = probes;
    }

    public bool IsRunning { get { lock (_sync) return _run is not null; } }
    public string? SelectedInterface { get { lock (_sync) return _selectedInterface; } }

    public MtrStateSnapshot GetSnapshot()
    {
        lock (_sync) return BuildSnapshotLocked();
    }

    public void UpdateOptions(string? selectedInterface = null, bool updateInterface = false, bool? resolvePtr = null, int? roundLimit = null, bool updateRoundLimit = false)
    {
        lock (_sync)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            if (updateInterface)
            {
                var next = string.IsNullOrWhiteSpace(selectedInterface) ? null : selectedInterface.Trim();
                if (!string.Equals(_selectedInterface, next, StringComparison.OrdinalIgnoreCase))
                {
                    ResetLocked();
                    _selectedInterface = next;
                }
            }
            if (resolvePtr is bool ptr && _resolvePtr != ptr)
            {
                _resolvePtr = ptr;
                if (_run is not null) _run.PtrVersion++;
                foreach (var hop in _hops)
                {
                    if (!ptr) hop.Hostname = null;
                    else if (_run is { } run) QueuePtrLocked(run, hop.Address);
                }
            }
            if (updateRoundLimit && _run is null)
                _roundLimit = roundLimit;
            NotifyLocked();
        }
    }

    private void CancelRunLocked()
    {
        _run?.Lifetime.Cancel();
        _run = null;
    }

    private void ResetLocked()
    {
        CancelRunLocked();
        _hops.Clear();
        _effectiveDevice = _estimatedDevice = null;
        _targetInput = "";
        _resolvedIP = null;
        _currentRound = 0;
        _diagnosis = null;
        _errorMessage = null;
        _phase = "就绪";
        _independentEndpointFallback = false;
    }

    public void Clear()
    {
        lock (_sync)
        {
            ResetLocked();
            NotifyLocked();
        }
    }

    public void Start(string targetRaw, int? roundLimit)
    {
        var (norm, err) = TargetValidator.ValidateHostOrIP(targetRaw);
        lock (_sync)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            ResetLocked();
            if (norm is null || roundLimit is < 1 or > 1000)
            {
                _phase = "输入无效";
                _errorMessage = norm is null ? err ?? "请输入有效的 IPv4 或域名。" : "自定义轮次必须在 1 至 1000 之间。";
            }
            else
            {
                _targetInput = norm;
                _roundLimit = roundLimit;
                _phase = "正在解析目标…";
                var run = _run = new TraceRun();
                var iface = _selectedInterface;
                Completion = Task.Run(() => RunTwoPhaseTraceAsync(run, norm, iface, roundLimit));
            }
            NotifyLocked();
        }
    }

    public void Stop()
    {
        lock (_sync)
        {
            if (_run is null) return;
            ResetLocked();
            _phase = "已停止";
            NotifyLocked();
        }
    }

    /// <summary>撤销采样和反向解析的写入资格，保留已发布的路径、完整轮次和诊断。</summary>
    public void StopPreservingResults()
    {
        lock (_sync)
        {
            if (_run is null) return;
            CancelRunLocked();
            _phase = "已停止，已保留追踪结果";
            NotifyLocked();
        }
    }

    /// <summary>
    /// 使用 Windows ICMP 逐跳发现，最多 30 跳。
    /// </summary>
    public static async Task<(IReadOnlyList<MtrHopRow> Hops, bool ReachedTarget)> DiscoverHopsAsync(
        string targetIP,
        string? sourceIP,
        int maxHops,
        Action<MtrHopRow>? onHop,
        CancellationToken ct)
    {
        using var prober = ProbeServices.Windows.Open(sourceIP);
        return await DiscoverHopsAsync(prober, targetIP, maxHops, onHop, ct);
    }

    private static async Task<(IReadOnlyList<MtrHopRow> Hops, bool ReachedTarget)> DiscoverHopsAsync(
        IIcmpSession prober, string targetIP, int maxHops, Action<MtrHopRow>? onHop, CancellationToken ct)
    {
        var discovered = new List<MtrHopRow>();
        bool reached = false;
        int consecutiveTimeouts = 0;

        for (int ttl = 1; ttl <= Math.Min(maxHops, 30); ttl++)
        {
            ct.ThrowIfCancellationRequested();
            var outcome = await prober.ProbeAsync(targetIP, TimeSpan.FromSeconds(1), (byte)ttl, ct);

            ct.ThrowIfCancellationRequested();
            string? addr = outcome.ResponderIP;
            if (outcome.Succeeded && addr != targetIP)
                throw new InvalidOperationException("应答地址与追踪目标不一致。");
            if (outcome.ErrorMessage is { } error)
                throw new InvalidOperationException(error);
            bool isTarget = outcome.IsEcho && addr == targetIP;
            if (!isTarget && outcome.Status != IcmpReplyStatus.TtlExpiredTransit) addr = null;
            double? discMs = addr is null ? null : outcome.RttMs;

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

    private async Task RunTwoPhaseTraceAsync(TraceRun run, string target, string? iface, int? roundLimit)
    {
        await using var lifetime = run.Lifetime;
        var ct = lifetime.Token;
        string failurePhase = "解析失败";
        try
        {
            ct.ThrowIfCancellationRequested();
            var (ip, err) = await _probes.Resolve(target, ct);
            ct.ThrowIfCancellationRequested();
            if (ip is null) throw new InvalidOperationException(err ?? "无法解析目标 IPv4 地址。");

            failurePhase = "接口不可用";
            var sourceIp = WindowsAdapterInventory.ResolveSourceIPForInterface(_inventory, iface);
            if (iface is not null && string.IsNullOrWhiteSpace(sourceIp))
                throw new InvalidOperationException($"所选出接口「{iface}」当前无可用运行 IPv4，请重新选择接口。");
            var estimated = iface is null ? _inventory.EstimateOutboundInterface(ip) : null;
            lock (_sync)
            {
                if (_run != run) return;
                _resolvedIP = ip;
                _effectiveDevice = iface ?? estimated;
                _estimatedDevice = estimated;
                _phase = "阶段 1/2：逐跳路径发现中…";
                NotifyLocked();
            }

            failurePhase = "执行失败";
            ct.ThrowIfCancellationRequested();
            using var prober = _probes.Open(sourceIp);
            var (discovered, reached) = await DiscoverHopsAsync(prober, ip, 30, row =>
            {
                lock (_sync)
                {
                    if (_run != run) return;
                    AddHopLocked(run, row.Address, row.IsTarget, row.DiscoveryMs);
                    NotifyLocked();
                }
            }, ct);

            lock (_sync)
            {
                if (_run != run) return;
                if (_hops.Count > discovered.Count)
                    _hops.RemoveRange(discovered.Count, _hops.Count - discovered.Count);
                _independentEndpointFallback = !reached;
                if (!reached) AddHopLocked(run, ip, true, null);
                _phase = "阶段 2/2：并发逐跳采样中…";
                NotifyLocked();
            }

            for (int round = 1; roundLimit is null || round <= roundLimit.Value; round++)
            {
                MutableHop[] targets;
                lock (_sync)
                {
                    if (_run != run) return;
                    targets = _hops.Where(h => h.Address is not null).ToArray();
                }
                var samples = await Task.WhenAll(targets.Select(async hop =>
                {
                    ct.ThrowIfCancellationRequested();
                    var res = await prober.ProbeAsync(hop.Address!, TimeSpan.FromMilliseconds(900), 128, ct);
                    if (res.IsLocalFailure)
                        throw new InvalidOperationException(res.ErrorMessage ?? "本地 ICMP 采样失败。");
                    return res.IsEcho && res.ResponderIP == hop.Address ? res.RttMs : null;
                }));

                lock (_sync)
                {
                    if (_run != run) return;
                    _currentRound = round;
                    var now = DateTimeOffset.UtcNow;
                    for (int i = 0; i < targets.Length; i++)
                        targets[i].Stats.Record(samples[i], now);
                    _diagnosis = MtrDiagnostics.Analyze(BuildHopRowsLocked(), _independentEndpointFallback);
                    NotifyLocked();
                }
                if (roundLimit is null || round < roundLimit.Value) await Task.Delay(1000, ct);
            }

            lock (_sync)
            {
                if (_run != run) return;
                _run = null;
                _phase = "已完成";
                NotifyLocked();
            }
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        catch (Exception ex)
        {
            lock (_sync)
            {
                if (_run != run) return;
                if (_currentRound > 0)
                {
                    // 整轮采样成功后才写入统计，失败轮无需回滚。
                    CancelRunLocked();
                    _phase = "采样失败，已停止";
                    _errorMessage = $"{_phase}，已保留前 {_currentRound} 轮结果。{ex.Message}";
                }
                else
                {
                    ResetLocked();
                    _phase = failurePhase;
                    _errorMessage = ex.Message;
                }
                NotifyLocked();
            }
        }
        finally
        {
            // 退出后不再接受新查询，旧查询即便忽略取消也不能回写。
            lock (_sync) lifetime.Cancel();
            await Task.WhenAll(run.Lookups);
        }
    }

    private void AddHopLocked(TraceRun run, string? address, bool isTarget, double? discoveryMs)
    {
        var hop = new MutableHop
        {
            Hop = _hops.Count + 1,
            Address = address,
            IsTarget = isTarget,
            DiscoveryMs = discoveryMs,
            Hostname = _hops.FirstOrDefault(h => h.Address == address)?.Hostname
        };
        _hops.Add(hop);
        if (hop.Hostname is null) QueuePtrLocked(run, address);
    }

    private void QueuePtrLocked(TraceRun run, string? ip)
    {
        if (!_resolvePtr || ip is null || !run.Pending.Add(ip)) return;
        int version = run.PtrVersion;
        run.Lookups.RemoveAll(t => t.IsCompletedSuccessfully);
        run.Lookups.Add(Task.Run(async () =>
        {
            var ct = run.Lifetime.Token;
            try
            {
                ct.ThrowIfCancellationRequested();
                var name = await _probes.Reverse(ip, ct);
                lock (_sync)
                {
                    if (_run != run || !_resolvePtr || version != run.PtrVersion || string.IsNullOrWhiteSpace(name) || name == ip) return;
                    foreach (var hop in _hops.Where(h => h.Address == ip)) hop.Hostname = name;
                    NotifyLocked();
                }
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
            catch (Exception ex) { Trace.TraceWarning($"反向解析失败：{ex.Message}"); }
            finally
            {
                lock (_sync)
                {
                    run.Pending.Remove(ip);
                    if (_run == run && _resolvePtr && version != run.PtrVersion)
                        QueuePtrLocked(run, ip);
                }
            }
        }));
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

    private void NotifyLocked() => _publisher.Publish(StateChanged, BuildSnapshotLocked);

    private MtrStateSnapshot BuildSnapshotLocked()
    {
        var ipOrTarget = _resolvedIP ?? _targetInput;
        var eqCmd = string.IsNullOrEmpty(ipOrTarget)
            ? ""
            : _selectedInterface is not null
                ? $"tracert -d -h 30 -w 1000 {ipOrTarget}  # 注：本工具使用 IcmpSendEcho2Ex 绑定出接口「{_selectedInterface}」逐跳发现"
                : $"tracert -d -h 30 -w 1000 {ipOrTarget}";

        return new MtrStateSnapshot(
            Running: _run is not null,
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
            ClashEvidence: null,
            ClashChecking: false,
            ClashError: null,
            ErrorMessage: _errorMessage,
            EquivalentCommand: eqCmd,
            IndependentEndpointFallback: _independentEndpointFallback);
    }

    public void Dispose()
    {
        lock (_sync)
        {
            if (_disposed) return;
            _disposed = true;
            _publisher.Invalidate();
            StateChanged = null;
            ResetLocked();
        }
    }
}
