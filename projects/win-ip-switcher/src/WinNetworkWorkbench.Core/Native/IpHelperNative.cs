using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Validation;

[assembly: InternalsVisibleTo("WinNetworkWorkbench.Tests")]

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
    DateTimeOffset? LeaseExpiresUtc)
{
    internal string? SingleAddress { get; init; }
}

public static class IpHelperNative
{
    private const ushort AF_INET = 2;
    private const uint NO_ERROR = 0;
    private const uint ERROR_BUFFER_OVERFLOW = 111;

    private static readonly byte[] DefaultPayload = "WINNETWB-ICMP-ECHO-PROBE-2026"u8.ToArray();

    /// <summary>保留 Ping 所需的 IPv4 回显，可指定源地址和 TTL。</summary>
    public static NativeIcmpReply SendIcmpEcho(
        string destinationIP,
        string? sourceIP,
        int timeoutMs,
        byte ttl = 128,
        byte[]? payload = null)
    {
        if (ttl == 0 || payload is { Length: > 65507 } ||
            !IPv4Math.TryParseIPv4(destinationIP, out var dstHost))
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
            var opts = new IP_OPTION_INFORMATION32
            {
                Ttl = ttl,
                Tos = 0,
                Flags = 0,
                OptionsSize = 0,
                OptionsData = 0
            };

            int replySize = Math.Max(Marshal.SizeOf<ICMP_ECHO_REPLY32>() + data.Length + 64, 512);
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
                int win32Err = count == 0 ? Marshal.GetLastWin32Error() : 0;
                sw.Stop();
                double elapsedMs = Math.Max(0.01, sw.Elapsed.TotalMilliseconds);

                if (count > 0)
                {
                    var reply = Marshal.PtrToStructure<ICMP_ECHO_REPLY32>(replyBuf);
                    var status = (IcmpReplyStatus)reply.Status;
                    string? responder = reply.Address != 0
                        ? IPv4Math.FormatIPv4(IPv4Math.FromNetworkOrder(reply.Address))
                        : null;
                    // 内核按毫秒取整，接近时采用高精度计时。
                    double rtt = Math.Abs(elapsedMs - reply.RoundTripTime) <= 2.0
                        ? elapsedMs
                        : reply.RoundTripTime;
                    bool ok = status == IcmpReplyStatus.Success;
                    return new NativeIcmpReply(ok, status, responder, Math.Round(rtt, 3), reply.Ttl == 0 ? null : reply.Ttl, 0);
                }

                // 无有效回包时缓冲区内容未定义，包括 TTL 耗尽的情况。
                var mapped = MapIcmpFailure(win32Err);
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

    internal static IcmpReplyStatus MapIcmpFailure(int error) =>
        error != 0 && Enum.IsDefined((IcmpReplyStatus)error)
            ? (IcmpReplyStatus)error
            : IcmpReplyStatus.GeneralFailure;

    // GetIpForwardTable2 仅返回表指针，行数由系统提供，无法独立取得分配长度。
    internal static int RouteTableSize(uint count)
    {
        if (count > 1_000_000)
            throw new InvalidDataException("IPv4 路由表行数异常。");
        return checked(RouteOffset + (int)count * Marshal.SizeOf<MIB_IPFORWARD_ROW2>());
    }

    private static readonly int RouteOffset = Marshal.OffsetOf<MIB_IPFORWARD_TABLE2>(
        nameof(MIB_IPFORWARD_TABLE2.FirstRow)).ToInt32();

    public static IReadOnlyList<KernelRouteEntry> ReadIPv4RoutingTable(
        IReadOnlyDictionary<ulong, (string Alias, bool IsTunnel, bool IsLoopback)>? ifaceHints = null)
    {
        if (IntPtr.Size != 8) throw new PlatformNotSupportedException("路由读取仅支持 64 位进程。");
        uint err = GetIpForwardTable2(AF_INET, out IntPtr tablePtr);
        if (err != NO_ERROR || tablePtr == IntPtr.Zero)
            throw new InvalidOperationException($"读取 Windows IPv4 路由表失败（错误码 {err}）。");

        try
        {
            uint numEntries = unchecked((uint)Marshal.ReadInt32(tablePtr));
            int rowSize = Marshal.SizeOf<MIB_IPFORWARD_ROW2>();
            int end = RouteTableSize(numEntries);
            _ = checked((nuint)tablePtr + (nuint)end);
            var result = new List<KernelRouteEntry>((int)numEntries);

            for (int offset = RouteOffset; offset < end; offset += rowSize)
            {
                IntPtr rowPtr = IntPtr.Add(tablePtr, offset);
                var row = Marshal.PtrToStructure<MIB_IPFORWARD_ROW2>(rowPtr);

                if (row.DestinationPrefix.Prefix.si_family != AF_INET ||
                    row.DestinationPrefix.PrefixLength > 32 ||
                    (row.NextHop.si_family != AF_INET && (row.NextHop.si_family != 0 || row.NextHop.Ipv4Addr != 0)))
                    throw new InvalidDataException("IPv4 路由表包含无效的地址族或前缀长度。");

                uint netHost = IPv4Math.FromNetworkOrder(row.DestinationPrefix.Prefix.Ipv4Addr);
                int prefixLen = row.DestinationPrefix.PrefixLength;
                uint mask = IPv4Math.PrefixLengthToMask(prefixLen);
                uint maskedNet = netHost & mask;

                string gw = row.NextHop.Ipv4Addr != 0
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
        if (IntPtr.Size != 8 || interfaceLuid == 0) return null;
        var row = new MIB_IPINTERFACE_ROW
        {
            Family = AF_INET,
            InterfaceLuid = interfaceLuid
        };
        uint err = GetIpInterfaceEntry(ref row);
        return err == NO_ERROR ? row.Metric : null;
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
        if (IntPtr.Size != 8) return new Dictionary<string, AdapterLeaseInfo>();
        return ReadLeases(GetAdaptersInfo);
    }

    internal delegate uint AdapterReader(IntPtr buffer, ref uint length);

    internal static IReadOnlyDictionary<string, AdapterLeaseInfo> ReadLeases(AdapterReader read)
    {
        // 两次调用之间可能热插拔。仅在所需容量确实增长时重试。
        uint size = 0;
        uint err = read(IntPtr.Zero, ref size);
        for (int attempt = 0; attempt < 3 && err == ERROR_BUFFER_OVERFLOW; attempt++)
        {
            if (size < AdapterSize || size > 16 * 1024 * 1024) break;
            var buffer = new byte[(int)size];
            var pin = GCHandle.Alloc(buffer, GCHandleType.Pinned);
            try
            {
                IntPtr address = pin.AddrOfPinnedObject();
                err = read(address, ref size);
                if (err == NO_ERROR && size <= buffer.Length)
                    return ParseLeases(buffer.AsSpan(0, (int)size), (ulong)(nuint)address);
                if (size <= buffer.Length) break;
            }
            finally
            {
                pin.Free();
            }
        }
        return new Dictionary<string, AdapterLeaseInfo>(StringComparer.OrdinalIgnoreCase);
    }

    private const int AdapterSize = 704;

    internal static IReadOnlyDictionary<string, AdapterLeaseInfo> ParseLeases(
        ReadOnlySpan<byte> buffer, ulong baseAddress)
    {
        var map = new Dictionary<string, AdapterLeaseInfo>(StringComparer.OrdinalIgnoreCase);
        // 每个记录至少占 704 字节，拒绝重复或相互覆盖的记录。
        var visited = new SortedSet<int>();
        ulong next = baseAddress;
        while (next != 0 && visited.Count < buffer.Length / AdapterSize)
        {
            if (next < baseAddress || next - baseAddress > (ulong)(buffer.Length - AdapterSize)) break;
            int offset = (int)(next - baseAddress);
            if ((offset & 7) != 0 ||
                visited.GetViewBetween(offset - AdapterSize + 1, offset + AdapterSize - 1).Any()) break;
            visited.Add(offset);

            var record = buffer.Slice(offset, AdapterSize);
            var info = MemoryMarshal.Read<IP_ADAPTER_INFO>(record);
            next = info.Next;
            var name = record.Slice(12, 260);
            int end = name.IndexOf((byte)0);
            if (end <= 0 || !Guid.TryParse(Encoding.ASCII.GetString(name[..end]), out var guid)) continue;

            string id = guid.ToString("B");
            bool dhcp = info.DhcpEnabled != 0;
            var start = dhcp ? LeaseTime(info.LeaseObtained) : null;
            var expiry = dhcp ? LeaseTime(info.LeaseExpires) : null;
            if (expiry <= start) (start, expiry) = (null, null);
            // IpAddressList 是接口地址列表，不保证首项就是租约地址。
            // 仅取唯一的内嵌 IPv4，不解引用 IP_ADDR_STRING.Next。
            string? singleAddress = null;
            if (dhcp && info.NextAddress == 0)
            {
                var bytes = record.Slice(448, 16);
                int length = bytes.IndexOf((byte)0);
                if (length > 0 && IPv4Math.TryParseIPv4(Encoding.ASCII.GetString(bytes[..length]), out var ip) && ip != 0)
                    singleAddress = IPv4Math.FormatIPv4(ip);
            }
            map[id] = new AdapterLeaseInfo(id, info.Index, dhcp, start, expiry) { SingleAddress = singleAddress };
        }
        return map;
    }

    internal static DateTimeOffset? LeaseTime(long seconds) =>
        seconds > 0 && seconds != uint.MaxValue && seconds <= DateTimeOffset.MaxValue.ToUnixTimeSeconds()
            ? DateTimeOffset.FromUnixTimeSeconds(seconds) : null;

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
        ref IP_OPTION_INFORMATION32 requestOptions,
        IntPtr replyBuffer,
        uint replySize,
        uint timeout);

    [DllImport("iphlpapi.dll")]
    private static extern uint GetIpForwardTable2(ushort family, out IntPtr table);

    [DllImport("iphlpapi.dll")]
    private static extern void FreeMibTable(IntPtr memory);

    [DllImport("iphlpapi.dll")]
    private static extern uint GetIpInterfaceEntry(ref MIB_IPINTERFACE_ROW row);

    [DllImport("iphlpapi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern uint ConvertInterfaceLuidToAlias(ref ulong interfaceLuid, [Out] char[] interfaceAlias, nuint length);

    [DllImport("iphlpapi.dll")]
    private static extern uint ConvertInterfaceIndexToLuid(uint interfaceIndex, out ulong interfaceLuid);

    [DllImport("iphlpapi.dll")]
    private static extern uint GetAdaptersInfo(IntPtr pAdapterInfo, ref uint pOutBufLen);

    // IcmpSendEcho2Ex 在 x64 上也要求 32 位选项数据槽。
    [StructLayout(LayoutKind.Sequential)]
    internal struct IP_OPTION_INFORMATION32
    {
        public byte Ttl;
        public byte Tos;
        public byte Flags;
        public byte OptionsSize;
        public uint OptionsData;
    }

    // x64 的 IPv4 回显结果也使用 32 位指针槽。
    [StructLayout(LayoutKind.Explicit, Size = 28)]
    internal struct ICMP_ECHO_REPLY32
    {
        [FieldOffset(0)] public uint Address;
        [FieldOffset(4)] public uint Status;
        [FieldOffset(8)] public uint RoundTripTime;
        [FieldOffset(20)] public byte Ttl;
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
    private struct MIB_IPFORWARD_TABLE2
    {
        public uint NumEntries;
        public MIB_IPFORWARD_ROW2 FirstRow;
    }

    // Windows x64，保留完整的系统写回空间，仅映射需要的字段。
    [StructLayout(LayoutKind.Explicit, Size = 168)]
    internal struct MIB_IPINTERFACE_ROW
    {
        [FieldOffset(0)] public ushort Family;
        [FieldOffset(8)] public ulong InterfaceLuid;
        [FieldOffset(148)] public uint Metric;
    }

    // x64 IP_ADAPTER_INFO，AdapterName 位于偏移 12，末尾两个 time_t 各占 8 字节。
    [StructLayout(LayoutKind.Explicit, Size = AdapterSize)]
    private struct IP_ADAPTER_INFO
    {
        [FieldOffset(0)] public ulong Next;
        [FieldOffset(416)] public uint Index;
        [FieldOffset(424)] public uint DhcpEnabled;
        [FieldOffset(440)] public ulong NextAddress;
        [FieldOffset(688)] public long LeaseObtained;
        [FieldOffset(696)] public long LeaseExpires;
    }
}
