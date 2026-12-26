using System.Diagnostics;
using System.Text;
using System.Text.Json;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Validation;

namespace WinNetworkWorkbench.Core.Services;

public sealed class RollingStatsAccumulator
{
    private readonly List<PingSample> _samples = [];
    private int _capacity;
    private int _sent;
    private int _received;
    private double _mean;
    private double _m2;
    private double? _min;
    private double? _max;
    private double? _last;
    private int _nextSeq;

    public RollingStatsAccumulator(int capacity = 120)
    {
        _capacity = Math.Max(10, capacity);
    }

    public int Capacity
    {
        get => _capacity;
        set
        {
            _capacity = Math.Max(10, value);
            if (_samples.Count > _capacity)
            {
                _samples.RemoveRange(0, _samples.Count - _capacity);
            }
        }
    }

    public int Sent => _sent;
    public int Received => _received;
    public double? LastMs => _last;
    public double? MeanMs => _received > 0 ? _mean : null;
    public double LossPercent => _sent > 0 ? (double)(_sent - _received) * 100.0 / _sent : 0.0;

    public void Record(double? rttMs, DateTimeOffset timestampUtc)
    {
        _sent++;
        _nextSeq++;
        _last = rttMs;
        if (rttMs is double v)
        {
            _received++;
            double delta = v - _mean;
            _mean += delta / _received;
            double delta2 = v - _mean;
            _m2 += delta * delta2;
            _min = _min is null ? v : Math.Min(_min.Value, v);
            _max = _max is null ? v : Math.Max(_max.Value, v);
        }

        _samples.Add(new PingSample(_nextSeq, timestampUtc, rttMs is double r ? Math.Round(r, 3) : null));
        if (_samples.Count > _capacity)
        {
            _samples.RemoveAt(0);
        }
    }

    public void Reset()
    {
        _samples.Clear();
        _sent = 0;
        _received = 0;
        _mean = 0;
        _m2 = 0;
        _min = null;
        _max = null;
        _last = null;
        _nextSeq = 0;
    }

    public RollingPingStats Snapshot()
    {
        double? avg = _received > 0 ? Math.Round(_mean, 3) : null;
        double? stdDev = _received > 0 ? Math.Round(Math.Sqrt(Math.Max(0, _m2 / _received)), 3) : null;
        return new RollingPingStats(
            Sent: _sent,
            Received: _received,
            LastMs: _last is double l ? Math.Round(l, 3) : null,
            MinMs: _min is double mn ? Math.Round(mn, 3) : null,
            AvgMs: avg,
            MaxMs: _max is double mx ? Math.Round(mx, 3) : null,
            StdDevMs: stdDev,
            Samples: _samples.ToArray());
    }
}

public sealed class PingTopTargetGroupStorage
{
    public const int MaxFileBytes = 8 * 1024 * 1024;
    private readonly string _filePath;
    private readonly string _lockPath;

    public PingTopTargetGroupStorage(string storageDirectory)
    {
        Directory.CreateDirectory(storageDirectory);
        _filePath = Path.Combine(storageDirectory, "ping-top-target-groups-v1.json");
        _lockPath = Path.Combine(storageDirectory, "ping-top-target-groups-v1.json.lock");
    }

    public IReadOnlyList<PingTopTargetGroup> Load()
    {
        if (!File.Exists(_filePath)) return [];
        var info = new FileInfo(_filePath);
        if (info.Length > MaxFileBytes)
            throw new InvalidOperationException("目标组文件超过 8 MiB 安全上限。");

        var json = File.ReadAllText(_filePath, Encoding.UTF8);
        var raw = JsonSerializer.Deserialize<List<PingTopTargetGroup>>(json, SettingsStore.JsonOptions) ?? [];
        ValidateGroups(raw);
        return raw;
    }

    public void Save(IReadOnlyList<PingTopTargetGroup> groups)
    {
        ValidateGroups(groups);
        using var lockStream = new FileStream(_lockPath, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
        var json = JsonSerializer.Serialize(groups, SettingsStore.JsonOptions);
        if (Encoding.UTF8.GetByteCount(json) > MaxFileBytes)
            throw new InvalidOperationException("目标组数据超过 8 MiB 安全上限。");

        var tmp = _filePath + $".{Guid.NewGuid():N}.tmp";
        File.WriteAllText(tmp, json, Encoding.UTF8);
        File.Move(tmp, _filePath, overwrite: true);
    }

    private static void ValidateGroups(IReadOnlyList<PingTopTargetGroup> groups)
    {
        var ids = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var g in groups)
        {
            if (string.IsNullOrWhiteSpace(g.Id) || !ids.Add(g.Id))
                throw new InvalidOperationException($"目标组 ID 重复或为空：{g.Id}");
            var trimmedName = (g.Name ?? "").Trim();
            if (string.IsNullOrEmpty(trimmedName) || trimmedName.Contains('\n') || trimmedName.Contains('\r') || trimmedName.Contains('\0'))
                throw new InvalidOperationException("目标组名称不能为空且必须为单行文本。");
            if (!names.Add(trimmedName))
                throw new InvalidOperationException($"存在同名目标组：{trimmedName}");
            if (g.Targets is null || g.Targets.Count == 0 || g.Targets.Count > TargetValidator.MaxExpandedTargets)
                throw new InvalidOperationException($"目标组「{trimmedName}」的目标数量无效。");
        }
    }
}

public static class PingChecklistMatcher
{
    public const int MaxBytes = 2 * 1024 * 1024;

    public static PingChecklistResult Match(string? rawText, IReadOnlyList<PingHostItem> currentItems)
    {
        if (string.IsNullOrWhiteSpace(rawText))
            return new PingChecklistResult(0, 0, 0, 0, 0, 0, 0, 0, [], [], []);

        var (tokens, quotedCount, quoteErrorCount) = ParseTokens(rawText);
        var byInput = new Dictionary<string, List<PingHostItem>>(StringComparer.OrdinalIgnoreCase);
        var byResolved = new Dictionary<string, List<PingHostItem>>(StringComparer.OrdinalIgnoreCase);

        foreach (var item in currentItems)
        {
            if (!byInput.TryGetValue(item.TargetInput, out var list1))
                byInput[item.TargetInput] = list1 = [];
            list1.Add(item);

            if (!string.IsNullOrWhiteSpace(item.ResolvedIP))
            {
                if (!byResolved.TryGetValue(item.ResolvedIP!, out var list2))
                    byResolved[item.ResolvedIP!] = list2 = [];
                list2.Add(item);
            }
        }

        var seenValid = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var matchedIds = new HashSet<string>(StringComparer.Ordinal);
        var unmatched = new List<string>();
        var invalidExamples = new List<string>();

        int validCount = 0;
        int duplicateCount = 0;
        int invalidCount = 0;

        foreach (var token in tokens)
        {
            var trimmed = token.Trim();
            if (string.IsNullOrEmpty(trimmed)) continue;

            var (norm, err) = TargetValidator.ValidateHostOrIP(trimmed);
            if (norm is null)
            {
                invalidCount++;
                if (invalidExamples.Count < 4) invalidExamples.Add(trimmed);
                continue;
            }

            if (!seenValid.Add(norm))
            {
                duplicateCount++;
                continue;
            }

            validCount++;
            bool matched = false;
            if (byInput.TryGetValue(norm, out var m1))
            {
                foreach (var it in m1) matchedIds.Add(it.Id);
                matched = true;
            }
            if (byResolved.TryGetValue(norm, out var m2))
            {
                foreach (var it in m2) matchedIds.Add(it.Id);
                matched = true;
            }

            if (!matched)
            {
                unmatched.Add(norm);
            }
        }

        return new PingChecklistResult(
            TotalEntries: tokens.Count,
            ValidEntries: validCount,
            MatchedCount: validCount - unmatched.Count,
            UnmatchedCount: unmatched.Count,
            DuplicateCount: duplicateCount,
            InvalidCount: invalidCount,
            QuotedCount: quotedCount,
            QuoteErrorCount: quoteErrorCount,
            MatchedItemIds: matchedIds.ToList(),
            UnmatchedTargets: unmatched,
            InvalidExamples: invalidExamples);
    }

    private static (List<string> Tokens, int QuotedCount, int QuoteErrorCount) ParseTokens(string raw)
    {
        var text = raw.Replace("\r\n", "\n").Replace('\r', '\n');
        // Detect if explicit column delimiters exist outside quotes
        bool hasColumnDelim = false;
        bool inQ = false;
        for (int i = 0; i < text.Length; i++)
        {
            char c = text[i];
            if (c == '"')
            {
                if (inQ && i + 1 < text.Length && text[i + 1] == '"') { i++; continue; }
                inQ = !inQ;
            }
            else if (!inQ && (c is '\t' or ',' or '，' or ';' or '；' or '、'))
            {
                hasColumnDelim = true;
                break;
            }
        }

        var tokens = new List<string>();
        var cur = new StringBuilder();
        bool inQuote = false;
        bool fieldQuoted = false;
        bool afterClosingQuote = false;
        int quotedCount = 0;
        int quoteErrorCount = 0;

        bool IsDelimiter(char c) => hasColumnDelim
            ? c is '\n' or '\t' or ',' or '，' or ';' or '；' or '、'
            : char.IsWhiteSpace(c);

        void Flush()
        {
            var val = cur.ToString().Trim();
            cur.Clear();
            if (!string.IsNullOrEmpty(val)) tokens.Add(val);
            fieldQuoted = false;
            afterClosingQuote = false;
        }

        for (int i = 0; i < text.Length; i++)
        {
            char c = text[i];
            if (inQuote)
            {
                if (c == '"')
                {
                    if (i + 1 < text.Length && text[i + 1] == '"')
                    {
                        cur.Append('"');
                        i++;
                    }
                    else
                    {
                        inQuote = false;
                        afterClosingQuote = true;
                    }
                }
                else
                {
                    cur.Append(c);
                }
                continue;
            }

            if (IsDelimiter(c))
            {
                Flush();
                continue;
            }

            if (afterClosingQuote)
            {
                if (!char.IsWhiteSpace(c)) quoteErrorCount++;
                cur.Append(c);
                continue;
            }

            if (c == '"')
            {
                if (cur.Length == 0 && !fieldQuoted)
                {
                    inQuote = true;
                    fieldQuoted = true;
                    quotedCount++;
                }
                else
                {
                    quoteErrorCount++;
                    cur.Append(c);
                }
            }
            else
            {
                cur.Append(c);
            }
        }

        if (inQuote) quoteErrorCount++;
        Flush();

        return (tokens, quotedCount, quoteErrorCount);
    }
}

public static class PingHandoverBuilder
{
    public static bool IsOnline(PingHostItem item) =>
        (item.State is HostMonitorState.Alive or HostMonitorState.Degraded) && item.Stats.LastMs is not null;

    public static bool IsClean(PingHostItem item, bool hasBaseline)
    {
        if (!IsOnline(item)) return false;
        if (hasBaseline)
            return item.IntervalSent is int s && item.IntervalReceived is int r && s > 0 && s == r;
        return item.Stats.Sent > 0 && item.Stats.Sent == item.Stats.Received;
    }

    public static bool MatchesFilter(PingHostItem item, PingResultFilter filter, bool hasBaseline) => filter switch
    {
        PingResultFilter.All => true,
        PingResultFilter.Online => IsOnline(item),
        PingResultFilter.Clean => IsClean(item, hasBaseline),
        PingResultFilter.Review => !IsClean(item, hasBaseline),
        PingResultFilter.Abnormal => item.State.IsAbnormal(),
        _ => true
    };

    public static string ReviewReason(PingHostItem item, bool hasBaseline)
    {
        if (IsClean(item, hasBaseline)) return "—";
        if (item.State == HostMonitorState.Paused) return "已暂停";
        if (item.State == HostMonitorState.ResolveError) return item.ResolveError ?? "DNS 解析失败";
        if (item.State == HostMonitorState.ProbeError) return item.ProbeFailure ?? "本地探测失败";
        if (item.State == HostMonitorState.Pending) return "尚未采样";
        if (item.State == HostMonitorState.Unreachable) return "ICMP 无响应";
        if (hasBaseline && item.IntervalSent is null) return "起点后加入或已清零";
        if (hasBaseline && item.IntervalSent == 0) return "起点后尚无样本";
        if (hasBaseline && item.IntervalSent > item.IntervalReceived)
            return $"起点后丢包 {item.IntervalSent - item.IntervalReceived}/{item.IntervalSent}";
        if (item.Stats.Lost > 0)
            return $"累计丢包 {item.Stats.Lost}/{item.Stats.Sent} ({item.Stats.LossPercent:F1}%)";
        if (item.Stats.LastMs is null)
            return "最近一次超时";
        return "待复核";
    }

    public static PingHandoverSnapshot Build(
        IReadOnlyList<PingHostItem> displayedItems,
        DateTimeOffset? baselineTime,
        string scopeDescription,
        string filterDescription)
    {
        var now = DateTimeOffset.Now;
        bool hasBaseline = baselineTime is not null;
        var rows = new List<PingHandoverRow>(displayedItems.Count);
        var onlineIps = new List<string>();
        var seenOnlineIps = new HashSet<string>(StringComparer.Ordinal);
        var cleanTargets = new List<string>();
        var reviewTargets = new List<string>();

        int onlineCount = 0;
        int cleanCount = 0;
        int reviewCount = 0;
        int abnormalCount = 0;

        foreach (var item in displayedItems)
        {
            bool online = IsOnline(item);
            bool clean = IsClean(item, hasBaseline);
            if (online)
            {
                onlineCount++;
                var ip = !string.IsNullOrWhiteSpace(item.ResolvedIP) ? item.ResolvedIP! : item.TargetInput;
                if (IPv4Math.TryParseIPv4(ip, out _) && seenOnlineIps.Add(ip))
                    onlineIps.Add(ip);
            }
            if (clean)
            {
                cleanCount++;
                cleanTargets.Add(item.TargetInput);
            }
            else
            {
                reviewCount++;
                reviewTargets.Add(item.TargetInput);
            }
            if (item.State.IsAbnormal()) abnormalCount++;

            int effSent = hasBaseline ? (item.IntervalSent ?? 0) : item.Stats.Sent;
            int effRecv = hasBaseline ? (item.IntervalReceived ?? 0) : item.Stats.Received;
            int effLost = Math.Max(0, effSent - effRecv);

            rows.Add(new PingHandoverRow(
                Target: item.TargetInput,
                ResolvedIP: item.ResolvedIP ?? "—",
                StateLabel: item.State.DisplayLabel(),
                Verdict: clean ? (hasBaseline ? "区间零丢包" : "零丢包") : "待复核",
                ReviewReason: ReviewReason(item, hasBaseline),
                CumulativeSent: item.Stats.Sent,
                CumulativeReceived: item.Stats.Received,
                EffectiveSent: effSent,
                EffectiveReceived: effRecv,
                EffectiveLost: effLost,
                CumulativeLossPercent: Math.Round(item.Stats.LossPercent, 2),
                LastMs: item.Stats.LastMs,
                AvgMs: item.Stats.AvgMs,
                MinMs: item.Stats.MinMs,
                MaxMs: item.Stats.MaxMs,
                StdDevMs: item.Stats.StdDevMs));
        }

        var baselineLabel = baselineTime?.ToString("yyyy-MM-dd HH:mm:ss") ?? "累计（未标记起点）";
        var summarySb = new StringBuilder();
        summarySb.AppendLine("【批量 Ping 上线核对交接单】");
        summarySb.AppendLine($"快照时间：{now:yyyy-MM-dd HH:mm:ss}");
        summarySb.AppendLine($"核对基线：{baselineLabel}");
        summarySb.AppendLine($"统计范围：{scopeDescription}（筛选：{filterDescription}）");
        summarySb.AppendLine($"目标总数：{displayedItems.Count} 台");
        summarySb.AppendLine($"当前连通：{onlineCount} 台 | {(hasBaseline ? "区间零丢包" : "零丢包")}：{cleanCount} 台 | 待复核：{reviewCount} 台 | 异常：{abnormalCount} 台");
        if (reviewTargets.Count > 0)
        {
            var preview = string.Join(", ", reviewTargets.Take(20));
            summarySb.AppendLine($"待复核名单（前 {Math.Min(20, reviewTargets.Count)} 项）：{preview}{(reviewTargets.Count > 20 ? " …" : "")}");
        }

        // Build Excel-ready TSV
        var tsvSb = new StringBuilder();
        var headerCols = new List<string>
        {
            "目标", "IPv4", "快照时间", "基线", "范围", "快照状态", "核对结果", "复核依据"
        };
        if (hasBaseline)
        {
            headerCols.Add("累计发送");
            headerCols.Add("累计接收");
            headerCols.Add("区间发送");
        }
        else
        {
            headerCols.Add("累计发送");
        }
        headerCols.AddRange(["接收", "丢包", "累计丢包率 (%)", "最近 (ms)", "平均 (ms)", "最小 (ms)", "最大 (ms)", "抖动 (ms)"]);
        tsvSb.AppendLine(string.Join("\t", headerCols));

        string snapStr = now.ToString("yyyy-MM-dd HH:mm:ss");
        foreach (var r in rows)
        {
            var cols = new List<string>
            {
                CleanTsv(r.Target),
                CleanTsv(r.ResolvedIP),
                snapStr,
                baselineLabel,
                CleanTsv(scopeDescription),
                CleanTsv(r.StateLabel),
                CleanTsv(r.Verdict),
                CleanTsv(r.ReviewReason)
            };
            if (hasBaseline)
            {
                cols.Add(r.CumulativeSent.ToString());
                cols.Add(r.CumulativeReceived.ToString());
            }
            cols.Add(r.EffectiveSent.ToString());
            cols.Add(r.EffectiveReceived.ToString());
            cols.Add(r.EffectiveLost.ToString());
            cols.Add(r.CumulativeLossPercent.ToString("F2"));
            cols.Add(FmtMs(r.LastMs));
            cols.Add(FmtMs(r.AvgMs));
            cols.Add(FmtMs(r.MinMs));
            cols.Add(FmtMs(r.MaxMs));
            cols.Add(FmtMs(r.StdDevMs));
            tsvSb.AppendLine(string.Join("\t", cols));
        }

        return new PingHandoverSnapshot(
            SnapshotTime: now,
            BaselineTime: baselineTime,
            ScopeDescription: scopeDescription,
            FilterDescription: filterDescription,
            TotalCount: displayedItems.Count,
            OnlineCount: onlineCount,
            CleanCount: cleanCount,
            ReviewCount: reviewCount,
            AbnormalCount: abnormalCount,
            OnlineIPs: onlineIps,
            CleanTargets: cleanTargets,
            ReviewTargets: reviewTargets,
            SummaryText: summarySb.ToString().TrimEnd(),
            TsvText: tsvSb.ToString().TrimEnd(),
            Rows: rows);
    }

    private static string FmtMs(double? v) => v is double d ? d.ToString("F2") : "—";
    private static string CleanTsv(string s) => (s ?? "").Replace('\t', ' ').Replace('\r', ' ').Replace('\n', ' ');
}

public sealed record PingTopSnapshot(
    bool Monitoring,
    bool GloballyPaused,
    bool Discovering,
    double ProbeIntervalSeconds,
    int BufferCapacity,
    string? SelectedInterface,
    DateTimeOffset? BaselineDate,
    string? StatusMessage,
    IReadOnlyList<RejectedTargetInput> LastRejectedInputs,
    IReadOnlyList<PingHostItem> Items,
    IReadOnlyList<PingTopTargetGroup> Groups,
    int TotalCount,
    int OnlineCount,
    int AbnormalCount,
    int PendingCount,
    int PausedCount);

public sealed class PingTopEngine : IDisposable
{
    private sealed class MutableHost
    {
        public string Id { get; } = Guid.NewGuid().ToString();
        public int ImportOrder { get; init; }
        public string TargetInput { get; init; } = "";
        public string? ResolvedIP { get; set; }
        public string? ResolveError { get; set; }
        public string? ProbeFailure { get; set; }
        public bool IsPaused { get; set; }
        public bool Checked { get; set; }
        public RollingStatsAccumulator Stats { get; }
        public double? PrevLatestMs { get; set; }
        public double? PrevMeanMs { get; set; }
        public double? PrevLossPct { get; set; }

        public MutableHost(int capacity) => Stats = new RollingStatsAccumulator(capacity);
    }

    private sealed class BaselineState
    {
        public DateTimeOffset Date { get; init; }
        public long UptimeTicks { get; init; }
        public Dictionary<string, BaselineBoundary> Boundaries { get; } = new(StringComparer.Ordinal);
    }

    private readonly object _sync = new();
    private readonly IAdapterInventory _inventory;
    private readonly PingTopTargetGroupStorage _groupStorage;
    private readonly List<MutableHost> _hosts = [];
    private List<PingTopTargetGroup> _groups = [];
    private List<RejectedTargetInput> _lastRejected = [];
    private BaselineState? _baseline;

    private CancellationTokenSource? _monitorCts;
    private CancellationTokenSource? _discoverCts;
    private IcmpProberSession? _activeSession;

    private int _importCounter;
    private bool _monitoring;
    private bool _globallyPaused;
    private bool _discovering;
    private double _probeIntervalSeconds = 1.0;
    private int _bufferCapacity = 120;
    private string? _selectedInterface;
    private string? _statusMessage;

    public event Action<PingTopSnapshot>? StateChanged;

    public PingTopEngine(IAdapterInventory inventory, string storageDirectory)
    {
        _inventory = inventory;
        _groupStorage = new PingTopTargetGroupStorage(storageDirectory);
        try { _groups = _groupStorage.Load().ToList(); } catch { _groups = []; }
    }

    public bool IsMonitoring { get { lock (_sync) return _monitoring; } }
    public bool IsGloballyPaused { get { lock (_sync) return _globallyPaused; } }
    public bool IsDiscovering { get { lock (_sync) return _discovering; } }
    public string? SelectedInterface { get { lock (_sync) return _selectedInterface; } }
    public int Count { get { lock (_sync) return _hosts.Count; } }

    public (int Added, int Duplicates, int Rejected) AddTargetsFromText(string rawText)
    {
        lock (_sync)
        {
            var existing = new HashSet<string>(_hosts.Select(h => h.TargetInput), StringComparer.OrdinalIgnoreCase);
            var parsed = CIDRExpander.ParseTargetList(rawText, TargetValidator.MaxExpandedTargets, existing);
            _lastRejected = parsed.Rejected.ToList();

            foreach (var target in parsed.Targets)
            {
                var h = new MutableHost(_bufferCapacity)
                {
                    ImportOrder = ++_importCounter,
                    TargetInput = target,
                    ResolvedIP = IPv4Math.TryParseIPv4(target, out _) ? target : null
                };
                _hosts.Add(h);
            }

            if (parsed.Targets.Count > 0)
            {
                _statusMessage = parsed.DuplicateCount > 0
                    ? $"已加入 {parsed.Targets.Count} 个目标（跳过 {parsed.DuplicateCount} 个重复项）。"
                    : $"已加入 {parsed.Targets.Count} 个目标。";
            }
            else if (parsed.DuplicateCount > 0)
            {
                _statusMessage = $"输入的 {parsed.DuplicateCount} 个目标均已在列表中。";
            }
            else if (parsed.Rejected.Count > 0)
            {
                _statusMessage = $"未加入有效目标，已拦截 {parsed.Rejected.Count} 项无效输入。";
            }

            NotifyLocked();
            return (parsed.Targets.Count, parsed.DuplicateCount, parsed.Rejected.Count);
        }
    }

    public void StartMonitoring()
    {
        lock (_sync)
        {
            if (_hosts.Count == 0)
            {
                _statusMessage = "列表为空，请先粘贴或导入探测目标。";
                NotifyLocked();
                return;
            }
            if (_monitoring)
            {
                if (_globallyPaused)
                {
                    _globallyPaused = false;
                    _statusMessage = "已恢复监控。";
                    NotifyLocked();
                }
                return;
            }

            _monitoring = true;
            _globallyPaused = false;
            _statusMessage = "正在监控…";
            var cts = new CancellationTokenSource();
            _monitorCts = cts;
            NotifyLocked();

            _ = Task.Run(() => MonitorLoopAsync(cts.Token));
        }
    }

    public void PauseOrResumeGlobal()
    {
        lock (_sync)
        {
            if (!_monitoring) return;
            _globallyPaused = !_globallyPaused;
            _statusMessage = _globallyPaused ? "已全局暂停采样。" : "已恢复采样。";
            NotifyLocked();
        }
    }

    public void StopMonitoring()
    {
        CancellationTokenSource? cts;
        lock (_sync)
        {
            cts = _monitorCts;
            _monitorCts = null;
            _monitoring = false;
            _globallyPaused = false;
            _statusMessage = "已停止监控。";
            NotifyLocked();
        }
        try { cts?.Cancel(); cts?.Dispose(); } catch { }
    }

    public void ToggleHostPaused(string id)
    {
        lock (_sync)
        {
            if (_globallyPaused) return;
            var h = _hosts.FirstOrDefault(x => x.Id == id);
            if (h is null) return;
            h.IsPaused = !h.IsPaused;
            NotifyLocked();
        }
    }

    public void SetHostChecked(string id, bool isChecked)
    {
        lock (_sync)
        {
            var h = _hosts.FirstOrDefault(x => x.Id == id);
            if (h is null) return;
            h.Checked = isChecked;
            NotifyLocked();
        }
    }

    public void SetHostsChecked(IEnumerable<string> ids, bool isChecked)
    {
        var set = new HashSet<string>(ids, StringComparer.Ordinal);
        lock (_sync)
        {
            foreach (var h in _hosts)
            {
                if (set.Contains(h.Id)) h.Checked = isChecked;
            }
            NotifyLocked();
        }
    }

    public void RemoveHost(string id)
    {
        lock (_sync)
        {
            _hosts.RemoveAll(h => h.Id == id);
            _baseline?.Boundaries.Remove(id);
            NotifyLocked();
        }
    }

    public void ClearStats()
    {
        lock (_sync)
        {
            foreach (var h in _hosts)
            {
                h.Stats.Reset();
                h.ResolveError = null;
                h.ProbeFailure = null;
                h.PrevLatestMs = null;
                h.PrevMeanMs = null;
                h.PrevLossPct = null;
            }
            if (_baseline is not null)
            {
                // Keep baseline date but empty boundaries (targets become 待复核 until re-marked)
                _baseline.Boundaries.Clear();
            }
            _statusMessage = "已清零所有目标统计数据。";
            NotifyLocked();
        }
    }

    public void ClearAllTargets()
    {
        StopMonitoring();
        StopDiscovery();
        lock (_sync)
        {
            _hosts.Clear();
            _baseline = null;
            _lastRejected.Clear();
            _importCounter = 0;
            _statusMessage = "已清空目标列表。";
            NotifyLocked();
        }
    }

    public void MarkBaseline()
    {
        lock (_sync)
        {
            long boundaryTicks = _activeSession?.SampleBoundary() ?? Stopwatch.GetTimestamp();
            var b = new BaselineState
            {
                Date = DateTimeOffset.Now,
                UptimeTicks = boundaryTicks
            };
            foreach (var h in _hosts)
            {
                b.Boundaries[h.Id] = new BaselineBoundary(h.Stats.Sent, h.Stats.Received, h.Stats.LastMs, h.Stats.MeanMs);
            }
            _baseline = b;
            _statusMessage = $"已标记核对起点（{b.Date:HH:mm:ss}）。";
            NotifyLocked();
        }
    }

    public void ClearBaseline()
    {
        lock (_sync)
        {
            _baseline = null;
            _statusMessage = "已取消起点标记，恢复按累计样本核对。";
            NotifyLocked();
        }
    }

    public void UpdateSettings(double? probeIntervalSeconds = null, int? bufferCapacity = null, string? selectedInterface = null, bool updateInterface = false)
    {
        bool restartNeeded = false;
        lock (_sync)
        {
            if (probeIntervalSeconds is double iv && iv is 0.5 or 1.0 or 2.0 or 5.0)
                _probeIntervalSeconds = iv;

            if (bufferCapacity is int cap && cap >= 10)
            {
                _bufferCapacity = cap;
                foreach (var h in _hosts) h.Stats.Capacity = cap;
            }

            if (updateInterface)
            {
                var nextIface = string.IsNullOrWhiteSpace(selectedInterface) ? null : selectedInterface.Trim();
                if (!string.Equals(_selectedInterface, nextIface, StringComparison.OrdinalIgnoreCase))
                {
                    _selectedInterface = nextIface;
                    restartNeeded = _monitoring;
                }
            }
            NotifyLocked();
        }

        if (restartNeeded)
        {
            StopMonitoring();
            StartMonitoring();
        }
    }

    public bool TryLoadGroupByName(string groupName)
    {
        PingTopTargetGroup? grp;
        lock (_sync)
        {
            grp = _groups.FirstOrDefault(g => string.Equals(g.Name, groupName.Trim(), StringComparison.OrdinalIgnoreCase));
        }
        if (grp is null) return false;
        AddTargetsFromText(string.Join("\n", grp.Targets));
        return true;
    }

    public PingTopTargetGroup SaveGroup(string name, IReadOnlyList<string>? explicitTargets = null)
    {
        var trimmed = (name ?? "").Trim();
        if (string.IsNullOrEmpty(trimmed) || trimmed.Contains('\n') || trimmed.Contains('\r'))
            throw new ArgumentException("请输入有效的单行目标组名称。");

        lock (_sync)
        {
            if (_groups.Any(g => string.Equals(g.Name, trimmed, StringComparison.OrdinalIgnoreCase)))
                throw new InvalidOperationException($"已存在同名目标组「{trimmed}」。");

            var targets = (explicitTargets ?? _hosts.Select(h => h.TargetInput).ToList())
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .ToList();
            if (targets.Count == 0)
                throw new InvalidOperationException("当前没有可保存的目标。");

            var grp = new PingTopTargetGroup(Guid.NewGuid().ToString(), trimmed, targets);
            _groups.Add(grp);
            _groupStorage.Save(_groups);
            _statusMessage = $"已保存常用目标组「{trimmed}」（{targets.Count} 项）。";
            NotifyLocked();
            return grp;
        }
    }

    public void RenameGroup(string groupId, string newName)
    {
        var trimmed = (newName ?? "").Trim();
        if (string.IsNullOrEmpty(trimmed) || trimmed.Contains('\n') || trimmed.Contains('\r'))
            throw new ArgumentException("请输入有效的单行名称。");

        lock (_sync)
        {
            if (_groups.Any(g => g.Id != groupId && string.Equals(g.Name, trimmed, StringComparison.OrdinalIgnoreCase)))
                throw new InvalidOperationException($"已存在同名目标组「{trimmed}」。");

            int idx = _groups.FindIndex(g => g.Id == groupId);
            if (idx < 0) return;
            _groups[idx] = _groups[idx] with { Name = trimmed };
            _groupStorage.Save(_groups);
            NotifyLocked();
        }
    }

    public void DeleteGroup(string groupId)
    {
        lock (_sync)
        {
            _groups.RemoveAll(g => g.Id == groupId);
            _groupStorage.Save(_groups);
            NotifyLocked();
        }
    }

    public async Task<(int Discovered, string? Error)> StartCidrDiscoveryAsync(string cidrRaw)
    {
        var (hosts, _, err) = CIDRExpander.ParseCIDR(cidrRaw);
        if (hosts is null)
            return (0, err ?? "CIDR 无效（最大支持 /22）。");

        CancellationTokenSource cts;
        string? sourceIp;
        lock (_sync)
        {
            if (_discovering) return (0, "主机发现正在进行中，请等待完成或先停止。");
            _discovering = true;
            _statusMessage = $"正在发现 {cidrRaw.Trim()} 在线主机（共 {hosts.Count} 个地址）…";
            cts = new CancellationTokenSource();
            _discoverCts = cts;
            sourceIp = WindowsAdapterInventory.ResolveSourceIPForInterface(_inventory, _selectedInterface);
            NotifyLocked();
        }

        try
        {
            using var prober = new IcmpProberSession(sourceIp, maxPacketsPerSecond: 128);
            var alive = new List<(int Index, string IP)>();
            var aliveLock = new object();

            for (int offset = 0; offset < hosts.Count; offset += 64)
            {
                cts.Token.ThrowIfCancellationRequested();
                int end = Math.Min(hosts.Count, offset + 64);
                var tasks = new List<Task>(end - offset);
                for (int i = offset; i < end; i++)
                {
                    int idx = i;
                    string ip = hosts[i];
                    tasks.Add(Task.Run(async () =>
                    {
                        var res = await prober.ProbeAsync(ip, TimeSpan.FromMilliseconds(700), 128, cts.Token);
                        if (res.Succeeded)
                        {
                            lock (aliveLock) alive.Add((idx, ip));
                        }
                    }, cts.Token));
                }
                await Task.WhenAll(tasks);
            }

            var ordered = alive.OrderBy(x => x.Index).Select(x => x.IP).ToList();
            if (ordered.Count > 0)
            {
                AddTargetsFromText(string.Join("\n", ordered));
            }
            lock (_sync)
            {
                _statusMessage = ordered.Count > 0
                    ? $"发现完成：{cidrRaw.Trim()} 共发现 {ordered.Count} 台在线主机。"
                    : $"发现完成：{cidrRaw.Trim()} 未发现响应 ICMP 的在线主机。";
            }
            return (ordered.Count, null);
        }
        catch (OperationCanceledException)
        {
            lock (_sync) _statusMessage = "已停止在线主机发现。";
            return (0, null);
        }
        catch (Exception ex)
        {
            lock (_sync) _statusMessage = $"主机发现失败：{ex.Message}";
            return (0, ex.Message);
        }
        finally
        {
            lock (_sync)
            {
                _discovering = false;
                _discoverCts?.Dispose();
                _discoverCts = null;
                NotifyLocked();
            }
        }
    }

    public void StopDiscovery()
    {
        CancellationTokenSource? cts;
        lock (_sync)
        {
            cts = _discoverCts;
            _discoverCts = null;
            _discovering = false;
        }
        try { cts?.Cancel(); cts?.Dispose(); } catch { }
    }

    public PingTopSnapshot GetSnapshot()
    {
        lock (_sync) return BuildSnapshotLocked();
    }

    private async Task MonitorLoopAsync(CancellationToken ct)
    {
        string? sourceIp;
        lock (_sync)
        {
            sourceIp = WindowsAdapterInventory.ResolveSourceIPForInterface(_inventory, _selectedInterface);
        }

        using var session = new IcmpProberSession(sourceIp, maxPacketsPerSecond: 100);
        lock (_sync) _activeSession = session;

        try
        {
            while (!ct.IsCancellationRequested)
            {
                double interval;
                bool paused;
                List<(string Id, string TargetInput, string? ResolvedIP)> batchTargets;

                lock (_sync)
                {
                    interval = _probeIntervalSeconds;
                    paused = _globallyPaused;
                    batchTargets = paused
                        ? []
                        : _hosts.Where(h => !h.IsPaused)
                                .Select(h => (h.Id, h.TargetInput, h.ResolvedIP))
                                .ToList();
                }

                if (paused || batchTargets.Count == 0)
                {
                    await Task.Delay(150, ct);
                    continue;
                }

                var sw = Stopwatch.StartNew();
                var timeout = TimeSpan.FromSeconds(Math.Clamp(interval * 0.9, 0.3, 2.0));

                for (int offset = 0; offset < batchTargets.Count; offset += 64)
                {
                    ct.ThrowIfCancellationRequested();
                    int end = Math.Min(batchTargets.Count, offset + 64);
                    var chunkResults = new List<(string Id, string? ResolvedIP, string? ResolveErr, IcmpProbeOutcome? Outcome)>();
                    var chunkLock = new object();

                    var tasks = new List<Task>(end - offset);
                    for (int i = offset; i < end; i++)
                    {
                        var item = batchTargets[i];
                        tasks.Add(Task.Run(async () =>
                        {
                            string? ip = item.ResolvedIP;
                            string? resolveErr = null;
                            if (string.IsNullOrEmpty(ip))
                            {
                                (ip, resolveErr) = await TargetValidator.ResolveIPv4Async(item.TargetInput, ct);
                            }

                            if (ip is null)
                            {
                                lock (chunkLock) chunkResults.Add((item.Id, null, resolveErr ?? "解析失败", null));
                                return;
                            }

                            var outcome = await session.ProbeAsync(ip, timeout, 128, ct);
                            lock (chunkLock) chunkResults.Add((item.Id, ip, null, outcome));
                        }, ct));
                    }

                    await Task.WhenAll(tasks);
                    ApplyProbeResults(chunkResults);
                }

                sw.Stop();
                double remainMs = Math.Max(50, interval * 1000.0 - sw.Elapsed.TotalMilliseconds);
                await Task.Delay((int)remainMs, ct);
            }
        }
        catch (OperationCanceledException)
        {
            // Expected on StopMonitoring
        }
        finally
        {
            lock (_sync)
            {
                if (ReferenceEquals(_activeSession, session)) _activeSession = null;
            }
        }
    }

    private void ApplyProbeResults(List<(string Id, string? ResolvedIP, string? ResolveErr, IcmpProbeOutcome? Outcome)> results)
    {
        var nowUtc = DateTimeOffset.UtcNow;
        lock (_sync)
        {
            var hostMap = _hosts.ToDictionary(h => h.Id, StringComparer.Ordinal);
            foreach (var r in results)
            {
                if (!hostMap.TryGetValue(r.Id, out var host)) continue;

                host.PrevLatestMs = host.Stats.LastMs;
                host.PrevMeanMs = host.Stats.MeanMs;
                host.PrevLossPct = host.Stats.Sent > 0 ? host.Stats.LossPercent : null;

                if (r.ResolveErr is not null)
                {
                    host.ResolveError = r.ResolveErr;
                    continue;
                }

                host.ResolveError = null;
                host.ResolvedIP = r.ResolvedIP;

                if (r.Outcome is null) continue;
                host.ProbeFailure = r.Outcome.Succeeded ? null : r.Outcome.ErrorMessage;
                host.Stats.Record(r.Outcome.Succeeded ? r.Outcome.RttMs : null, nowUtc);

                // In-flight baseline race protection: if packet was sent before baseline mark, advance baseline boundary
                if (_baseline is not null &&
                    r.Outcome.SentTimestampTicks < _baseline.UptimeTicks &&
                    _baseline.Boundaries.ContainsKey(host.Id))
                {
                    _baseline.Boundaries[host.Id] = new BaselineBoundary(
                        host.Stats.Sent,
                        host.Stats.Received,
                        host.Stats.LastMs,
                        host.Stats.MeanMs);
                }
            }

            NotifyLocked();
        }
    }

    private void NotifyLocked()
    {
        var snap = BuildSnapshotLocked();
        StateChanged?.Invoke(snap);
    }

    private PingTopSnapshot BuildSnapshotLocked()
    {
        var items = new List<PingHostItem>(_hosts.Count);
        int online = 0, abnormal = 0, pending = 0, paused = 0;

        foreach (var h in _hosts)
        {
            var stats = h.Stats.Snapshot();
            var state = HostMonitorStateExtensions.Classify(stats, h.IsPaused, _globallyPaused, h.ResolveError, h.ProbeFailure);

            int? iSent = null, iRecv = null;
            double? iLoss = null, bLast = null, bMean = null;
            if (_baseline is not null &&
                _baseline.Boundaries.TryGetValue(h.Id, out var start) &&
                stats.Sent >= start.Sent &&
                stats.Received >= start.Received)
            {
                iSent = stats.Sent - start.Sent;
                iRecv = stats.Received - start.Received;
                iLoss = iSent > 0 ? Math.Round((double)(iSent.Value - iRecv.Value) * 100.0 / iSent.Value, 2) : null;
                bLast = start.LatestMs;
                bMean = start.MeanMs;
            }

            var item = new PingHostItem(
                Id: h.Id,
                ImportOrder: h.ImportOrder,
                TargetInput: h.TargetInput,
                ResolvedIP: h.ResolvedIP,
                ResolveError: h.ResolveError,
                ProbeFailure: h.ProbeFailure,
                IsPaused: h.IsPaused,
                Checked: h.Checked,
                State: state,
                Stats: stats,
                IntervalSent: iSent,
                IntervalReceived: iRecv,
                IntervalLossPercent: iLoss,
                BaselineLatestMs: bLast,
                BaselineMeanMs: bMean,
                PreviousLatestMs: h.PrevLatestMs,
                PreviousMeanMs: h.PrevMeanMs,
                PreviousLossPercent: h.PrevLossPct,
                SubnetCidr: IPv4Math.Subnet24Cidr(h.ResolvedIP ?? h.TargetInput));

            items.Add(item);
            if (PingHandoverBuilder.IsOnline(item)) online++;
            if (state.IsAbnormal()) abnormal++;
            if (state == HostMonitorState.Pending) pending++;
            if (state == HostMonitorState.Paused) paused++;
        }

        return new PingTopSnapshot(
            Monitoring: _monitoring,
            GloballyPaused: _globallyPaused,
            Discovering: _discovering,
            ProbeIntervalSeconds: _probeIntervalSeconds,
            BufferCapacity: _bufferCapacity,
            SelectedInterface: _selectedInterface,
            BaselineDate: _baseline?.Date,
            StatusMessage: _statusMessage,
            LastRejectedInputs: _lastRejected.ToArray(),
            Items: items,
            Groups: _groups.ToArray(),
            TotalCount: items.Count,
            OnlineCount: online,
            AbnormalCount: abnormal,
            PendingCount: pending,
            PausedCount: paused);
    }

    public void Dispose()
    {
        StopMonitoring();
        StopDiscovery();
    }
}
