using System.Text.Json.Serialization;

namespace WinNetworkWorkbench.Core.Models;

public sealed record IPv4Configuration(
    string ConfigMethod,
    string Address,
    string SubnetMask,
    string Gateway,
    IReadOnlyList<string>? DnsServers = null)
{
    public static readonly IPv4Configuration Dhcp = new("DHCP", "", "", "");
    public static readonly IPv4Configuration Empty = new("Unknown", "", "", "");

    [JsonIgnore]
    public bool IsManual => string.Equals(ConfigMethod, "Manual", StringComparison.OrdinalIgnoreCase);

    [JsonIgnore]
    public bool IsDhcp => string.Equals(ConfigMethod, "DHCP", StringComparison.OrdinalIgnoreCase);

    [JsonIgnore]
    public bool HasUsableAddress =>
        !string.IsNullOrWhiteSpace(Address) &&
        !string.Equals(Address.Trim(), "0.0.0.0", StringComparison.Ordinal) &&
        Validation.IPv4Math.TryParseIPv4(Address.Trim(), out _);

    public bool ValueEquals(IPv4Configuration? other)
    {
        if (other is null) return false;
        if (!string.Equals(ConfigMethod, other.ConfigMethod, StringComparison.OrdinalIgnoreCase)) return false;
        if (IsDhcp) return true;
        return string.Equals(Address.Trim(), other.Address.Trim(), StringComparison.Ordinal)
            && string.Equals(SubnetMask.Trim(), other.SubnetMask.Trim(), StringComparison.Ordinal)
            && string.Equals(Gateway.Trim(), other.Gateway.Trim(), StringComparison.Ordinal);
    }

    public string SummaryText => IsDhcp
        ? "DHCP（自动获取）"
        : string.IsNullOrWhiteSpace(Gateway)
            ? $"{Address} / {SubnetMask}（无网关）"
            : $"{Address} / {SubnetMask} · 网关 {Gateway}";
}

public sealed record ManualIPv4(string Address, string SubnetMask, string Gateway)
{
    public static (ManualIPv4? Value, string? Error) Parse(string address, string mask, string? gateway)
    {
        var ip = (address ?? "").Trim();
        var sm = (mask ?? "").Trim();
        var gw = (gateway ?? "").Trim();

        if (!Validation.IPv4Math.TryParseIPv4(ip, out var ipVal) || ipVal == 0)
            return (null, "请输入有效的 IPv4 地址（不能为 0.0.0.0）。");
        if (!Validation.IPv4Math.IsValidSubnetMask(sm, out _))
            return (null, "请输入有效的连续子网掩码（例如 255.255.255.0）。");
        if (!string.IsNullOrEmpty(gw))
        {
            if (!Validation.IPv4Math.TryParseIPv4(gw, out var gwVal) || gwVal == 0)
                return (null, "默认网关格式无效，可留空表示无网关。");
        }

        return (new ManualIPv4(ip, sm, gw), null);
    }

    public IPv4Configuration ToConfiguration(IReadOnlyList<string>? preservedDns = null) =>
        new("Manual", Address, SubnetMask, Gateway, preservedDns);
}

public sealed record AdapterService(
    string Id,
    uint InterfaceIndex,
    ulong InterfaceLuid,
    string Name,
    string Description,
    string HardwareAddress,
    bool Enabled,
    bool IPv4Enabled,
    IPv4Configuration Config,
    IPv4Configuration Current,
    bool IsWiFi,
    bool IsEthernet,
    string? UsbProduct,
    bool? LinkActive,
    bool DevicePresent,
    DateTimeOffset? DhcpLeaseStartUtc = null,
    DateTimeOffset? DhcpLeaseExpiresUtc = null,
    string? CustomAlias = null)
{
    [JsonIgnore]
    public string RecoveryKey => Id;

    [JsonIgnore]
    public string DisplayName => !string.IsNullOrWhiteSpace(CustomAlias) ? CustomAlias! : Name;

    [JsonIgnore]
    public bool Wired => !IsWiFi && (IsEthernet || !string.IsNullOrEmpty(UsbProduct));

    [JsonIgnore]
    public bool SupportsIPv4Configuration => Wired || IsWiFi;

    [JsonIgnore]
    public bool CanConfigure => Enabled && IPv4Enabled;

    [JsonIgnore]
    public IPv4Configuration? RunningIPv4 =>
        CanConfigure && DevicePresent && LinkActive != false && Current.HasUsableAddress
            ? Current
            : null;

    [JsonIgnore]
    public IPv4Configuration? PendingStaticIPv4
    {
        get
        {
            if (!Config.IsManual || !Config.HasUsableAddress) return null;
            var run = RunningIPv4;
            if (run is null) return Config;
            bool same = string.Equals(run.Address, Config.Address, StringComparison.Ordinal)
                     && string.Equals(run.SubnetMask, Config.SubnetMask, StringComparison.Ordinal)
                     && string.Equals(run.Gateway, Config.Gateway, StringComparison.Ordinal);
            return same ? null : Config;
        }
    }

    public bool MatchesWriteIdentity(AdapterService other) =>
        string.Equals(Id, other.Id, StringComparison.OrdinalIgnoreCase)
        && InterfaceLuid == other.InterfaceLuid
        && IsWiFi == other.IsWiFi
        && string.Equals(HardwareAddress, other.HardwareAddress, StringComparison.OrdinalIgnoreCase);
}

public sealed record TunnelInterfaceInfo(
    string Name,
    string Description,
    uint InterfaceIndex,
    ulong InterfaceLuid,
    string IPv4Address,
    string SubnetMask);

public enum DefaultExitKind
{
    Interface,
    Absent,
    Unknown
}

public sealed record DefaultExit(
    DefaultExitKind Kind,
    string? InterfaceAlias,
    uint? InterfaceIndex,
    ulong? InterfaceLuid,
    bool IsWiFi,
    bool IsTunnel,
    string? Gateway,
    string? Reason = null)
{
    public static DefaultExit Absent() => new(DefaultExitKind.Absent, null, null, null, false, false, null);
    public static DefaultExit Unknown(string reason) => new(DefaultExitKind.Unknown, null, null, null, false, false, null, reason);

    public string DisplayLabel => Kind switch
    {
        DefaultExitKind.Absent => "无 IPv4 默认出口",
        DefaultExitKind.Unknown => string.IsNullOrWhiteSpace(Reason) ? "未知（安全拦截）" : $"未知（{Reason}）",
        DefaultExitKind.Interface when IsTunnel => $"隧道（{InterfaceAlias}）",
        DefaultExitKind.Interface when IsWiFi => $"无线（{InterfaceAlias}）",
        DefaultExitKind.Interface => $"有线（{InterfaceAlias}）",
        _ => "未知"
    };
}

public enum InterfaceRuntimeKind
{
    Disconnected,
    WaitingDhcp,
    NoLease,
    Ready,
    Unknown
}

public sealed record InterfaceRuntime(InterfaceRuntimeKind Kind, string? Address, string Text)
{
    public static InterfaceRuntime Disconnected() => new(InterfaceRuntimeKind.Disconnected, null, "链路未连接");
    public static InterfaceRuntime WaitingDhcp() => new(InterfaceRuntimeKind.WaitingDhcp, null, "等待 DHCP 租约…");
    public static InterfaceRuntime NoLease() => new(InterfaceRuntimeKind.NoLease, null, "未获取到 DHCP 租约");
    public static InterfaceRuntime Ready(string addr) => new(InterfaceRuntimeKind.Ready, addr, $"运行中 · {addr}");
    public static InterfaceRuntime Unknown(string msg = "状态待核对") => new(InterfaceRuntimeKind.Unknown, null, msg);
}

public sealed record IPv4Preset(
    string Id,
    string ServiceId,
    string Name,
    string Address,
    string Mask,
    string Router = "");

public enum OperationPhase
{
    Draft,
    Authorizing,
    Writing,
    Verified,
    Failed,
    Cancelled,
    Partial,
    Uncertain
}

public static class OperationPhaseExtensions
{
    public static bool IsBusy(this OperationPhase phase) =>
        phase is OperationPhase.Authorizing or OperationPhase.Writing;

    public static bool IsTerminal(this OperationPhase phase) =>
        phase is OperationPhase.Verified or OperationPhase.Failed or OperationPhase.Cancelled or OperationPhase.Partial or OperationPhase.Uncertain;

    public static string DisplayTitle(this OperationPhase phase) => phase switch
    {
        OperationPhase.Draft => "方案预览",
        OperationPhase.Authorizing => "等待系统授权",
        OperationPhase.Writing => "正在写入配置",
        OperationPhase.Verified => "已验证生效",
        OperationPhase.Failed => "操作失败",
        OperationPhase.Cancelled => "已取消",
        OperationPhase.Partial => "部分生效",
        OperationPhase.Uncertain => "结果待核对",
        _ => phase.ToString()
    };
}

public enum RouteActionKind
{
    None,
    Add,
    Remove
}

public sealed record RouteActionPlan(
    RouteActionKind Kind,
    RouteIntent? AddIntent = null,
    OwnedRoute? RemoveRoute = null)
{
    public static readonly RouteActionPlan None = new(RouteActionKind.None);
    [JsonIgnore]
    public bool NeedsPrivilege => Kind != RouteActionKind.None;
}

public sealed record SwitchPlan(
    string OperationId,
    string Title,
    AdapterService Service,
    IPv4Configuration Target,
    RouteActionPlan RouteAction,
    bool IsProbe = false,
    bool IsRestore = false,
    string? SavePresetName = null)
{
    [JsonIgnore]
    public bool NeedsWiFiConfirmation =>
        !IsProbe && Service.IsWiFi && !Target.ValueEquals(Service.Config);
}

public sealed record OperationEvent(DateTimeOffset Timestamp, string Title, string Detail);

public sealed record SwitchReport(
    string OperationId,
    string Title,
    OperationPhase Phase,
    string Summary,
    AdapterService Service,
    IPv4Configuration OriginalConfig,
    IPv4Configuration TargetConfig,
    RouteActionPlan RouteAction,
    bool IsProbe,
    bool IsRestore,
    DefaultExit? DefaultExitBefore,
    DefaultExit? DefaultExitAfter,
    InterfaceRuntime? ObservedRuntime,
    bool Observing,
    IReadOnlyList<OperationEvent> Events,
    DateTimeOffset CreatedAt,
    DateTimeOffset UpdatedAt);

public sealed record OperationSnapshot(
    string OperationId,
    string Title,
    OperationPhase Phase,
    string Summary,
    string ServiceId,
    string ServiceName,
    string HardwareAddress,
    bool IsWiFi,
    IPv4Configuration OriginalConfig,
    IPv4Configuration TargetConfig,
    string? RouteSummary,
    string? RouteDestination,
    string? RouteGateway,
    string? DefaultExitSummary,
    string? RuntimeSummary,
    IReadOnlyList<OperationEvent> Events,
    DateTimeOffset UpdatedAt);

public sealed record PendingRecoveryRecord(
    string ServiceKey,
    string AdapterName,
    IPv4Configuration Original,
    IPv4Configuration Target,
    DateTimeOffset CreatedAt);

public enum WorkbenchTheme
{
    System,
    Light,
    Dark
}

public enum WorkbenchIconKind
{
    Original,
    Pulse,
    Network,
    Radio,
    Compass,
    Lightning
}

public enum GlobalShortcutChoice
{
    Disabled = -1,
    CtrlAltI = 0,
    CtrlAltJ = 1,
    CtrlAltK = 2
}
