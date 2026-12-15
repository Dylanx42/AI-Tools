using System.Text.Json.Serialization;

namespace WinNetworkWorkbench.Core.Models;

// ==================== PingTop Models ====================

public sealed record PingSample(int Seq, DateTimeOffset TimestampUtc, double? RttMs);

public sealed record RollingPingStats(
    int Sent,
    int Received,
    double? LastMs,
    double? MinMs,
    double? AvgMs,
    double? MaxMs,
    double? StdDevMs,
    IReadOnlyList<PingSample> Samples)
{
    public static readonly RollingPingStats Empty = new(0, 0, null, null, null, null, null, []);

    [JsonIgnore]
    public int Lost => Math.Max(0, Sent - Received);

    [JsonIgnore]
    public double LossPercent => Sent > 0 ? (double)Lost * 100.0 / Sent : 0.0;
}

public enum HostMonitorState
{
    Pending,
    Alive,
    Degraded,
    Unreachable,
    ResolveError,
    ProbeError,
    Paused
}

public static class HostMonitorStateExtensions
{
    public static bool IsAbnormal(this HostMonitorState s) =>
        s is HostMonitorState.Degraded or HostMonitorState.Unreachable or HostMonitorState.ResolveError or HostMonitorState.ProbeError;

    public static string DisplayLabel(this HostMonitorState s) => s switch
    {
        HostMonitorState.Pending => "未测",
        HostMonitorState.Alive => "正常",
        HostMonitorState.Degraded => "有丢包",
        HostMonitorState.Unreachable => "ICMP 无响应",
        HostMonitorState.ResolveError => "解析失败",
        HostMonitorState.ProbeError => "本地失败",
        HostMonitorState.Paused => "已暂停",
        _ => s.ToString()
    };

    public static HostMonitorState Classify(
        RollingPingStats stats,
        bool isPaused,
        bool globallyPaused,
        string? resolveError,
        string? probeFailure)
    {
        if (isPaused || globallyPaused) return HostMonitorState.Paused;
        if (!string.IsNullOrEmpty(resolveError)) return HostMonitorState.ResolveError;
        if (!string.IsNullOrEmpty(probeFailure)) return HostMonitorState.ProbeError;
        if (stats.Sent == 0) return HostMonitorState.Pending;
        if (stats.Received == 0) return HostMonitorState.Unreachable;

        var samples = stats.Samples;
        if (samples.Count >= 3 &&
            samples[^1].RttMs is null &&
            samples[^2].RttMs is null &&
            samples[^3].RttMs is null)
        {
            return HostMonitorState.Unreachable;
        }

        int recentCount = Math.Min(10, samples.Count);
        int recentLost = 0;
        for (int i = samples.Count - recentCount; i < samples.Count; i++)
        {
            if (samples[i].RttMs is null) recentLost++;
        }
        double recentLossPct = recentCount > 0 ? (double)recentLost * 100.0 / recentCount : 0.0;

        if (stats.LossPercent >= 10.0 || recentLossPct >= 20.0 || stats.LastMs is null)
            return HostMonitorState.Degraded;

        return HostMonitorState.Alive;
    }
}

public enum PingResultFilter
{
    All,
    Online,
    Clean,
    Review,
    Abnormal
}

public sealed record BaselineBoundary(int Sent, int Received, double? LatestMs, double? MeanMs);

public sealed record PingHostItem(
    string Id,
    int ImportOrder,
    string TargetInput,
    string? ResolvedIP,
    string? ResolveError,
    string? ProbeFailure,
    bool IsPaused,
    bool Checked,
    HostMonitorState State,
    RollingPingStats Stats,
    int? IntervalSent,
    int? IntervalReceived,
    double? IntervalLossPercent,
    double? BaselineLatestMs,
    double? BaselineMeanMs,
    double? PreviousLatestMs,
    double? PreviousMeanMs,
    double? PreviousLossPercent,
    string? SubnetCidr);

public sealed record RejectedTargetInput(string Input, string Reason);

public sealed record PingTopTargetGroup(string Id, string Name, IReadOnlyList<string> Targets);

public sealed record PingChecklistResult(
    int TotalEntries,
    int ValidEntries,
    int MatchedCount,
    int UnmatchedCount,
    int DuplicateCount,
    int InvalidCount,
    int QuotedCount,
    int QuoteErrorCount,
    IReadOnlyList<string> MatchedItemIds,
    IReadOnlyList<string> UnmatchedTargets,
    IReadOnlyList<string> InvalidExamples);

public sealed record PingHandoverRow(
    string Target,
    string ResolvedIP,
    string StateLabel,
    string Verdict,
    string ReviewReason,
    int CumulativeSent,
    int CumulativeReceived,
    int EffectiveSent,
    int EffectiveReceived,
    int EffectiveLost,
    double CumulativeLossPercent,
    double? LastMs,
    double? AvgMs,
    double? MinMs,
    double? MaxMs,
    double? StdDevMs);

public sealed record PingHandoverSnapshot(
    DateTimeOffset SnapshotTime,
    DateTimeOffset? BaselineTime,
    string ScopeDescription,
    string FilterDescription,
    int TotalCount,
    int OnlineCount,
    int CleanCount,
    int ReviewCount,
    int AbnormalCount,
    IReadOnlyList<string> OnlineIPs,
    IReadOnlyList<string> CleanTargets,
    IReadOnlyList<string> ReviewTargets,
    string SummaryText,
    string TsvText,
    IReadOnlyList<PingHandoverRow> Rows);

// ==================== MTR Models ====================

public enum MtrDiagnosisSeverity
{
    Healthy,
    RateLimitedIntermediate,
    PathDegraded,
    TargetUnreachable,
    PartialBlind
}

public sealed record MtrDiagnosis(
    MtrDiagnosisSeverity Severity,
    string Title,
    string Summary,
    int? SuspectHop);

public sealed record MtrHopRow(
    int Hop,
    string? Address,
    string? Hostname,
    string? ScopeLabel,
    bool IsTarget,
    double? DiscoveryMs,
    int Sent,
    int Received,
    double? LossPercent,
    double? LastMs,
    double? AvgMs,
    double? BestMs,
    double? WorstMs,
    double? StdDevMs);

public sealed record ClashRouteEvidence(
    string Domain,
    string SourceIP,
    int SourcePort,
    string Rule,
    string RulePayload,
    IReadOnlyList<string> Chains,
    string ControlEndpoint,
    DateTimeOffset CheckedAt);

public sealed record MtrStateSnapshot(
    bool Running,
    string Phase,
    string TargetInput,
    string? ResolvedIP,
    string? SelectedInterface,
    string? EffectiveDevice,
    string? EstimatedDevice,
    string EngineMode,
    int CurrentRound,
    int? RoundLimit,
    bool ResolvePtr,
    IReadOnlyList<MtrHopRow> Hops,
    MtrDiagnosis? Diagnosis,
    ClashRouteEvidence? ClashEvidence,
    bool ClashChecking,
    string? ClashError,
    string? ErrorMessage,
    string EquivalentCommand,
    bool IndependentEndpointFallback);

// ==================== Nmap / Port Scan Models ====================

public enum PortStateKind
{
    Open,
    Closed,
    Filtered,
    OpenFiltered,
    Unknown
}

public sealed record PortScanEntry(
    int Port,
    string Protocol,
    PortStateKind State,
    string StateRaw,
    string Service,
    string Version,
    string Reason);

public sealed record HostPortScanResult(
    string Address,
    string? Hostname,
    string Status,
    string StatusReason,
    IReadOnlyList<PortScanEntry> Ports);

public sealed record NmapSafetyCheck(
    bool Allowed,
    bool RequiresConfirmation,
    string? RejectReason,
    IReadOnlyList<string> Warnings,
    string ConfirmationSignature,
    int TargetCount,
    int PortCount,
    int TotalProbes);

public sealed record NmapStateSnapshot(
    bool Running,
    string TargetInput,
    string PresetId,
    string PortSpec,
    bool ServiceVersion,
    string? SelectedInterface,
    string? ResultInterface,
    bool HasNmapBinary,
    string EngineLabel,
    NmapSafetyCheck? PendingConfirmation,
    IReadOnlyList<HostPortScanResult> Hosts,
    double? ElapsedSeconds,
    string? Summary,
    string? ErrorMessage,
    string EquivalentCommand);

// ==================== Joint Diagnosis Models ====================

public enum JointStepStatus
{
    Pending,
    Running,
    Completed,
    Failed,
    Cancelled
}

public sealed record JointDiagnosisConclusion(
    string OverallSummary,
    string ReachabilityLayer,
    string PathLayer,
    string ServiceLayer,
    IReadOnlyList<string> FalsePositiveChecks);

public sealed record JointStateSnapshot(
    bool Running,
    string TargetInput,
    string? ResolvedIP,
    string PortSpec,
    string? SelectedInterface,
    JointStepStatus ReachabilityStep,
    JointStepStatus PathStep,
    JointStepStatus PortStep,
    JointStepStatus ConclusionStep,
    RollingPingStats? PingStats,
    IReadOnlyList<MtrHopRow> Hops,
    MtrDiagnosis? PathDiagnosis,
    HostPortScanResult? PortResult,
    JointDiagnosisConclusion? Conclusion,
    LocalNetworkContext? CapturedContext,
    string? ErrorMessage,
    IReadOnlyList<string> EquivalentCommands);

// ==================== Context, Tools & Report Models ====================

public sealed record DiagnosticInterfaceOption(
    string Id,
    string Name,
    string DisplayName,
    string IPv4Address,
    uint InterfaceIndex,
    ulong InterfaceLuid,
    bool IsWiFi,
    bool IsTunnel,
    bool IsDefault);

public sealed record LocalNetworkContext(
    DateTimeOffset CapturedAt,
    DefaultExit DefaultExit,
    IReadOnlyList<TunnelInterfaceInfo> Tunnels,
    IReadOnlyList<DiagnosticInterfaceOption> Interfaces,
    string? SelectedInterface)
{
    public string DiagnosticRouteScope(string? ifaceName) =>
        string.IsNullOrWhiteSpace(ifaceName)
            ? $"系统自动选路（当前本机默认出口：{DefaultExit.DisplayLabel}）；实际出接口与回程路径未实测。"
            : $"手动指定出接口「{ifaceName}」（当前本机默认出口：{DefaultExit.DisplayLabel}）；目标回程路径未实测。";
}

public sealed record ToolInventory(
    string? TracertPath,
    string? NmapPath,
    string? NetshPath,
    string? RoutePath);

public sealed record DiagnosticReportRow(Dictionary<string, string> Cells);

public sealed record DiagnosticReportPayload(
    DateTimeOffset GeneratedAt,
    string Module,
    string LocalContextSummary,
    int SampleCount,
    IReadOnlyList<string> EquivalentCommands,
    IReadOnlyList<string> Headers,
    IReadOnlyList<DiagnosticReportRow> Rows,
    IReadOnlyList<string> Conclusions,
    string Disclaimer);
