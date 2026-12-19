using System.Diagnostics;
using System.Net;
using System.Runtime.InteropServices;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Validation;

namespace WinNetworkWorkbench.Core.Native;

public enum IcmpReplyStatus : uint
{
    Success = 0,
    DestNetUnreachable = 11002,
    DestHostUnreachable = 11003,
    DestProtUnreachable = 11004,
    DestPortUnreachable = 11005,
    NoResources = 11006,
    BadOption = 11007,
    HwError = 11008,
    PacketTooBig = 11009,
    ReqTimedOut = 11010,
    BadReq = 11011,
    BadRoute = 11012,
    TtlExpiredTransit = 11013,
    TtlExpiredReassem = 11014,
    ParamProblem = 11015,
    SourceQuench = 11016,
    DestUnreachable = 11040,
    GeneralFailure = 11050
}

public sealed record NativeIcmpReply(
    bool Succeeded,
    IcmpReplyStatus Status,
    string? ResponderIP,
    double RttMs,
    int? ReplyTtl,
    int Win32Error);

public sealed record AdapterLeaseInfo(
    string AdapterGuid,
    uint InterfaceIndex,
    bool DhcpEnabled,
    DateTimeOffset? LeaseObtainedUtc,
    DateTimeOffset? LeaseExpiresUtc);

public static class IpHelperNative
{
    private const ushort AF_INET = 2;
    private const uint NO_ERROR = 0;
    private const uint ERROR_BUFFER_OVERFLOW = 111;

    private static readonly byte[] DefaultPayload = "WINNETWB-ICMP-ECHO-PROBE-2026"u8.ToArray();

    /// <summary>
    /// Unprivileged Windows ICMP Echo using IcmpSendEcho2Ex (iphlpapi.dll).
    /// Supports optional source IP binding and custom TTL (1..255) without administrator rights.
    /// </summary>
    public static NativeIcmpReply SendIcmpEcho(
        string destinationIP,
        string? sourceIP,
        int timeoutMs,
        byte ttl = 128,
        byte[]? payload = null)
    {
        if (!IPv4Math.TryParseIPv4(destinationIP, out var dstHost))
            return new NativeIcmpReply(false, IcmpReplyStatus.BadReq, null, 0, null, 87);

        uint dstNet = IPv4Math.ToNetworkOrder(dstHost);
        uint srcNet = 0;
        if (!string.IsNullOrWhiteSpace(sourceIP))
        {
            if (!IPv4Math.TryParseIPv4(sourceIP.Trim(), out var srcHost))
                return new NativeIcmpReply(false, IcmpReplyStatus.BadReq, null, 0, null, 87);
            srcNet = IPv4Math.ToNetworkOrder(srcHost);
        }

        IntPtr handle = IcmpCreateFile();
        if (handle == IntPtr.Zero || handle == new IntPtr(-1))
        {
            int err = Marshal.GetLastWin32Error();
            return new NativeIcmpReply(false, IcmpReplyStatus.GeneralFailure, null, 0, null, err);
        }

        try
        {
            var data = payload ?? DefaultPayload;
            var opts = new IP_OPTION_INFORMATION
            {
                Ttl = ttl,
                Tos = 0,
                Flags = 0,
                OptionsSize = 0,
                OptionsData = IntPtr.Zero
            };

            int replySize = Math.Max(Marshal.SizeOf<ICMP_ECHO_REPLY>() + data.Length + 64, 512);
            IntPtr replyBuf = Marshal.AllocHGlobal(replySize);
            try
            {
                var sw = Stopwatch.StartNew();
                uint count = IcmpSendEcho2Ex(
                    handle,
                    IntPtr.Zero,
                    IntPtr.Zero,
                    IntPtr.Zero,
                    srcNet,
                    dstNet,
                    data,
                    (ushort)data.Length,
                    ref opts,
                    replyBuf,
                    (uint)replySize,
                    (uint)Math.Clamp(timeoutMs, 100, 10000));
                sw.Stop();
                double elapsedMs = Math.Max(0.01, sw.Elapsed.TotalMilliseconds);

                if (count > 0)
                {
                    var reply = Marshal.PtrToStructure<ICMP_ECHO_REPLY>(replyBuf);
                    var status = (IcmpReplyStatus)reply.Status;
                    string? responder = reply.Address != 0
                        ? IPv4Math.FormatIPv4(IPv4Math.FromNetworkOrder(reply.Address))
                        : null;
                    // Prefer high-resolution stopwatch RTT when kernel integer RTT matches within 1.5ms,
                    // ensuring sub-ms precision (e.g. loopback) while avoiding scheduler spikes.
                    double rtt = reply.RoundTripTime == 0
                        ? Math.Min(elapsedMs, 0.99)
                        : Math.Abs(elapsedMs - reply.RoundTripTime) <= 2.0
                            ? elapsedMs
                            : reply.RoundTripTime;
                    bool ok = status == IcmpReplyStatus.Success;
                    return new NativeIcmpReply(ok, status, responder, Math.Round(rtt, 3), reply.Options.Ttl, 0);
                }

                int win32Err = Marshal.GetLastWin32Error();
                var mapped = Enum.IsDefined(typeof(IcmpReplyStatus), (uint)win32Err)
                    ? (IcmpReplyStatus)win32Err
                    : IcmpReplyStatus.ReqTimedOut;

                // Some TTL expired responses populate reply buffer even when count == 0 on certain builds
                if (win32Err == (int)IcmpReplyStatus.TtlExpiredTransit)
                {
                    var reply = Marshal.PtrToStructure<ICMP_ECHO_REPLY>(replyBuf);
                    string? responder = reply.Address != 0
                        ? IPv4Math.FormatIPv4(IPv4Math.FromNetworkOrder(reply.Address))
                        : null;
                    return new NativeIcmpReply(false, IcmpReplyStatus.TtlExpiredTransit, responder, Math.Round(elapsedMs, 3), reply.Options.Ttl, win32Err);
                }

                return new NativeIcmpReply(false, mapped, null, Math.Round(elapsedMs, 3), null, win32Err);
            }
            finally
            {
                Marshal.FreeHGlobal(replyBuf);
            }
        }
        finally
        {
            IcmpCloseHandle(handle);
        }
    }

    public static IReadOnlyList<KernelRouteEntry> ReadIPv4RoutingTable(
        IReadOnlyDictionary<ulong, (string Alias, bool IsTunnel, bool IsLoopback)>? ifaceHints = null)
    {
        uint err = GetIpForwardTable2(AF_INET, out IntPtr tablePtr);
        if (err != NO_ERROR || tablePtr == IntPtr.Zero)
            throw new InvalidOperationException($"读取 Windows IPv4 路由表失败（错误码 {err}）。");

        try
        {
            int numEntries = Marshal.ReadInt32(tablePtr);
            int rowSize = Marshal.SizeOf<MIB_IPFORWARD_ROW2>();
            // MIB_IPFORWARD_TABLE2 has NumEntries (4B) + 4B alignment padding before Table[0] (8B aligned InterfaceLuid)
            int tableOffset = 8;
            var result = new List<KernelRouteEntry>(numEntries);

            for (int i = 0; i < numEntries; i++)
            {
                IntPtr rowPtr = IntPtr.Add(tablePtr, tableOffset + i * rowSize);
                var row = Marshal.PtrToStructure<MIB_IPFORWARD_ROW2>(rowPtr);

                if (row.DestinationPrefix.Prefix.si_family != AF_INET)
                    continue;

                uint netHost = IPv4Math.FromNetworkOrder(row.DestinationPrefix.Prefix.Ipv4Addr);
                int prefixLen = row.DestinationPrefix.PrefixLength;
                uint mask = IPv4Math.PrefixLengthToMask(prefixLen);
                uint maskedNet = netHost & mask;

                string gw = row.NextHop.si_family == AF_INET && row.NextHop.Ipv4Addr != 0
                    ? IPv4Math.FormatIPv4(IPv4Math.FromNetworkOrder(row.NextHop.Ipv4Addr))
                    : "0.0.0.0";

                string alias = "";
                bool isTunnel = false;
                bool isLoopback = row.Loopback != 0;

                if (ifaceHints is not null && ifaceHints.TryGetValue(row.InterfaceLuid, out var hint))
                {
                    alias = hint.Alias;
                    isTunnel = hint.IsTunnel;
                    isLoopback = isLoopback || hint.IsLoopback;
                }
                else
                {
                    alias = GetInterfaceAliasFromLuid(row.InterfaceLuid) ?? $"if{row.InterfaceIndex}";
                }

                result.Add(new KernelRouteEntry(
                    Prefix: new IPv4Prefix(maskedNet, prefixLen),
                    Gateway: gw,
                    InterfaceIndex: row.InterfaceIndex,
                    InterfaceLuid: row.InterfaceLuid,
                    InterfaceAlias: alias,
                    Protocol: row.Protocol,
                    Origin: row.Origin,
                    Metric: row.Metric,
                    IsTunnel: isTunnel,
                    IsLoopback: isLoopback));
            }

            return result;
        }
        finally
        {
            FreeMibTable(tablePtr);
        }
    }

    public static uint? GetIPv4InterfaceMetric(ulong interfaceLuid)
    {
        var row = new MIB_IPINTERFACE_ROW
        {
            Family = AF_INET,
            InterfaceLuid = interfaceLuid
        };
        uint err = GetIpInterfaceEntry(ref row);
        return err == NO_ERROR ? row.Metric : null;
    }

    public static void CreateIPv4Route(RouteIntent intent, uint metric)
    {
        InitializeIpForwardEntry(out var row);
        row.InterfaceLuid = intent.InterfaceLuid;
        row.InterfaceIndex = intent.InterfaceIndex;
        row.DestinationPrefix.Prefix.si_family = AF_INET;
        row.DestinationPrefix.Prefix.Ipv4Addr = IPv4Math.ToNetworkOrder(intent.Prefix.Network);
        row.DestinationPrefix.PrefixLength = (byte)intent.Prefix.Bits;

        if (!IPv4Math.TryParseIPv4(intent.Gateway, out var gwHost))
            throw new ArgumentException("无效的路由下一跳地址。");

        row.NextHop.si_family = AF_INET;
        row.NextHop.Ipv4Addr = IPv4Math.ToNetworkOrder(gwHost);
        row.Metric = metric;
        row.Protocol = OwnedRoute.NetMgmtProtocol;
        row.ValidLifetime = 0xFFFFFFFF;
        row.PreferredLifetime = 0xFFFFFFFF;

        uint err = CreateIpForwardEntry2(ref row);
        if (err != NO_ERROR)
            throw new InvalidOperationException($"添加 Windows 临时路由失败（错误码 {err}）。");
    }

    public static void DeleteIPv4Route(OwnedRoute owned)
    {
        InitializeIpForwardEntry(out var row);
        row.InterfaceLuid = owned.Intent.InterfaceLuid;
        row.InterfaceIndex = owned.Intent.InterfaceIndex;
        row.DestinationPrefix.Prefix.si_family = AF_INET;
        row.DestinationPrefix.Prefix.Ipv4Addr = IPv4Math.ToNetworkOrder(owned.Intent.Prefix.Network);
        row.DestinationPrefix.PrefixLength = (byte)owned.Intent.Prefix.Bits;

        if (!IPv4Math.TryParseIPv4(owned.Intent.Gateway, out var gwHost))
            throw new ArgumentException("无效的路由下一跳地址。");

        row.NextHop.si_family = AF_INET;
        row.NextHop.Ipv4Addr = IPv4Math.ToNetworkOrder(gwHost);

        uint err = DeleteIpForwardEntry2(ref row);
        if (err != NO_ERROR)
            throw new InvalidOperationException($"删除 Windows 临时路由失败（错误码 {err}）。");
    }

    public static string? GetInterfaceAliasFromLuid(ulong luid)
    {
        char[] buf = new char[257];
        ulong copy = luid;
        uint err = ConvertInterfaceLuidToAlias(ref copy, buf, (nuint)buf.Length);
        if (err != NO_ERROR) return null;
        int nul = Array.IndexOf(buf, '\0');
        return nul >= 0 ? new string(buf, 0, nul) : new string(buf);
    }

    public static ulong? GetInterfaceLuidFromIndex(uint ifIndex)
    {
        uint err = ConvertInterfaceIndexToLuid(ifIndex, out ulong luid);
        return err == NO_ERROR ? luid : null;
    }

    public static IReadOnlyDictionary<string, AdapterLeaseInfo> ReadDhcpLeaseInfos()
    {
        var map = new Dictionary<string, AdapterLeaseInfo>(StringComparer.OrdinalIgnoreCase);
        uint bufLen = 0;
        uint err = GetAdaptersInfo(IntPtr.Zero, ref bufLen);
        if (err != ERROR_BUFFER_OVERFLOW || bufLen == 0) return map;

        IntPtr buf = Marshal.AllocHGlobal((int)bufLen);
        try
        {
            err = GetAdaptersInfo(buf, ref bufLen);
            if (err != NO_ERROR) return map;

            IntPtr cur = buf;
            while (cur != IntPtr.Zero)
            {
                var info = Marshal.PtrToStructure<IP_ADAPTER_INFO>(cur);
                if (!string.IsNullOrWhiteSpace(info.AdapterName))
                {
                    DateTimeOffset? start = info.LeaseObtained > 0
                        ? DateTimeOffset.FromUnixTimeSeconds(info.LeaseObtained)
                        : null;
                    DateTimeOffset? exp = info.LeaseExpires > 0
                        ? DateTimeOffset.FromUnixTimeSeconds(info.LeaseExpires)
                        : null;
                    map[info.AdapterName] = new AdapterLeaseInfo(
                        info.AdapterName,
                        info.Index,
                        info.DhcpEnabled != 0,
                        start,
                        exp);
                }
                cur = info.Next;
            }
        }
        finally
        {
            Marshal.FreeHGlobal(buf);
        }

        return map;
    }

    // ==================== P/Invoke Signatures & Native Structs ====================

    [DllImport("iphlpapi.dll", SetLastError = true)]
    private static extern IntPtr IcmpCreateFile();

    [DllImport("iphlpapi.dll", SetLastError = true)]
    private static extern bool IcmpCloseHandle(IntPtr icmpHandle);

    [DllImport("iphlpapi.dll", SetLastError = true)]
    private static extern uint IcmpSendEcho2Ex(
        IntPtr icmpHandle,
        IntPtr @event,
        IntPtr apcRoutine,
        IntPtr apcContext,
        uint sourceAddress,
        uint destinationAddress,
        byte[] requestData,
        ushort requestSize,
        ref IP_OPTION_INFORMATION requestOptions,
        IntPtr replyBuffer,
        uint replySize,
        uint timeout);

    [DllImport("iphlpapi.dll")]
    private static extern uint GetIpForwardTable2(ushort family, out IntPtr table);

    [DllImport("iphlpapi.dll")]
    private static extern void FreeMibTable(IntPtr memory);

    [DllImport("iphlpapi.dll")]
    private static extern void InitializeIpForwardEntry(out MIB_IPFORWARD_ROW2 row);

    [DllImport("iphlpapi.dll")]
    private static extern uint CreateIpForwardEntry2(ref MIB_IPFORWARD_ROW2 row);

    [DllImport("iphlpapi.dll")]
    private static extern uint DeleteIpForwardEntry2(ref MIB_IPFORWARD_ROW2 row);

    [DllImport("iphlpapi.dll")]
    private static extern uint GetIpInterfaceEntry(ref MIB_IPINTERFACE_ROW row);

    [DllImport("iphlpapi.dll", CharSet = CharSet.Unicode)]
    private static extern uint ConvertInterfaceLuidToAlias(ref ulong interfaceLuid, [Out] char[] interfaceAlias, nuint length);

    [DllImport("iphlpapi.dll")]
    private static extern uint ConvertInterfaceIndexToLuid(uint interfaceIndex, out ulong interfaceLuid);

    [DllImport("iphlpapi.dll")]
    private static extern uint GetAdaptersInfo(IntPtr pAdapterInfo, ref uint pOutBufLen);

    [StructLayout(LayoutKind.Sequential)]
    private struct IP_OPTION_INFORMATION
    {
        public byte Ttl;
        public byte Tos;
        public byte Flags;
        public byte OptionsSize;
        public IntPtr OptionsData;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ICMP_ECHO_REPLY
    {
        public uint Address;
        public uint Status;
        public uint RoundTripTime;
        public ushort DataSize;
        public ushort Reserved;
        public IntPtr Data;
        public IP_OPTION_INFORMATION Options;
    }

    [StructLayout(LayoutKind.Explicit, Size = 28)]
    private struct SOCKADDR_INET
    {
        [FieldOffset(0)] public ushort si_family;
        [FieldOffset(2)] public ushort sin_port;
        [FieldOffset(4)] public uint Ipv4Addr;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct IP_ADDRESS_PREFIX
    {
        public SOCKADDR_INET Prefix;
        public byte PrefixLength;
        private byte _pad1;
        private byte _pad2;
        private byte _pad3;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MIB_IPFORWARD_ROW2
    {
        public ulong InterfaceLuid;
        public uint InterfaceIndex;
        public IP_ADDRESS_PREFIX DestinationPrefix;
        public SOCKADDR_INET NextHop;
        public byte SitePrefixLength;
        public uint ValidLifetime;
        public uint PreferredLifetime;
        public uint Metric;
        public uint Protocol;
        public byte Loopback;
        public byte AutoconfigureAddress;
        public byte Publish;
        public byte Immortal;
        public uint Age;
        public uint Origin;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MIB_IPINTERFACE_ROW
    {
        public ushort Family;
        public ulong InterfaceLuid;
        public uint InterfaceIndex;
        public uint MaxReassemblySize;
        public ulong InterfaceIdentifier;
        public uint MinRouterAdvertisementInterval;
        public uint MaxRouterAdvertisementInterval;
        public byte AdvertisingEnabled;
        public byte ForwardingEnabled;
        public byte WeakHostSend;
        public byte WeakHostReceive;
        public byte UseAutomaticMetric;
        public byte UseNeighborUnreachabilityDetection;
        public byte ManagedAddressConfigurationSupported;
        public byte OtherStatefulConfigurationSupported;
        public byte AdvertiseDefaultRoute;
        public uint RouterDiscoveryBehavior;
        public uint DadTransmits;
        public uint BaseReachableTime;
        public uint RetransmitTime;
        public uint PathMtuDiscoveryTimeout;
        public uint LinkLocalAddressBehavior;
        public uint LinkLocalAddressTimeout;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 16)]
        public uint[] ZoneIndices;
        public uint SitePrefixLength;
        public uint Metric;
        public uint NlMtu;
        public byte Connected;
        public byte SupportsWakeUpPatterns;
        public byte SupportsNeighborDiscovery;
        public byte SupportsRouterDiscovery;
        public uint ReachableTime;
        public byte TransmitOffload;
        public byte ReceiveOffload;
        public byte DisableDefaultRoutes;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Ansi)]
    private struct IP_ADDR_STRING
    {
        public IntPtr Next;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 16)]
        public string IpAddress;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 16)]
        public string IpMask;
        public uint Context;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Ansi)]
    private struct IP_ADAPTER_INFO
    {
        public IntPtr Next;
        public uint ComboIndex;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
        public string AdapterName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 132)]
        public string Description;
        public uint AddressLength;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 8)]
        public byte[] Address;
        public uint Index;
        public uint Type;
        public uint DhcpEnabled;
        public IntPtr CurrentIpAddress;
        public IP_ADDR_STRING IpAddressList;
        public IP_ADDR_STRING GatewayList;
        public IP_ADDR_STRING DhcpServer;
        public int HaveWins;
        public IP_ADDR_STRING PrimaryWinsServer;
        public IP_ADDR_STRING SecondaryWinsServer;
        public long LeaseObtained;
        public long LeaseExpires;
    }
}
