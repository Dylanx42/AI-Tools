using System.Collections.Concurrent;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Native;
using WinNetworkWorkbench.Core.Validation;

namespace WinNetworkWorkbench.Core.Services;

public sealed class JointDiagnosisEngine : IDisposable
{
    private readonly object _sync = new();
    private readonly IAdapterInventory _inventory;
    private CancellationTokenSource? _runCts;

    private bool _running;
    private string _targetInput = "";
    private string? _resolvedIP;
    private string _portSpec = "22,443,10050";
    private string? _selectedInterface;
    private JointStepStatus _reachStep = JointStepStatus.Pending;
    private JointStepStatus _pathStep = JointStepStatus.Pending;
    private JointStepStatus _portStep = JointStepStatus.Pending;
    private JointStepStatus _conclStep = JointStepStatus.Pending;
    private RollingPingStats? _pingStats;
    private List<MtrHopRow> _hops = [];
    private MtrDiagnosis? _pathDiag;
    private HostPortScanResult? _portResult;
    private JointDiagnosisConclusion? _conclusion;
    private LocalNetworkContext? _context;
    private string? _errorMessage;

    public event Action<JointStateSnapshot>? StateChanged;

    public JointDiagnosisEngine(IAdapterInventory inventory)
    {
        _inventory = inventory;
    }

    public bool IsRunning { get { lock (_sync) return _running; } }
    public string? SelectedInterface { get { lock (_sync) return _selectedInterface; } }

    public JointStateSnapshot GetSnapshot()
    {
        lock (_sync) return BuildSnapshotLocked();
    }

    public void UpdateInputs(string? target = null, string? portSpec = null, string? selectedInterface = null, bool updateInterface = false)
    {
        lock (_sync)
        {
            if (target is not null) _targetInput = target;
            if (portSpec is not null) _portSpec = portSpec;
            if (updateInterface)
                _selectedInterface = string.IsNullOrWhiteSpace(selectedInterface) ? null : selectedInterface.Trim();
            NotifyLocked();
        }
    }

    public void Start()
    {
        string target, portSpec;
        string? iface;

        lock (_sync)
        {
            if (_running) return;
            target = _targetInput;
            portSpec = _portSpec;
            iface = _selectedInterface;
        }

        var (normTarget, targetErr) = TargetValidator.ValidateHostOrIP(target);
        if (normTarget is null)
        {
            lock (_sync) { _errorMessage = targetErr ?? "请输入单个有效 IPv4 或域名。"; NotifyLocked(); }
            return;
        }

        var (ports, portErr) = TargetValidator.ExpandPorts(portSpec, TargetValidator.MaxPorts);
        if (ports is null)
        {
            lock (_sync) { _errorMessage = portErr ?? "请输入有效的关键端口。"; NotifyLocked(); }
            return;
        }

        CancellationTokenSource cts;
        lock (_sync)
        {
            _running = true;
            _targetInput = normTarget;
            _resolvedIP = null;
            _errorMessage = null;
            _reachStep = JointStepStatus.Running;
            _pathStep = JointStepStatus.Pending;
            _portStep = JointStepStatus.Pending;
            _conclStep = JointStepStatus.Pending;
            _pingStats = null;
            _hops.Clear();
            _pathDiag = null;
            _portResult = null;
            _conclusion = null;
            _context = _inventory.CaptureContext(iface);
            cts = new CancellationTokenSource();
            _runCts = cts;
            NotifyLocked();
        }

        _ = Task.Run(() => RunPipelineAsync(normTarget, ports, iface, cts.Token));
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
                if (_reachStep == JointStepStatus.Running) _reachStep = JointStepStatus.Cancelled;
                if (_pathStep == JointStepStatus.Running) _pathStep = JointStepStatus.Cancelled;
                if (_portStep == JointStepStatus.Running) _portStep = JointStepStatus.Cancelled;
                if (_conclStep == JointStepStatus.Running) _conclStep = JointStepStatus.Cancelled;
                NotifyLocked();
            }
        }
        try { cts?.Cancel(); cts?.Dispose(); } catch { }
    }

    private async Task RunPipelineAsync(string target, IReadOnlyList<int> ports, string? iface, CancellationToken ct)
    {
        try
        {
            var (ip, resErr) = await TargetValidator.ResolveIPv4Async(target, ct);
            if (ip is null)
            {
                lock (_sync)
                {
                    _errorMessage = resErr ?? "DNS 解析失败。";
                    _reachStep = JointStepStatus.Failed;
                    _running = false;
                    NotifyLocked();
                }
                return;
            }

            string? sourceIp = WindowsAdapterInventory.ResolveSourceIPForInterface(_inventory, iface);
            if (iface is not null && sourceIp is null)
            {
                lock (_sync)
                {
                    _errorMessage = $"所选出接口「{iface}」当前无可用运行 IPv4。";
                    _reachStep = JointStepStatus.Failed;
                    _running = false;
                    NotifyLocked();
                }
                return;
            }

            lock (_sync) { _resolvedIP = ip; NotifyLocked(); }

            // Step 1: 10x ICMP probes with 80ms gap
            var pingAcc = new RollingStatsAccumulator(20);
            using (var prober = new IcmpProberSession(sourceIp, maxPacketsPerSecond: 100))
            {
                for (int i = 0; i < 10; i++)
                {
                    ct.ThrowIfCancellationRequested();
                    var outcome = await prober.ProbeAsync(ip, TimeSpan.FromSeconds(1), 128, ct);
                    pingAcc.Record(outcome.Succeeded ? outcome.RttMs : null, DateTimeOffset.UtcNow);
                    lock (_sync)
                    {
                        _pingStats = pingAcc.Snapshot();
                        NotifyLocked();
                    }
                    if (i < 9) await Task.Delay(80, ct);
                }
            }

            lock (_sync)
            {
                _reachStep = JointStepStatus.Completed;
                _pathStep = JointStepStatus.Running;
                NotifyLocked();
            }

            // Step 2: Path discovery + 5-round hop ICMP sampling
            var (discovered, reached) = await MtrEngine.DiscoverHopsAsync(ip, sourceIp, 30, null, ct);
            var hopStats = discovered.ToDictionary(h => h.Hop, _ => new RollingStatsAccumulator(10));
            var addressHops = discovered.Where(h => !string.IsNullOrEmpty(h.Address)).ToList();

            if (addressHops.Count > 0)
            {
                using var hopProber = new IcmpProberSession(sourceIp, maxPacketsPerSecond: 100);
                for (int round = 0; round < 5; round++)
                {
                    ct.ThrowIfCancellationRequested();
                    var bag = new ConcurrentBag<(int Hop, double? Rtt)>();
                    var tasks = addressHops.Select(h => Task.Run(async () =>
                    {
                        var r = await hopProber.ProbeAsync(h.Address!, TimeSpan.FromMilliseconds(900), 128, ct);
                        bag.Add((h.Hop, r.Succeeded ? r.RttMs : null));
                    }, ct));
                    await Task.WhenAll(tasks);

                    var nowUtc = DateTimeOffset.UtcNow;
                    foreach (var item in bag)
                        hopStats[item.Hop].Record(item.Rtt, nowUtc);

                    if (round < 4) await Task.Delay(120, ct);
                }
            }

            var finalHops = discovered.Select(h =>
            {
                var st = hopStats[h.Hop].Snapshot();
                return h with
                {
                    Sent = st.Sent,
                    Received = st.Received,
                    LossPercent = st.Sent > 0 ? Math.Round(st.LossPercent, 1) : null,
                    LastMs = st.LastMs,
                    AvgMs = st.AvgMs,
                    BestMs = st.MinMs,
                    WorstMs = st.MaxMs,
                    StdDevMs = st.StdDevMs
                };
            }).ToList();

            var pathDiag = MtrDiagnostics.Analyze(finalHops, independentEndpointFallback: !reached);
            lock (_sync)
            {
                _hops = finalHops;
                _pathDiag = pathDiag;
                _pathStep = JointStepStatus.Completed;
                _portStep = JointStepStatus.Running;
                NotifyLocked();
            }

            // Step 3: Port verification (nmap or built-in TCP Connect)
            HostPortScanResult portResult;
            var nmapPath = ToolLocator.Locate("nmap.exe");
            if (nmapPath is not null)
            {
                var args = new List<string> { "-n", "-sT", "-p", TargetValidator.FormatPortSpec(ports) };
                if (!string.IsNullOrWhiteSpace(sourceIp)) { args.Add("-S"); args.Add(sourceIp); }
                args.AddRange(["-oX", "-", "--", ip]);
                var run = await SafeProcessRunner.RunAsync(nmapPath, args, TimeSpan.FromSeconds(60), ct);
                if (run.Outcome == ProcessOutcome.Completed && !string.IsNullOrWhiteSpace(run.Stdout))
                {
                    var parsedHosts = NmapXmlParser.Parse(run.Stdout);
                    portResult = parsedHosts.FirstOrDefault()
                        ?? new HostPortScanResult(ip, target == ip ? null : target, "未知", "no-record", []);
                }
                else
                {
                    var entries = await TcpConnectFallbackProber.ScanHostAsync(ip, ports, sourceIp, 32, TimeSpan.FromMilliseconds(2500), ct);
                    bool any = entries.Any(e => e.State is PortStateKind.Open or PortStateKind.Closed);
                    portResult = new HostPortScanResult(ip, target == ip ? null : target, any ? "在线" : "无响应", any ? "tcp-response" : "no-response", entries);
                }
            }
            else
            {
                var entries = await TcpConnectFallbackProber.ScanHostAsync(ip, ports, sourceIp, 32, TimeSpan.FromMilliseconds(2500), ct);
                bool any = entries.Any(e => e.State is PortStateKind.Open or PortStateKind.Closed);
                portResult = new HostPortScanResult(ip, target == ip ? null : target, any ? "在线" : "无响应", any ? "tcp-response" : "no-response", entries);
            }

            lock (_sync)
            {
                _portResult = portResult;
                _portStep = JointStepStatus.Completed;
                _conclStep = JointStepStatus.Running;
                NotifyLocked();
            }

            // Step 4: Build 4-layer conclusion
            var conclusion = BuildConclusion(_pingStats!, pathDiag, portResult, _context!, iface);
            lock (_sync)
            {
                _conclusion = conclusion;
                _conclStep = JointStepStatus.Completed;
                _running = false;
                NotifyLocked();
            }
        }
        catch (OperationCanceledException)
        {
            Stop();
        }
        catch (Exception ex)
        {
            lock (_sync)
            {
                _errorMessage = ex.Message;
                _running = false;
                if (_reachStep == JointStepStatus.Running) _reachStep = JointStepStatus.Failed;
                if (_pathStep == JointStepStatus.Running) _pathStep = JointStepStatus.Failed;
                if (_portStep == JointStepStatus.Running) _portStep = JointStepStatus.Failed;
                if (_conclStep == JointStepStatus.Running) _conclStep = JointStepStatus.Failed;
                NotifyLocked();
            }
        }
    }

    public static JointDiagnosisConclusion BuildConclusion(
        RollingPingStats ping,
        MtrDiagnosis pathDiag,
        HostPortScanResult portResult,
        LocalNetworkContext context,
        string? iface)
    {
        bool icmpReachable = ping.Received > 0;
        var openPorts = portResult.Ports.Where(p => p.State == PortStateKind.Open).Select(p => p.Port).ToList();
        var closedPorts = portResult.Ports.Where(p => p.State == PortStateKind.Closed).Select(p => p.Port).ToList();
        bool tcpResponsive = openPorts.Count > 0 || closedPorts.Count > 0;

        string reachLayer = !icmpReachable
            ? $"ICMP 10 次探测全部无应答（0/{ping.Sent}）。{(tcpResponsive ? "但目标关键端口有 TCP 响应，高度疑似目标开启了禁 Ping 策略。" : "请结合路径与端口证据确认是否主机离线或链路阻断。")}"
            : ping.LossPercent > 0
                ? $"ICMP 连通但存在丢包：{ping.Received}/{ping.Sent} 响应（丢包 {ping.LossPercent:F1}%），平均 {ping.AvgMs:F1} ms，抖动 {ping.StdDevMs:F1} ms。"
                : $"ICMP 连通平稳：{ping.Received}/{ping.Sent} 响应，零丢包，平均 {ping.AvgMs:F1} ms（最小 {ping.MinMs:F1} / 最大 {ping.MaxMs:F1} / 抖动 {ping.StdDevMs:F1} ms）。";

        string pathLayer = $"{pathDiag.Title}：{pathDiag.Summary}";

        string serviceLayer = portResult.Ports.Count == 0
            ? "未采集到目标端口状态，端口状态未知。"
            : openPorts.Count > 0
                ? $"检测到 {openPorts.Count} 个开放端口：{string.Join(", ", openPorts)}；关闭 {closedPorts.Count} 个，过滤/无响应 {portResult.Ports.Count - openPorts.Count - closedPorts.Count} 个。"
                : closedPorts.Count > 0
                    ? $"无开放端口，但 {closedPorts.Count} 个端口明确返回 RST 关闭（{string.Join(", ", closedPorts)}），说明目标主机可达但对应服务未监听。"
                    : $"全部 {portResult.Ports.Count} 个探测端口均无响应（filtered），可能存在防火墙丢弃、ACL 限制或回程路由不通。";

        string overall = (icmpReachable, openPorts.Count > 0, tcpResponsive, pathDiag.Severity) switch
        {
            (true, true, _, MtrDiagnosisSeverity.Healthy or MtrDiagnosisSeverity.RateLimitedIntermediate) =>
                "网络连通、路径与关键服务端口均正常可用。",
            (false, true, _, _) =>
                "目标关键 TCP 服务正常开放，但 ICMP 无应答（高度疑似目标或防火墙禁 Ping，业务连通正常）。",
            (true, false, true, _) =>
                "网络层 ICMP 与主机 TCP 栈均可达，但目标关键业务端口未开放（请核查服务进程监听状态）。",
            (true, false, false, _) =>
                "ICMP 可达但关键端口全部无响应，高度疑似防火墙/安全组策略过滤或端口未放行。",
            (false, false, false, MtrDiagnosisSeverity.PathDegraded) =>
                "端到端 ICMP 与端口均不可达，且路径存在劣化/中断特征，建议重点排查中间链路与路由。",
            _ =>
                "目标端到端连通性或路径证据异常，请结合下方逐层证据与误判核对项进一步定位。"
        };

        var checks = new List<string>
        {
            context.DiagnosticRouteScope(iface),
            "ICMP 核对提示：主机禁 Ping 或安全组丢弃 Echo Request 时，即使业务正常也会表现为 ICMP 无响应，需与 TCP 端口结果交叉核验。",
            "路径与端口核对提示：单跳丢包未延续至终点多为路由器控制面 ICMP 限速；端口 filtered 需结合防火墙 ACL、服务监听地址与回程路由确认。"
        };

        return new JointDiagnosisConclusion(overall, reachLayer, pathLayer, serviceLayer, checks);
    }

    private void NotifyLocked() => StateChanged?.Invoke(BuildSnapshotLocked());

    private JointStateSnapshot BuildSnapshotLocked()
    {
        var cmds = new List<string>();
        var t = _resolvedIP ?? _targetInput;
        if (!string.IsNullOrWhiteSpace(t))
        {
            cmds.Add($"ping -n 10 {t}");
            cmds.Add($"tracert -d -h 30 -w 1000 {t}");
            cmds.Add($"nmap -n -sT -p {_portSpec.Trim()} -- {t}");
        }

        return new JointStateSnapshot(
            Running: _running,
            TargetInput: _targetInput,
            ResolvedIP: _resolvedIP,
            PortSpec: _portSpec,
            SelectedInterface: _selectedInterface,
            ReachabilityStep: _reachStep,
            PathStep: _pathStep,
            PortStep: _portStep,
            ConclusionStep: _conclStep,
            PingStats: _pingStats,
            Hops: _hops.ToArray(),
            PathDiagnosis: _pathDiag,
            PortResult: _portResult,
            Conclusion: _conclusion,
            CapturedContext: _context,
            ErrorMessage: _errorMessage,
            EquivalentCommands: cmds);
    }

    public void Dispose() => Stop();
}
