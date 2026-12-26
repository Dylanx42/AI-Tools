using System.Text.Json.Serialization;
using WinNetworkWorkbench.Core.Validation;

namespace WinNetworkWorkbench.Core.Models;

public sealed record IPv4Prefix(uint Network, int Bits)
{
    public static (IPv4Prefix? Value, string? Error) Parse(string raw)
    {
        var input = (raw ?? "").Trim();
        if (string.IsNullOrEmpty(input))
            return (null, "请输入 IPv4 主机地址或 CIDR 网段。");

        string ipPart;
        int bits;
        var slashIdx = input.IndexOf('/');
        if (slashIdx < 0)
        {
            ipPart = input;
            bits = 32;
        }
        else
        {
            ipPart = input[..slashIdx];
            var bitsPart = input[(slashIdx + 1)..];
            if (!int.TryParse(bitsPart, out bits) || bitsPart.StartsWith('+') || bitsPart.StartsWith('-'))
                return (null, $"CIDR 前缀长度无效：{input}");
        }

        if (bits < 1 || bits > 32)
            return (null, "临时路由禁止 /0 默认路由，前缀长度必须在 /1 至 /32 之间。");

        if (!IPv4Math.TryParseIPv4(ipPart, out var ip))
            return (null, $"无效的 IPv4 地址：{ipPart}");

        uint mask = IPv4Math.PrefixLengthToMask(bits);
        if ((ip & mask) != ip)
            return (null, $"CIDR 网段包含非零主机位：{input}（应为 {IPv4Math.FormatIPv4(ip & mask)}/{bits}）。");

        return (new IPv4Prefix(ip, bits), null);
    }

    [JsonIgnore]
    public uint Mask => IPv4Math.PrefixLengthToMask(Bits);

    [JsonIgnore]
    public uint Broadcast => Network | ~Mask;

    public bool Contains(uint ip) => (ip & Mask) == Network;

    public bool Overlaps(IPv4Prefix other)
    {
        uint commonMask = Bits <= other.Bits ? Mask : other.Mask;
        return (Network & commonMask) == (other.Network & commonMask);
    }

    public string ToCidrString() => $"{IPv4Math.FormatIPv4(Network)}/{Bits}";

    public override string ToString() => ToCidrString();
}

public sealed record RouteIntent(
    IPv4Prefix Prefix,
    string Gateway,
    ulong InterfaceLuid,
    uint InterfaceIndex,
    string InterfaceAlias)
{
    private static readonly IPv4Prefix[] ReservedPrefixes =
    [
        new(0x00000000u, 8),  // 0.0.0.0/8
        new(0x7F000000u, 8),  // 127.0.0.0/8
        new(0xA9FE0000u, 16), // 169.254.0.0/16
        new(0xE0000000u, 4),  // 224.0.0.0/4
        new(0xF0000000u, 4),  // 240.0.0.0/4
    ];

    public static (RouteIntent? Value, string? Error) Create(
        AdapterService service,
        string destinationRaw,
        string gatewayRaw)
    {
        if (!service.Wired)
            return (null, "临时路由仅支持有线维护接口，不支持无线 Wi-Fi 接口。");

        var (prefix, prefixErr) = IPv4Prefix.Parse(destinationRaw);
        if (prefix is null)
            return (null, prefixErr);

        foreach (var reserved in ReservedPrefixes)
        {
            if (prefix.Overlaps(reserved))
                return (null, $"目的网段 {prefix} 与系统保留网段 {reserved} 重叠，已拒绝。");
        }

        var gw = (gatewayRaw ?? "").Trim();
        if (!IPv4Math.TryParseIPv4(gw, out var hop))
            return (null, "临时路由必须提供有效的下一跳 IPv4 地址。");

        if (hop == 0 || hop >= 0xE0000000u || (hop >> 24) == 127)
            return (null, "下一跳必须是有效的单播 IPv4 地址（不能为 0.0.0.0、环回或组播地址）。");

        if (prefix.Contains(hop))
            return (null, $"下一跳 {gw} 不能位于目的网段 {prefix} 内部。");

        return (new RouteIntent(prefix, gw, service.InterfaceLuid, service.InterfaceIndex, service.Name), null);
    }
}

public sealed record KernelRouteEntry(
    IPv4Prefix Prefix,
    string Gateway,
    uint InterfaceIndex,
    ulong InterfaceLuid,
    string InterfaceAlias,
    uint Protocol,
    uint Origin,
    uint Metric,
    bool IsTunnel,
    bool IsLoopback)
{
    [JsonIgnore]
    public bool IsDefault => Prefix.Network == 0 && Prefix.Bits == 0;

    [JsonIgnore]
    public bool IsDirect => string.IsNullOrEmpty(Gateway) || Gateway == "0.0.0.0";
}

public sealed record OwnedRoute(
    string OperationId,
    string ServiceKey,
    string Mac,
    RouteIntent Intent,
    uint Marker,
    uint AssignedMetric,
    KernelRouteEntry? Confirmed)
{
    public const uint NetMgmtProtocol = 3; // MIB_IPPROTO_NETMGMT
    public const uint ManualOrigin = 1;    // NlroManual

    public bool Matches(KernelRouteEntry entry)
    {
        if (entry.Prefix != Intent.Prefix) return false;
        if (!string.Equals(entry.Gateway, Intent.Gateway, StringComparison.Ordinal)) return false;
        if (entry.InterfaceLuid != Intent.InterfaceLuid) return false;
        if (entry.Metric != AssignedMetric) return false;
        if (entry.Protocol != NetMgmtProtocol) return false;
        if (Confirmed is not null)
        {
            if (entry.Origin != Confirmed.Origin) return false;
            if (entry.InterfaceIndex != Confirmed.InterfaceIndex) return false;
        }
        return true;
    }
}
