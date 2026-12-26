using System.Text.Json.Serialization;

namespace WinNetworkWorkbench.Core.Models;

public sealed record IPv4Prefix(uint Network, int Bits)
{
    public bool Contains(uint ip) => Bits is >= 0 and <= 32
        && (ip & Validation.IPv4Math.PrefixLengthToMask(Bits)) == Network;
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
