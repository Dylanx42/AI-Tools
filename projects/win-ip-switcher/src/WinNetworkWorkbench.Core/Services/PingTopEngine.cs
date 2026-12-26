using System.Diagnostics;
using System.Text;
using System.Text.Json;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Native;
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
    private static readonly JsonSerializerOptions ReadOptions = new(SettingsStore.JsonOptions)
    {
        AllowDuplicateProperties = false
    };
    private readonly object _sync = new();
    private readonly string _directory;
    private readonly string _filePath;
    internal Action? BeforeCommit { get; set; }
    private byte[]? _original;
    private Guid _version = Guid.NewGuid();
    private Guid? _legacyRead;
    private int _legacyReaders;
    private bool _readFailed;

    public PingTopTargetGroupStorage(string storageDirectory)
    {
        _directory = Directory.CreateDirectory(storageDirectory).FullName;
        _filePath = Path.Combine(_directory, "ping-top-target-groups-v1.json");
    }

    public IReadOnlyList<PingTopTargetGroup> Load()
    {
        lock (_sync)
        {
            var groups = Load(out var version);
            // 有未提交的旧读取时，新读取不能把旧编辑者的预期版本推进到不同的文件内容。
            bool conflict = _legacyReaders != 0 && _legacyRead != version;
            _legacyRead = conflict ? Guid.Empty : version;
            _legacyReaders = conflict ? 0 : Math.Min(2, _legacyReaders + 1);
            return groups;
        }
    }

    /// <summary>共享实例的编辑者应各自保留读取版本，并在保存时传回。</summary>
    public IReadOnlyList<PingTopTargetGroup> Load(out Guid version)
    {
        lock (_sync)
        {
            _readFailed = true;
            var bytes = ReadCurrent();
            List<PingTopTargetGroup> groups = [];
            if (bytes is not null)
            {
                // 兼容旧版带 BOM 的 UTF-8。损坏的字节、空文件和 JSON null 均不能当空组。
                ReadOnlySpan<byte> json = bytes;
                if (json.StartsWith(Encoding.UTF8.Preamble)) json = json[Encoding.UTF8.Preamble.Length..];
                groups = JsonSerializer.Deserialize<List<PingTopTargetGroup>>(json, ReadOptions)
                    ?? throw new JsonException("目标组文件必须是数组。");
                ValidateGroups(groups);
                for (int i = 0; i < groups.Count; i++)
                    groups[i] = groups[i] with
                    {
                        Name = groups[i].Name.Trim(),
                        Targets = Array.AsReadOnly(groups[i].Targets.ToArray())
                    };
            }
            if (!MatchesOriginal(bytes)) _version = Guid.NewGuid();
            _original = bytes;
            version = _version;
            _readFailed = false;
            return groups;
        }
    }

    private byte[]? ReadCurrent()
    {
        LocalFileSave.RejectLink(_directory);
        try
        {
            LocalFileSave.RejectLink(_filePath);
            using var file = new FileStream(_filePath, FileMode.Open, FileAccess.Read, FileShare.Read);
            long length = file.Length;
            if (length > MaxFileBytes)
                throw new InvalidOperationException("目标组文件超过 8 MiB 安全上限。");
            var bytes = new byte[(int)length];
            file.ReadExactly(bytes);
            return bytes;
        }
        catch (FileNotFoundException) { return null; }
    }

    public void Save(IReadOnlyList<PingTopTargetGroup> groups)
    {
        lock (_sync)
        {
            // 单个旧调用者可以连续保存。多次读取后无法辨认写入者，首次提交后必须重新读取。
            var expected = _legacyRead ?? (_original is null ? _version : Guid.Empty);
            var nextVersion = Save(groups, expected);
            _legacyRead = _legacyReaders > 1 ? null : nextVersion;
            _legacyReaders = 0;
        }
    }

    private bool MatchesOriginal(byte[]? bytes) =>
        _original is null ? bytes is null : bytes is not null && _original.AsSpan().SequenceEqual(bytes);

    /// <summary>仅保存基于指定版本的编辑，返回写入后的版本供下次编辑。</summary>
    public Guid Save(IReadOnlyList<PingTopTargetGroup> groups, Guid expectedVersion)
    {
        lock (_sync)
        {
            if (_readFailed)
                throw new InvalidOperationException("读取目标组失败，已禁止保存。请检查文件后重新加载。");
            if (expectedVersion != _version)
                throw new InvalidOperationException("目标组读取版本已失效，请重新加载后再编辑。");
            ValidateGroups(groups);
            var normalized = groups.Select(g => g with { Name = g.Name.Trim() }).ToArray();
            var bytes = JsonSerializer.SerializeToUtf8Bytes(normalized, SettingsStore.JsonOptions);
            if (bytes.Length > MaxFileBytes)
                throw new InvalidOperationException("目标组数据超过 8 MiB 安全上限。");

            LocalFileSave.Save(_filePath, _original, bytes, "目标组", BeforeCommit);
            _original = bytes;
            return _version = Guid.NewGuid();
        }
    }

    private static void ValidateGroups(IReadOnlyList<PingTopTargetGroup> groups)
    {
        var ids = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var g in groups)
        {
            if (g is null) throw new InvalidOperationException("目标组条目不能为空。");
            if (string.IsNullOrWhiteSpace(g.Id) || !ids.Add(g.Id))
                throw new InvalidOperationException($"目标组 ID 重复或为空：{g.Id}");
            var trimmedName = (g.Name ?? "").Trim();
            if (string.IsNullOrEmpty(trimmedName) || trimmedName.Contains('\n') || trimmedName.Contains('\r') || trimmedName.Contains('\0'))
                throw new InvalidOperationException("目标组名称不能为空且必须为单行文本。");
            if (!names.Add(trimmedName))
                throw new InvalidOperationException($"存在同名目标组：{trimmedName}");
            if (g.Targets is null || g.Targets.Count == 0 || g.Targets.Count > TargetValidator.MaxExpandedTargets ||
                g.Targets.Any(string.IsNullOrWhiteSpace))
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
        if ((hasBaseline ? item.IntervalLocalFailures ?? item.LocalFailures : item.LocalFailures) > 0) return false;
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
        _ => false
    };

    public static string ReviewReason(PingHostItem item, bool hasBaseline)
    {
        if (IsClean(item, hasBaseline)) return "—";
        if (item.State == HostMonitorState.Paused) return "已暂停";
        if (item.State == HostMonitorState.Pending)
            return item.Stats.Sent > 0 || item.ResolveError is not null || item.LocalFailures > 0
                ? "等待恢复后首次采样" : "尚未采样";
        if (item.State == HostMonitorState.ResolveError) return item.ResolveError ?? "DNS 解析失败";
        if (hasBaseline && item.IntervalSent is null) return "起点后加入或已清零";
        if (hasBaseline && item.IntervalSent == 0 && (item.IntervalLocalFailures ?? 0) == 0) return "起点后尚无样本";
        if (item.IcmpDetail is { } detail) return detail;
        int failures = hasBaseline ? item.IntervalLocalFailures ?? item.LocalFailures : item.LocalFailures;
        if (failures > 0)
            return $"本地探测失败 {failures} 次（不计入丢包），最近一次为 {item.LastLocalFailure ?? "未知"}";
        if (item.State == HostMonitorState.ProbeError) return item.ProbeFailure ?? "本地探测失败";
        if (item.State == HostMonitorState.Unreachable) return "ICMP 无响应";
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
    private static string CleanTsv(string s) =>
        ReportExporter.ProtectSpreadsheetText(s).Replace('\t', ' ').Replace('\r', ' ').Replace('\n', ' ');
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
        public HostMonitorState? IcmpState { get; set; }
        public string? IcmpDetail { get; set; }
        public bool AwaitingSample { get; set; }
        public long? LastSendTicks { get; set; }
        public TimeSpan? LastSampleInterval { get; set; }
        public TimeSpan? LastCompletedRoundDuration { get; set; }
        public int LocalFailures { get; set; }
        public string? LastLocalFailure { get; set; }
        public BaselineBoundary Boundary() =>
            new(Stats.Sent, Stats.Received, Stats.LastMs, Stats.MeanMs) { LocalFailures = this.LocalFailures };
        public bool IsPaused { get; set; }
        public long Revision { get; set; }
        public ProbeRun? ActiveSample { get; set; }
        public void InvalidateSample()
        {
            Revision++;
            ActiveSample?.Cancel();
        }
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
    private readonly ProbeServices _probes;
    private readonly SnapshotPublisher<PingTopSnapshot> _publisher = new();
    private readonly PingTopTargetGroupStorage? _groupStorage;
    private Guid _groupVersion;
    private PingTopTargetGroupStorage GroupStorage =>
        _groupStorage ?? throw new InvalidOperationException("当前会话未配置目标组存储。");
    private readonly List<MutableHost> _hosts = [];
    private List<PingTopTargetGroup> _groups = [];
    private List<RejectedTargetInput> _lastRejected = [];
    private BaselineState? _baseline;

    private ProbeRun? _monitor;
    private bool _disposed;
    internal Task Completion { get; private set; } = Task.CompletedTask;

    private int _importCounter;
    private bool _globallyPaused;
    private double _probeIntervalSeconds = 1.0;
    private int _bufferCapacity = 120;
    private string? _selectedInterface;
    private string? _statusMessage;

    public event Action<PingTopSnapshot>? StateChanged;

    public PingTopEngine(IAdapterInventory inventory, string storageDirectory)
        : this(inventory, ProbeServices.Windows)
    {
        try
        {
            if (string.IsNullOrWhiteSpace(storageDirectory) || !Path.IsPathFullyQualified(storageDirectory))
                throw new ArgumentException("需要有效的设置目录。");
            var storage = new PingTopTargetGroupStorage(storageDirectory);
            _groups = storage.Load(out _groupVersion).ToList();
            _groupStorage = storage;
        }
        catch (Exception ex) when (ex is ArgumentException or IOException or UnauthorizedAccessException
            or System.Security.SecurityException or NotSupportedException or JsonException or InvalidDataException
            or InvalidOperationException)
        {
            _statusMessage = $"读取目标组失败：{ex.Message}";
        }
    }

    internal PingTopEngine(IAdapterInventory inventory, ProbeServices probes)
    {
        _inventory = inventory;
        _probes = probes;
    }

    public bool IsMonitoring { get { lock (_sync) return _monitor is not null; } }
    public bool IsGloballyPaused { get { lock (_sync) return _globallyPaused; } }
    public bool IsDiscovering => false;
    public string? SelectedInterface { get { lock (_sync) return _selectedInterface; } }
    public int Count { get { lock (_sync) return _hosts.Count; } }

    public (int Added, int Duplicates, int Rejected) AddTargetsFromText(string rawText)
    {
        lock (_sync)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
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
            else
            {
                _statusMessage = "未输入目标。";
            }

            NotifyLocked();
            return (parsed.Targets.Count, parsed.DuplicateCount, parsed.Rejected.Count);
        }
    }

    public void StartMonitoring()
    {
        lock (_sync)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            if (_hosts.Count == 0)
            {
                _statusMessage = "列表为空，请先粘贴或导入探测目标。";
            }
            else if (_monitor is null)
            {
                StartLocked();
            }
            else if (_globallyPaused)
            {
                _globallyPaused = false;
                _statusMessage = "已恢复监控。";
            }
            else return;
            NotifyLocked();
        }
    }

    private void StartLocked()
    {
        // 新会话重新解析域名，旧地址的统计和起点不能参与核对。首次启动前标记的起点仍有效。
        ResetStatsLocked(_hosts.Where(h => (h.ResolvedIP is not null || h.ResolveError is not null)
            && !IPv4Math.TryParseIPv4(h.TargetInput, out _)));
        foreach (var host in _hosts) host.AwaitingSample = true;
        var run = _monitor = new ProbeRun();
        var iface = _selectedInterface;
        _statusMessage = _globallyPaused ? "已全局暂停采样。" : "正在监控…";
        Completion = Task.Run(() => MonitorLoopAsync(run, iface));
    }

    public void PauseOrResumeGlobal()
    {
        lock (_sync)
        {
            if (_monitor is null) return;
            _globallyPaused = !_globallyPaused;
            if (_globallyPaused)
                foreach (var host in _hosts)
                {
                    host.InvalidateSample();
                    host.AwaitingSample = true;
                }
            _statusMessage = _globallyPaused ? "已全局暂停采样。" : "已恢复采样。";
            NotifyLocked();
        }
    }

    private void CancelMonitorLocked()
    {
        _monitor?.Cancel();
        _monitor = null;
        _globallyPaused = false;
    }

    private void StopLocked()
    {
        CancelMonitorLocked();
        _baseline = null;
        ResetStatsLocked(_hosts);
    }

    /// <summary>立即撤销所有在途样本，保留已发布的结果和核对起点供导出。</summary>
    public void StopPreservingResults()
    {
        lock (_sync)
        {
            if (_monitor is null) return;
            CancelMonitorLocked();
            foreach (var host in _hosts) host.InvalidateSample();
            _statusMessage = "已停止监控，已保留采样结果和核对设置。";
            NotifyLocked();
        }
    }

    public void StopMonitoring()
    {
        lock (_sync)
        {
            if (_monitor is null) return;
            StopLocked();
            _statusMessage = "已停止监控。";
            NotifyLocked();
        }
    }

    public void ToggleHostPaused(string id)
    {
        lock (_sync)
        {
            if (_globallyPaused) return;
            var h = _hosts.FirstOrDefault(x => x.Id == id);
            if (h is null) return;
            h.IsPaused = !h.IsPaused;
            h.InvalidateSample();
            h.AwaitingSample = true;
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
            var host = _hosts.FirstOrDefault(h => h.Id == id);
            if (host is null) return;
            host.InvalidateSample();
            _hosts.Remove(host);
            _baseline?.Boundaries.Remove(id);
            if (_hosts.Count == 0)
            {
                StopLocked();
                _statusMessage = "目标列表已空。";
            }
            NotifyLocked();
        }
    }

    private void ResetStatsLocked(IEnumerable<MutableHost> hosts)
    {
        foreach (var h in hosts)
        {
            _baseline?.Boundaries.Remove(h.Id);
            h.InvalidateSample();
            h.Stats.Reset();
            h.ResolvedIP = IPv4Math.TryParseIPv4(h.TargetInput, out _) ? h.TargetInput : null;
            h.ResolveError = null;
            h.ProbeFailure = null;
            h.IcmpState = null;
            h.IcmpDetail = null;
            h.AwaitingSample = false;
            h.LastSendTicks = null;
            h.LastSampleInterval = null;
            h.LastCompletedRoundDuration = null;
            h.LocalFailures = 0;
            h.LastLocalFailure = null;
            h.PrevLatestMs = null;
            h.PrevMeanMs = null;
            h.PrevLossPct = null;
        }
    }

    public void ClearStats()
    {
        lock (_sync)
        {
            ResetStatsLocked(_hosts);
            _statusMessage = "已清零所有目标统计数据。";
            NotifyLocked();
        }
    }

    public void ClearAllTargets()
    {
        lock (_sync)
        {
            StopLocked();
            _hosts.Clear();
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
            if (_hosts.Count == 0) return;
            long boundaryTicks = Stopwatch.GetTimestamp();
            var b = new BaselineState
            {
                Date = DateTimeOffset.Now,
                UptimeTicks = boundaryTicks
            };
            foreach (var h in _hosts)
            {
                b.Boundaries[h.Id] = h.Boundary();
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
                    bool restart = _monitor is not null;
                    bool paused = _globallyPaused;
                    StopLocked();
                    _selectedInterface = nextIface;
                    if (restart)
                    {
                        _globallyPaused = paused;
                        StartLocked();
                    }
                }
            }
            NotifyLocked();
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

            var grp = new PingTopTargetGroup(Guid.NewGuid().ToString(), trimmed, targets.AsReadOnly());
            CommitGroupsLocked([.. _groups, grp]);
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
            var draft = _groups.ToList();
            draft[idx] = draft[idx] with { Name = trimmed };
            CommitGroupsLocked(draft);
            NotifyLocked();
        }
    }

    public void DeleteGroup(string groupId)
    {
        lock (_sync)
        {
            CommitGroupsLocked(_groups.Where(g => g.Id != groupId).ToList());
            NotifyLocked();
        }
    }

    private void CommitGroupsLocked(List<PingTopTargetGroup> draft)
    {
        _groupVersion = GroupStorage.Save(draft, _groupVersion);
        _groups = draft;
    }

    // 预览版不执行网段在线发现。保留旧调用签名及快照字段。
    public Task<(int Discovered, string? Error)> StartCidrDiscoveryAsync(string cidrRaw) =>
        Task.FromResult<(int, string?)>((0, "只读预览不提供网段在线发现。"));

    public void StopDiscovery() { }

    public PingTopSnapshot GetSnapshot()
    {
        lock (_sync) return BuildSnapshotLocked();
    }

    private sealed record SampleTarget(MutableHost Host, long Revision, string? ResolvedIP);
    private sealed record SampleResult(SampleTarget Target, string? ResolvedIP, string? ResolveErr, IcmpProbeOutcome? Outcome);

    private bool IsCurrentLocked(ProbeRun run, SampleTarget item) =>
        _monitor == run && !_globallyPaused && !item.Host.IsPaused && item.Host.Revision == item.Revision;

    private async Task<SampleResult?> SampleAsync(ProbeRun run, IIcmpSession session, SampleTarget item, TimeSpan timeout)
    {
        // 每批每个目标独占令牌。暂停整批或停止时逐个同步标记取消，回调在锁外完成。
        await using var sample = new ProbeRun();
        lock (_sync)
        {
            if (!IsCurrentLocked(run, item)) return null;
            item.Host.ActiveSample = sample;
        }

        var ip = item.ResolvedIP;
        try
        {
            if (ip is null)
            {
                // 解析预算独立于 ICMP，忽略取消的解析器也不能阻塞整批或回填迟到地址。
                try
                {
                    var resolved = await _probes.Resolve(item.Host.TargetInput, sample.Token)
                        .WaitAsync(TimeSpan.FromSeconds(2), sample.Token);
                    ip = resolved.IP;
                    if (ip is null) return new(item, null, resolved.Error ?? "解析失败", null);
                }
                catch (TimeoutException)
                {
                    lock (_sync) sample.Cancel();
                    return new(item, null, "DNS 解析超时。", null);
                }
                lock (_sync)
                    if (!IsCurrentLocked(run, item)) return null;
            }

            sample.Token.ThrowIfCancellationRequested();
            var outcome = await session.ProbeAsync(ip, timeout, 128, sample.Token);
            return new(item, ip, null, outcome.SentUtc.HasValue ? outcome : outcome with { SentUtc = DateTimeOffset.UtcNow });
        }
        catch (Exception)
        {
            lock (_sync)
                if (!IsCurrentLocked(run, item)) return null;
            throw;
        }
        finally
        {
            lock (_sync)
            {
                if (item.Host.ActiveSample == sample) item.Host.ActiveSample = null;
            }
        }
    }

    private async Task MonitorLoopAsync(ProbeRun run, string? iface)
    {
        await using var lifetime = run;
        var ct = run.Token;
        try
        {
            ct.ThrowIfCancellationRequested();
            var sourceIp = WindowsAdapterInventory.ResolveSourceIPForInterface(_inventory, iface);
            if (iface is not null && string.IsNullOrWhiteSpace(sourceIp))
                throw new InvalidOperationException($"所选出接口「{iface}」当前无可用运行 IPv4，请重新选择接口。");
            ct.ThrowIfCancellationRequested();
            using var session = _probes.Open(sourceIp);

            while (true)
            {
                double interval;
                SampleTarget[] targets;
                lock (_sync)
                {
                    if (_monitor != run) return;
                    interval = _probeIntervalSeconds;
                    targets = _globallyPaused ? [] : _hosts.Where(h => !h.IsPaused)
                        .Select(h => new SampleTarget(h, h.Revision, h.ResolvedIP)).ToArray();
                }

                if (targets.Length == 0)
                {
                    await Task.Delay(150, ct);
                    continue;
                }

                var sw = Stopwatch.StartNew();
                var timeout = TimeSpan.FromSeconds(Math.Clamp(interval * 0.9, 0.3, 2.0));
                int remainingTargets = targets.Length;
                foreach (var batch in targets.Chunk(64))
                {
                    ct.ThrowIfCancellationRequested();
                    var results = await Task.WhenAll(batch.Select(item => SampleAsync(run, session, item, timeout)));
                    remainingTargets -= batch.Length;
                    ApplyProbeResults(run, results, remainingTargets == 0 ? sw.Elapsed : null, targets);
                }

                double remaining = Math.Max(50, interval * 1000.0 - sw.Elapsed.TotalMilliseconds);
                await Task.Delay((int)remaining, ct);
            }
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        catch (Exception ex)
        {
            lock (_sync)
            {
                if (_monitor != run) return;
                StopLocked();
                _statusMessage = $"监控失败：{ex.Message}";
                NotifyLocked();
            }
        }
        finally
        {
            // 与 StopLocked 在同一把锁上交接取消源，退出的任务不能清除新会话。
            lock (_sync)
            {
                if (_monitor == run) StopLocked();
            }
        }
    }

    private void ApplyProbeResults(ProbeRun run, SampleResult?[] results, TimeSpan? roundDuration, SampleTarget[] targets)
    {
        lock (_sync)
        {
            if (_monitor != run) return;
            if (roundDuration.HasValue && targets.All(t => IsCurrentLocked(run, t)))
            {
                foreach (var target in targets) target.Host.LastCompletedRoundDuration = roundDuration;
            }
            bool changed = false;
            foreach (var r in results)
            {
                if (r is null || !IsCurrentLocked(run, r.Target)) continue;
                var host = r.Target.Host;
                changed = true;
                host.PrevLatestMs = host.Stats.LastMs;
                host.PrevMeanMs = host.Stats.MeanMs;
                host.PrevLossPct = host.Stats.Sent > 0 ? host.Stats.LossPercent : null;
                if (host.AwaitingSample) host.LastSendTicks = null;
                host.AwaitingSample = false;
                host.IcmpState = null;
                host.IcmpDetail = null;
                host.ProbeFailure = null;

                if (r.ResolveErr is not null)
                {
                    host.ResolveError = r.ResolveErr;
                    continue;
                }

                host.ResolveError = null;
                host.ResolvedIP = r.ResolvedIP;

                if (r.Outcome is not { } outcome) continue;
                if (outcome.IsLocalFailure)
                {
                    host.LocalFailures++;
                    host.LastLocalFailure = host.ProbeFailure = outcome.ErrorMessage ?? $"ICMP 状态 {outcome.Status}";
                }
                else
                {
                    bool matched = outcome.IsEcho && outcome.ResponderIP == r.ResolvedIP;
                    if (!matched)
                    {
                        host.IcmpState = outcome switch
                        {
                            { IsEcho: true } => HostMonitorState.UnexpectedResponder,
                            { IsDestinationUnreachable: true } => HostMonitorState.NetworkUnreachable,
                            { Status: IcmpReplyStatus.ReqTimedOut } => null, // 保留连续超时和部分丢包的判定。
                            _ => HostMonitorState.IcmpError
                        };
                        host.IcmpDetail = host.IcmpState switch
                        {
                            HostMonitorState.UnexpectedResponder => "应答地址与目标不一致。",
                            null => "最近一次 ICMP 请求超时。",
                            _ => $"{host.IcmpState.Value.DisplayLabel()}：{outcome.ErrorMessage ?? outcome.Status.ToString()}"
                        };
                    }
                    host.LastSampleInterval = host.LastSendTicks is long previous && outcome.SentTimestampTicks > previous
                        ? Stopwatch.GetElapsedTime(previous, outcome.SentTimestampTicks) : null;
                    host.LastSendTicks = outcome.SentTimestampTicks;
                    host.Stats.Record(matched ? outcome.RttMs : null, outcome.SentUtc!.Value);
                }

                // 起点前发出的在途样本只计入累计值。
                if (_baseline is not null &&
                    outcome.SentTimestampTicks < _baseline.UptimeTicks &&
                    _baseline.Boundaries.ContainsKey(host.Id))
                {
                    _baseline.Boundaries[host.Id] = host.Boundary();
                }
            }

            if (changed) NotifyLocked();
        }
    }

    private void NotifyLocked() => _publisher.Publish(StateChanged, BuildSnapshotLocked);

    private PingTopSnapshot BuildSnapshotLocked()
    {
        var items = new List<PingHostItem>(_hosts.Count);
        int online = 0, abnormal = 0, pending = 0, paused = 0;

        foreach (var h in _hosts)
        {
            var stats = h.Stats.Snapshot();
            // 暂停和恢复等待只描述运行中的调度，停止后展示最后一次已发布的结果。
            var state = _monitor is not null && (h.IsPaused || _globallyPaused) ? HostMonitorState.Paused
                : _monitor is not null && h.AwaitingSample ? HostMonitorState.Pending
                : h.IcmpState ?? HostMonitorStateExtensions.Classify(stats, false, false, h.ResolveError, h.ProbeFailure);

            int? iSent = null, iRecv = null, iFailures = null;
            double? iLoss = null, bLast = null, bMean = null;
            if (_baseline is not null &&
                _baseline.Boundaries.TryGetValue(h.Id, out var start) &&
                stats.Sent >= start.Sent &&
                stats.Received >= start.Received)
            {
                iSent = stats.Sent - start.Sent;
                iRecv = stats.Received - start.Received;
                iFailures = h.LocalFailures - start.LocalFailures;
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
                SubnetCidr: IPv4Math.Subnet24Cidr(h.ResolvedIP ?? h.TargetInput))
            {
                LocalFailures = h.LocalFailures,
                IntervalLocalFailures = iFailures,
                LastLocalFailure = h.LastLocalFailure,
                IcmpDetail = h.IcmpDetail,
                LastSampleInterval = h.LastSampleInterval,
                LastCompletedRoundDuration = h.LastCompletedRoundDuration
            };

            items.Add(item);
            if (PingHandoverBuilder.IsOnline(item)) online++;
            if (state.IsAbnormal()) abnormal++;
            if (state == HostMonitorState.Pending) pending++;
            if (state == HostMonitorState.Paused) paused++;
        }

        return new PingTopSnapshot(
            Monitoring: _monitor is not null,
            GloballyPaused: _globallyPaused,
            Discovering: false,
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
        lock (_sync)
        {
            if (_disposed) return;
            _disposed = true;
            _publisher.Invalidate();
            StateChanged = null;
            StopLocked();
        }
    }
}
