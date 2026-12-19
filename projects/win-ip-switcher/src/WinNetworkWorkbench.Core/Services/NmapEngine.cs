using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Xml;
using System.Xml.Linq;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Native;
using WinNetworkWorkbench.Core.Validation;

namespace WinNetworkWorkbench.Core.Services;

public static class NmapPresets
{
    public const string OpsCommon = "opsCommon";
    public const string NetworkDevice = "networkDevice";
    public const string WebCommon = "webCommon";
    public const string HostDiscoveryOnly = "hostDiscoveryOnly";
    public const string Custom = "custom";

    public static string DefaultPortsFor(string presetId) => presetId switch
    {
        OpsCommon => "22,443,10050",
        NetworkDevice => "22,23,80,443,161,179,830",
        WebCommon => "80,443,8080,8443",
        HostDiscoveryOnly => "",
        _ => "22,443,10050"
    };
}

public static class NmapSafetyAssessment
{
    public static NmapSafetyCheck Evaluate(
        string targetInput,
        string presetId,
        string portSpec,
        bool serviceVersion,
        string? selectedInterface)
    {
        bool hostDiscoveryOnly = presetId == NmapPresets.HostDiscoveryOnly;
        var parsed = CIDRExpander.ParseTargetList(targetInput, TargetValidator.MaxExpandedTargets);
        if (parsed.Rejected.Count > 0)
        {
            var first = parsed.Rejected[0];
            return new NmapSafetyCheck(false, false, $"{first.Input}：{first.Reason}", [], "", 0, 0, 0);
        }
        if (parsed.Targets.Count == 0)
            return new NmapSafetyCheck(false, false, "请输入有效的 IPv4、域名或 CIDR（最大 /22）。", [], "", 0, 0, 0);

        IReadOnlyList<int> ports = [];
        if (!hostDiscoveryOnly)
        {
            var (expanded, portErr) = TargetValidator.ExpandPorts(portSpec, TargetValidator.MaxPorts);
            if (expanded is null)
                return new NmapSafetyCheck(false, false, portErr ?? "端口列表无效。", [], "", parsed.Targets.Count, 0, 0);
            ports = expanded;
        }

        long product = hostDiscoveryOnly ? parsed.Targets.Count : (long)parsed.Targets.Count * ports.Count;
        if (!hostDiscoveryOnly && product > TargetValidator.MaxTotalPortProbes)
        {
            return new NmapSafetyCheck(
                false, false,
                $"探测规模过大：{parsed.Targets.Count} 台目标 × {ports.Count} 端口 = {product:N0}（硬上限 {TargetValidator.MaxTotalPortProbes:N0}）。",
                [], "", parsed.Targets.Count, ports.Count, (int)Math.Min(int.MaxValue, product));
        }

        var warnings = new List<string>();
        bool hasLargeCidr = parsed.CidrPrefixLengths.Any(bits => bits < 24);
        if (hasLargeCidr || parsed.Targets.Count > 256)
            warnings.Add($"目标范围较大（共 {parsed.Targets.Count} 台主机，包含小于 /24 的网段或超过 256 台）。");

        if (!hostDiscoveryOnly && serviceVersion && (parsed.Targets.Count > 1 || ports.Count > 32))
            warnings.Add($"已启用服务版本识别（-sV）且覆盖 {parsed.Targets.Count} 台 / {ports.Count} 端口，可能触发防火墙告警且耗时较长。");

        if (!hostDiscoveryOnly && ports.Count > 100)
            warnings.Add($"单次扫描端口数达 {ports.Count} 个（超过 100）。");

        string sig = $"{targetInput.Trim()}|{presetId}|{(hostDiscoveryOnly ? "" : portSpec.Trim())}|{serviceVersion}|{selectedInterface ?? ""}";
        return new NmapSafetyCheck(
            Allowed: true,
            RequiresConfirmation: warnings.Count > 0,
            RejectReason: null,
            Warnings: warnings,
            ConfirmationSignature: sig,
            TargetCount: parsed.Targets.Count,
            PortCount: ports.Count,
            TotalProbes: (int)product);
    }
}

public static class NmapXmlParser
{
    public static IReadOnlyList<HostPortScanResult> Parse(string xmlContent)
    {
        if (string.IsNullOrWhiteSpace(xmlContent))
            throw new InvalidOperationException("nmap 未返回有效 XML 输出。");

        var settings = new XmlReaderSettings
        {
            DtdProcessing = DtdProcessing.Prohibit,
            XmlResolver = null
        };

        using var sr = new StringReader(xmlContent);
        using var reader = XmlReader.Create(sr, settings);
        var doc = XDocument.Load(reader);
        var root = doc.Root;
        if (root is null || root.Name.LocalName != "nmaprun")
            throw new InvalidOperationException("无效的 nmap XML 根元素。");

        var hosts = new List<HostPortScanResult>();
        // Explicitly read <host> elements only (automatically ignoring <hosthint>)
        foreach (var hostEl in root.Elements("host"))
        {
            var addrEl = hostEl.Elements("address")
                .FirstOrDefault(a => string.Equals((string?)a.Attribute("addrtype"), "ipv4", StringComparison.OrdinalIgnoreCase))
                ?? hostEl.Element("address");
            var addr = (string?)addrEl?.Attribute("addr") ?? "";
            if (string.IsNullOrWhiteSpace(addr)) continue;

            var hostname = hostEl.Element("hostnames")?.Element("hostname")?.Attribute("name")?.Value;
            var statusEl = hostEl.Element("status");
            var rawStatus = (string?)statusEl?.Attribute("state") ?? "unknown";
            var statusReason = (string?)statusEl?.Attribute("reason") ?? "";

            var statusLabel = rawStatus.ToLowerInvariant() switch
            {
                "up" => "在线",
                "down" => "无响应",
                _ => "未知"
            };

            var ports = new List<PortScanEntry>();
            var portsEl = hostEl.Element("ports");
            if (portsEl is not null)
            {
                foreach (var pEl in portsEl.Elements("port"))
                {
                    if (!int.TryParse((string?)pEl.Attribute("portid"), out int portId)) continue;
                    var proto = (string?)pEl.Attribute("protocol") ?? "tcp";
                    var stEl = pEl.Element("state");
                    var stRaw = (string?)stEl?.Attribute("state") ?? "unknown";
                    var reason = (string?)stEl?.Attribute("reason") ?? "";

                    var svcEl = pEl.Element("service");
                    var svcName = (string?)svcEl?.Attribute("name") ?? "";
                    var product = (string?)svcEl?.Attribute("product") ?? "";
                    var version = (string?)svcEl?.Attribute("version") ?? "";
                    var extra = (string?)svcEl?.Attribute("extrainfo") ?? "";
                    var verText = string.Join(" ", new[] { product, version, extra }.Where(x => !string.IsNullOrWhiteSpace(x)));

                    var kind = stRaw.ToLowerInvariant() switch
                    {
                        "open" => PortStateKind.Open,
                        "closed" => PortStateKind.Closed,
                        "filtered" => PortStateKind.Filtered,
                        "open|filtered" => PortStateKind.OpenFiltered,
                        _ => PortStateKind.Unknown
                    };

                    ports.Add(new PortScanEntry(portId, proto, kind, stRaw, svcName, verText, reason));
                }
            }

            hosts.Add(new HostPortScanResult(addr, hostname, statusLabel, statusReason, ports));
        }

        return hosts;
    }
}

public static class TcpConnectFallbackProber
{
    public static async Task<IReadOnlyList<PortScanEntry>> ScanHostAsync(
        string targetIP,
        IReadOnlyList<int> ports,
        string? sourceIP = null,
        int maxConcurrency = 32,
        TimeSpan? timeout = null,
        CancellationToken ct = default)
    {
        if (!IPv4Math.TryParseIPv4(targetIP, out var dstVal))
            throw new ArgumentException($"无效的目标 IPv4：{targetIP}");

        IPAddress dstAddr = IPv4Math.ToIPAddress(dstVal);
        IPAddress? srcAddr = null;
        if (!string.IsNullOrWhiteSpace(sourceIP) && IPv4Math.TryParseIPv4(sourceIP.Trim(), out var srcVal))
            srcAddr = IPv4Math.ToIPAddress(srcVal);

        var perPortTimeout = timeout ?? TimeSpan.FromMilliseconds(2500);
        int limit = Math.Clamp(maxConcurrency, 1, 64);
        using var sem = new SemaphoreSlim(limit, limit);
        var bag = new ConcurrentBag<PortScanEntry>();

        var tasks = ports.Select(async port =>
        {
            await sem.WaitAsync(ct);
            try
            {
                var entry = await ProbeSinglePortAsync(dstAddr, port, srcAddr, perPortTimeout, ct);
                bag.Add(entry);
            }
            finally
            {
                sem.Release();
            }
        });

        await Task.WhenAll(tasks);
        return bag.OrderBy(p => p.Port).ToList();
    }

    private static async Task<PortScanEntry> ProbeSinglePortAsync(
        IPAddress dstAddr,
        int port,
        IPAddress? srcAddr,
        TimeSpan timeout,
        CancellationToken ct)
    {
        using var sock = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
        try
        {
            if (srcAddr is not null)
            {
                sock.Bind(new IPEndPoint(srcAddr, 0));
            }

            using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            cts.CancelAfter(timeout);

            await sock.ConnectAsync(new IPEndPoint(dstAddr, port), cts.Token);
            return new PortScanEntry(port, "tcp", PortStateKind.Open, "open", GuessService(port), "", "syn-ack");
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            throw;
        }
        catch (OperationCanceledException)
        {
            return new PortScanEntry(port, "tcp", PortStateKind.Filtered, "filtered", GuessService(port), "", "no-response");
        }
        catch (SocketException sx) when (sx.SocketErrorCode == SocketError.ConnectionRefused)
        {
            return new PortScanEntry(port, "tcp", PortStateKind.Closed, "closed", GuessService(port), "", "conn-refused");
        }
        catch (SocketException sx)
        {
            return new PortScanEntry(port, "tcp", PortStateKind.Filtered, "filtered", GuessService(port), "", sx.SocketErrorCode.ToString().ToLowerInvariant());
        }
    }

    private static string GuessService(int port) => port switch
    {
        21 => "ftp",
        22 => "ssh",
        23 => "telnet",
        25 => "smtp",
        53 => "domain",
        80 => "http",
        110 => "pop3",
        123 => "ntp",
        161 => "snmp",
        179 => "bgp",
        389 => "ldap",
        443 => "https",
        445 => "microsoft-ds",
        514 => "syslog",
        830 => "netconf",
        1433 => "ms-sql-s",
        3306 => "mysql",
        3389 => "ms-wbt-server",
        5432 => "postgresql",
        6379 => "redis",
        8080 => "http-proxy",
        8443 => "https-alt",
        10050 => "zabbix-agent",
        10051 => "zabbix-trapper",
        _ => ""
    };
}

public sealed class NmapEngine : IDisposable
{
    private readonly object _sync = new();
    private readonly IAdapterInventory _inventory;
    private CancellationTokenSource? _runCts;

    private bool _running;
    private string _targetInput = "";
    private string _presetId = NmapPresets.OpsCommon;
    private string _portSpec = NmapPresets.DefaultPortsFor(NmapPresets.OpsCommon);
    private bool _serviceVersion;
    private string? _selectedInterface;
    private string? _resultInterface;
    private NmapSafetyCheck? _pendingConfirmation;
    private List<HostPortScanResult> _hosts = [];
    private double? _elapsedSeconds;
    private string? _summary;
    private string? _errorMessage;

    public event Action<NmapStateSnapshot>? StateChanged;

    public NmapEngine(IAdapterInventory inventory)
    {
        _inventory = inventory;
    }

    public bool IsRunning { get { lock (_sync) return _running; } }
    public string? SelectedInterface { get { lock (_sync) return _selectedInterface; } }
    public string? ResultInterface { get { lock (_sync) return _resultInterface; } }

    public NmapStateSnapshot GetSnapshot()
    {
        lock (_sync) return BuildSnapshotLocked();
    }

    public void UpdateInputs(
        string? targetInput = null,
        string? presetId = null,
        string? portSpec = null,
        bool? serviceVersion = null,
        string? selectedInterface = null,
        bool updateInterface = false)
    {
        lock (_sync)
        {
            bool changed = false;
            if (targetInput is not null && targetInput != _targetInput) { _targetInput = targetInput; changed = true; }
            if (presetId is not null && presetId != _presetId)
            {
                _presetId = presetId;
                if (presetId != NmapPresets.Custom)
                    _portSpec = NmapPresets.DefaultPortsFor(presetId);
                changed = true;
            }
            if (portSpec is not null && portSpec != _portSpec) { _portSpec = portSpec; changed = true; }
            if (serviceVersion is bool sv && sv != _serviceVersion) { _serviceVersion = sv; changed = true; }
            if (updateInterface)
            {
                var next = string.IsNullOrWhiteSpace(selectedInterface) ? null : selectedInterface.Trim();
                if (!string.Equals(next, _selectedInterface, StringComparison.OrdinalIgnoreCase))
                {
                    _selectedInterface = next;
                    changed = true;
                }
            }

            if (changed)
            {
                _pendingConfirmation = null;
                _errorMessage = null;
            }
            NotifyLocked();
        }
    }

    public void Clear()
    {
        Stop();
        lock (_sync)
        {
            _hosts.Clear();
            _pendingConfirmation = null;
            _elapsedSeconds = null;
            _summary = null;
            _errorMessage = null;
            _resultInterface = null;
            NotifyLocked();
        }
    }

    public void Start(string? confirmedSignature = null)
    {
        NmapSafetyCheck safety;
        string target, preset, ports;
        bool sv;
        string? iface;

        lock (_sync)
        {
            if (_running) return;
            target = _targetInput;
            preset = _presetId;
            ports = _portSpec;
            sv = _serviceVersion && ToolLocator.Locate("nmap.exe") is not null && preset != NmapPresets.HostDiscoveryOnly;
            iface = _selectedInterface;

            safety = NmapSafetyAssessment.Evaluate(target, preset, ports, sv, iface);
            if (!safety.Allowed)
            {
                _pendingConfirmation = null;
                _errorMessage = safety.RejectReason;
                NotifyLocked();
                return;
            }

            if (safety.RequiresConfirmation &&
                !string.Equals(confirmedSignature, safety.ConfirmationSignature, StringComparison.Ordinal))
            {
                _pendingConfirmation = safety;
                _errorMessage = null;
                NotifyLocked();
                return;
            }

            _pendingConfirmation = null;
            _errorMessage = null;
            _hosts.Clear();
            _elapsedSeconds = null;
            _summary = null;
            _running = true;
            _resultInterface = iface;
            var cts = new CancellationTokenSource();
            _runCts = cts;
            NotifyLocked();

            _ = Task.Run(() => RunScanAsync(target, preset, ports, sv, iface, cts.Token));
        }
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
                _summary = "已手动停止端口检测。";
                NotifyLocked();
            }
        }
        try { cts?.Cancel(); cts?.Dispose(); } catch { }
    }

    private async Task RunScanAsync(string targetRaw, string presetId, string portSpec, bool sv, string? iface, CancellationToken ct)
    {
        var sw = Stopwatch.StartNew();
        try
        {
            bool hostDiscoveryOnly = presetId == NmapPresets.HostDiscoveryOnly;
            var parsed = CIDRExpander.ParseTargetList(targetRaw, TargetValidator.MaxExpandedTargets);
            var targets = parsed.Targets;
            var ports = hostDiscoveryOnly ? [] : (TargetValidator.ExpandPorts(portSpec).Ports ?? []);
            var nmapPath = ToolLocator.Locate("nmap.exe");
            string? sourceIp = WindowsAdapterInventory.ResolveSourceIPForInterface(_inventory, iface);

            if (iface is not null && sourceIp is null)
                throw new InvalidOperationException($"所选出接口「{iface}」当前无可用运行 IPv4，请重新选取接口。");

            IReadOnlyList<HostPortScanResult> results;
            if (nmapPath is not null)
            {
                results = await RunExternalNmapAsync(nmapPath, targets, hostDiscoveryOnly, ports, sv, sourceIp, ct);
            }
            else if (hostDiscoveryOnly)
            {
                results = await RunIcmpDiscoveryFallbackAsync(targets, sourceIp, ct);
            }
            else
            {
                results = await RunTcpConnectFallbackAsync(targets, ports, sourceIp, ct);
            }

            sw.Stop();
            int openCount = results.Sum(h => h.Ports.Count(p => p.State == PortStateKind.Open));
            int upCount = results.Count(h => h.Status == "在线");
            lock (_sync)
            {
                _hosts = results.ToList();
                _elapsedSeconds = Math.Round(sw.Elapsed.TotalSeconds, 2);
                _summary = hostDiscoveryOnly
                    ? $"共探测 {targets.Count} 台目标，在线 {upCount} 台。"
                    : $"共探测 {results.Count} 台主机，发现 {openCount} 个开放端口。";
                _running = false;
                NotifyLocked();
            }
        }
        catch (OperationCanceledException)
        {
            lock (_sync)
            {
                _running = false;
                _summary = "已取消扫描。";
                NotifyLocked();
            }
        }
        catch (Exception ex)
        {
            lock (_sync)
            {
                _running = false;
                _errorMessage = ex.Message;
                NotifyLocked();
            }
        }
    }

    private static async Task<IReadOnlyList<HostPortScanResult>> RunExternalNmapAsync(
        string nmapPath,
        IReadOnlyList<string> targets,
        bool hostDiscoveryOnly,
        IReadOnlyList<int> ports,
        bool sv,
        string? sourceIp,
        CancellationToken ct)
    {
        var args = new List<string> { "-n" };
        if (hostDiscoveryOnly)
        {
            args.Add("-sn");
        }
        else
        {
            args.Add("-sT");
            args.Add("-p");
            args.Add(TargetValidator.FormatPortSpec(ports));
            if (sv) args.Add("-sV");
        }
        if (!string.IsNullOrWhiteSpace(sourceIp))
        {
            args.Add("-S");
            args.Add(sourceIp);
        }
        args.Add("-oX");
        args.Add("-");
        args.Add("--");
        args.AddRange(targets);

        var run = await SafeProcessRunner.RunAsync(nmapPath, args, TimeSpan.FromSeconds(180), ct);
        if (run.Outcome == ProcessOutcome.Cancelled)
            throw new OperationCanceledException();
        if (run.Outcome == ProcessOutcome.TimedOut)
            throw new InvalidOperationException("nmap 扫描超过 180 秒超时上限。");
        if (run.ExitCode != 0 && string.IsNullOrWhiteSpace(run.Stdout))
            throw new InvalidOperationException($"nmap 执行失败（exit={run.ExitCode}）：{run.Stderr.Trim()}");

        return NmapXmlParser.Parse(run.Stdout);
    }

    private static async Task<IReadOnlyList<HostPortScanResult>> RunIcmpDiscoveryFallbackAsync(
        IReadOnlyList<string> targets,
        string? sourceIp,
        CancellationToken ct)
    {
        using var prober = new IcmpProberSession(sourceIp, maxPacketsPerSecond: 128);
        var list = new List<HostPortScanResult>(targets.Count);

        for (int offset = 0; offset < targets.Count; offset += 64)
        {
            ct.ThrowIfCancellationRequested();
            int end = Math.Min(targets.Count, offset + 64);
            var chunk = new ConcurrentBag<(int Idx, HostPortScanResult Res)>();
            var tasks = new List<Task>(end - offset);

            for (int i = offset; i < end; i++)
            {
                int idx = i;
                var target = targets[i];
                tasks.Add(Task.Run(async () =>
                {
                    var (ip, err) = await TargetValidator.ResolveIPv4Async(target, ct);
                    if (ip is null)
                    {
                        chunk.Add((idx, new HostPortScanResult(target, null, "未知", err ?? "resolve-failed", [])));
                        return;
                    }
                    var outcome = await prober.ProbeAsync(ip, TimeSpan.FromMilliseconds(800), 128, ct);
                    string? hostName = string.Equals(ip, target, StringComparison.OrdinalIgnoreCase) ? null : target;
                    chunk.Add((idx, new HostPortScanResult(
                        ip, hostName,
                        outcome.Succeeded ? "在线" : "无响应",
                        outcome.Succeeded ? $"echo-reply ({outcome.RttMs:F1}ms)" : "no-response",
                        [])));
                }, ct));
            }

            await Task.WhenAll(tasks);
            list.AddRange(chunk.OrderBy(x => x.Idx).Select(x => x.Res));
        }

        return list;
    }

    private static async Task<IReadOnlyList<HostPortScanResult>> RunTcpConnectFallbackAsync(
        IReadOnlyList<string> targets,
        IReadOnlyList<int> ports,
        string? sourceIp,
        CancellationToken ct)
    {
        var list = new List<HostPortScanResult>(targets.Count);
        foreach (var target in targets)
        {
            ct.ThrowIfCancellationRequested();
            var (ip, err) = await TargetValidator.ResolveIPv4Async(target, ct);
            if (ip is null)
            {
                list.Add(new HostPortScanResult(target, null, "未知", err ?? "resolve-failed", []));
                continue;
            }
            var entries = await TcpConnectFallbackProber.ScanHostAsync(ip, ports, sourceIp, 32, TimeSpan.FromMilliseconds(2500), ct);
            bool anyReply = entries.Any(e => e.State is PortStateKind.Open or PortStateKind.Closed);
            string? hostName = string.Equals(ip, target, StringComparison.OrdinalIgnoreCase) ? null : target;
            list.Add(new HostPortScanResult(
                Address: ip,
                Hostname: hostName,
                Status: anyReply ? "在线" : "无响应",
                StatusReason: anyReply ? "tcp-response" : "no-response",
                Ports: entries));
        }
        return list;
    }

    private void NotifyLocked() => StateChanged?.Invoke(BuildSnapshotLocked());

    private NmapStateSnapshot BuildSnapshotLocked()
    {
        bool hasNmap = ToolLocator.Locate("nmap.exe") is not null;
        bool discoveryOnly = _presetId == NmapPresets.HostDiscoveryOnly;
        string engineLabel = (hasNmap, discoveryOnly, _serviceVersion) switch
        {
            (true, true, _) => "nmap -sn",
            (true, false, true) => "nmap -sT -sV",
            (true, false, false) => "nmap -sT",
            (false, true, _) => "内置 ICMP 探活（无 nmap 兜底）",
            (false, false, _) => "内置 TCP Connect（无 nmap 兜底）"
        };

        string eqCmd = "";
        if (!string.IsNullOrWhiteSpace(_targetInput))
        {
            var t = _targetInput.Trim();
            eqCmd = discoveryOnly
                ? $"nmap -n -sn -- {t}"
                : $"nmap -n -sT -p {_portSpec.Trim()}{(hasNmap && _serviceVersion ? " -sV" : "")} -- {t}";
        }

        return new NmapStateSnapshot(
            Running: _running,
            TargetInput: _targetInput,
            PresetId: _presetId,
            PortSpec: _portSpec,
            ServiceVersion: hasNmap && !discoveryOnly && _serviceVersion,
            SelectedInterface: _selectedInterface,
            ResultInterface: _resultInterface,
            HasNmapBinary: hasNmap,
            EngineLabel: engineLabel,
            PendingConfirmation: _pendingConfirmation,
            Hosts: _hosts.ToArray(),
            ElapsedSeconds: _elapsedSeconds,
            Summary: _summary,
            ErrorMessage: _errorMessage,
            EquivalentCommand: eqCmd);
    }

    public void Dispose() => Stop();
}
