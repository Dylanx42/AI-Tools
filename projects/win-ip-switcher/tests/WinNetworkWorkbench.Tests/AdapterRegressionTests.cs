using System.Buffers.Binary;
using System.Net.NetworkInformation;
using System.Runtime.InteropServices;
using System.Text;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Native;
using Xunit;
using Inventory = WinNetworkWorkbench.Core.Services.WindowsAdapterInventory;

namespace WinNetworkWorkbench.Tests;

public sealed class AdapterRegressionTests
{
    private const ulong BufferBase = 0x100000000;
    private const string AdapterId = "{00000000-0000-0000-0000-000000000001}";
    private const string OtherId = "{00000000-0000-0000-0000-000000000002}";

    [Fact]
    public void X64TableAndReplyLayoutsKeepWindowsOffsets()
    {
        Assert.Equal(8, IpHelperNative.RouteTableSize(0));
        Assert.Equal(8 + 2 * 104, IpHelperNative.RouteTableSize(2));
        Assert.Throws<InvalidDataException>(() => IpHelperNative.RouteTableSize(uint.MaxValue));
        Assert.Equal(168, Marshal.SizeOf<IpHelperNative.MIB_IPINTERFACE_ROW>());
        Assert.Equal(8, Marshal.OffsetOf<IpHelperNative.MIB_IPINTERFACE_ROW>("InterfaceLuid").ToInt32());
        Assert.Equal(148, Marshal.OffsetOf<IpHelperNative.MIB_IPINTERFACE_ROW>("Metric").ToInt32());
        Assert.Equal(28, Marshal.SizeOf<IpHelperNative.ICMP_ECHO_REPLY32>());
        Assert.Equal(20, Marshal.OffsetOf<IpHelperNative.ICMP_ECHO_REPLY32>("Ttl").ToInt32());
    }

    [Theory]
    [InlineData(0, IcmpReplyStatus.GeneralFailure)]
    [InlineData(87, IcmpReplyStatus.GeneralFailure)]
    [InlineData(11010, IcmpReplyStatus.ReqTimedOut)]
    [InlineData(11013, IcmpReplyStatus.TtlExpiredTransit)]
    public void MissingReplyDoesNotInventSuccessOrTimeout(int error, IcmpReplyStatus expected) =>
        Assert.Equal(expected, IpHelperNative.MapIcmpFailure(error));

    private static void WriteLease(Span<byte> row, string id, ulong next)
    {
        BinaryPrimitives.WriteUInt64LittleEndian(row, next);
        Encoding.ASCII.GetBytes(id.AsSpan(), row[12..]);
        BinaryPrimitives.WriteUInt32LittleEndian(row[416..], 17);
        BinaryPrimitives.WriteUInt32LittleEndian(row[424..], 1);
        BinaryPrimitives.WriteInt64LittleEndian(row[688..], 2_200_000_000);
        BinaryPrimitives.WriteInt64LittleEndian(row[696..], 2_200_001_000);
    }

    [Fact]
    public void LeaseListHandlesCycleAndInvalidTimeWithoutLosingOtherRows()
    {
        var data = new byte[3 * 704];
        WriteLease(data, AdapterId, BufferBase + 704);
        WriteLease(data.AsSpan(704), OtherId, BufferBase);
        BinaryPrimitives.WriteInt64LittleEndian(data.AsSpan(704 + 696), long.MaxValue);

        var leases = IpHelperNative.ParseLeases(data, BufferBase);
        Assert.Equal(2, leases.Count);
        Assert.Equal(17u, leases[AdapterId].InterfaceIndex);
        Assert.Equal(2_200_001_000L, leases[AdapterId].LeaseExpiresUtc?.ToUnixTimeSeconds());
        Assert.Null(leases[OtherId].LeaseExpiresUtc);
        Assert.Null(Inventory.RegistryTime(-1));
        Assert.Equal(2_200_000_000L, Inventory.RegistryTime(unchecked((int)2_200_000_000))?.ToUnixTimeSeconds());
    }

    [Fact]
    public void LeaseListStopsAtTruncatedMisalignedOrOutOfBoundsRows()
    {
        var data = new byte[2 * 704 + 8];
        foreach (ulong next in new[] { BufferBase - 8, BufferBase, BufferBase + 705,
                     BufferBase + 720, BufferBase + (ulong)data.Length, ulong.MaxValue })
        {
            WriteLease(data, AdapterId, next);
            WriteLease(data.AsSpan(705), OtherId, 0);
            Assert.Equal(AdapterId, Assert.Single(IpHelperNative.ParseLeases(data, BufferBase)).Key);
        }
        Assert.Empty(IpHelperNative.ParseLeases(data.AsSpan(0, 703), BufferBase));
        data.AsSpan(12, 260).Fill((byte)'x');
        Assert.Empty(IpHelperNative.ParseLeases(data, BufferBase));
    }

    [Fact]
    public void OverlappingLeaseAndNonDhcpTimesAreIgnored()
    {
        var data = new byte[2 * 704];
        WriteLease(data, AdapterId, BufferBase + 64);
        WriteLease(data.AsSpan(64), OtherId, 0);
        BinaryPrimitives.WriteUInt32LittleEndian(data.AsSpan(424), 0);
        var lease = Assert.Single(IpHelperNative.ParseLeases(data, BufferBase)).Value;
        Assert.False(lease.DhcpEnabled);
        Assert.Null(lease.LeaseObtainedUtc);
        Assert.Null(lease.LeaseExpiresUtc);
    }

    [Fact]
    public void GrowingLeaseBufferRetriesOnlyWithinLimits()
    {
        int calls = 0;
        uint Grow(IntPtr address, ref uint size)
        {
            calls++;
            size += 704;
            return 111;
        }
        Assert.Empty(IpHelperNative.ReadLeases(Grow));
        Assert.Equal(4, calls);

        calls = 0;
        uint Oversize(IntPtr address, ref uint size)
        {
            calls++;
            size = uint.MaxValue;
            return 111;
        }
        Assert.Empty(IpHelperNative.ReadLeases(Oversize));
        Assert.Equal(1, calls);

        calls = 0;
        uint InvalidSuccess(IntPtr address, ref uint size)
        {
            calls++;
            size += 704;
            return address == IntPtr.Zero ? 111u : 0u;
        }
        Assert.Empty(IpHelperNative.ReadLeases(InvalidSuccess));
        Assert.Equal(2, calls);
    }

    [Fact]
    public void SingleVanishingAdapterDoesNotHideHealthyPeers()
    {
        string Read(int index) => index == 2 ? throw new NetworkInformationException(1168) : $"接口{index}";
        var result = Inventory.CollectAvailable(new[] { 1, 2, 3 }, Read);
        Assert.Equal(new[] { "接口1", "接口3" }, result);
        Assert.Throws<InvalidOperationException>(() => Inventory.CollectAvailable(new[] { 2 }, Read));
    }

    private static KernelRouteEntry Route(uint index, uint metric) =>
        new(new IPv4Prefix(0, 0), "192.0.2.1", index, index, $"接口{index}", 3, 1, metric, false, false);

    private static readonly Dictionary<ulong, Inventory.RouteLink> Links = new()
    {
        [1] = new(1, OperationalStatus.Up, NetworkInterfaceType.Ethernet),
        [2] = new(2, OperationalStatus.Up, NetworkInterfaceType.Wireless80211),
        [3] = new(3, OperationalStatus.Down, NetworkInterfaceType.Ethernet)
    };

    [Fact]
    public void MissingMetricOrChangedIdentityCannotWinByDefault()
    {
        Assert.Equal(DefaultExitKind.Unknown,
            Inventory.SelectExit([Route(1, 5), Route(2, 1)], Links, i => i == 1 ? 5u : null).Kind);
        foreach (var route in new[] { Route(0, 1), Route(9, 1), Route(1, 1) with { InterfaceIndex = 2 } })
            Assert.Equal(DefaultExitKind.Unknown, Inventory.SelectExit([route], Links, _ => 1).Kind);
        Assert.Equal(DefaultExitKind.Absent,
            Inventory.SelectExit([Route(3, 1), Route(1, 2) with { IsLoopback = true }], Links, _ => 1).Kind);
    }

    [Fact]
    public void EqualCostDoesNotInventUniqueInterfaceOrGateway()
    {
        var first = Route(1, 5);
        Assert.Equal(DefaultExitKind.Unknown,
            Inventory.SelectExit([first, Route(2, 6)], Links, i => i == 1 ? 2u : 1u).Kind);
        Assert.Equal(DefaultExitKind.Unknown, Inventory.SelectExit(
            [first, first with { Gateway = "192.0.2.2" }], Links, _ => 1).Kind);
        Assert.Equal(DefaultExitKind.Interface, Inventory.SelectExit([first, first], Links, _ => 1).Kind);
    }

    [Fact]
    public void LongestPrefixPrecedesWideMetricSumAndIgnoresDownLink()
    {
        var specific = Route(1, uint.MaxValue) with { Prefix = new IPv4Prefix(0xC0000200, 24) };
        KernelRouteEntry[] routes = [Route(1, uint.MaxValue), Route(2, 2), Route(3, 0), specific];
        var exit = Inventory.SelectExit(routes, Links, _ => 1);
        Assert.True(exit.IsWiFi);
        Assert.Equal(2u, exit.InterfaceIndex);
        Assert.Equal(1u, Inventory.SelectExit(routes, Links, _ => 1, 0xC0000205).InterfaceIndex);
    }

    private sealed class SyntheticAdapter(NetworkInterfaceType type, string description) : NetworkInterface
    {
        public string Alias { get; set; } = "办公网络";
        public override string Name => Alias;
        public override string Description => description;
        public override NetworkInterfaceType NetworkInterfaceType => type;
    }

    [Theory]
    [InlineData(NetworkInterfaceType.Ethernet, "Docker-Uplink")]
    [InlineData(NetworkInterfaceType.GigabitEthernet, "Hyper-V-LAN")]
    [InlineData(NetworkInterfaceType.Wireless80211, "WSL 蓝牙")]
    public void RenamingPhysicalAdapterKeepsItInOverview(NetworkInterfaceType type, string name)
    {
        var nic = new SyntheticAdapter(type, "合成物理网络控制器");
        Assert.False(Inventory.IsVirtualNoiseAdapter(nic));
        nic.Alias = name;
        Assert.False(Inventory.IsVirtualNoiseAdapter(nic));
        Assert.False(Inventory.IsTunnelInterface(nic.NetworkInterfaceType, nic.Description));
    }

    [Theory]
    [InlineData(NetworkInterfaceType.Ethernet, "Microsoft Hyper-V Network Adapter")]
    [InlineData(NetworkInterfaceType.Ethernet, "DOCKER 虚拟接口")]
    [InlineData(NetworkInterfaceType.Loopback, "合成接口")]
    [InlineData(NetworkInterfaceType.Wwanpp, "合成接口")]
    [InlineData(NetworkInterfaceType.Wwanpp2, "合成接口")]
    public void OrdinaryNameCannotHideExcludedDeviceTypeOrDescription(NetworkInterfaceType type, string description) =>
        Assert.True(Inventory.IsVirtualNoiseAdapter(new SyntheticAdapter(type, description)));

    [Fact]
    public void RenamingPhysicalAdapterCannotTurnItsDefaultExitIntoATunnel()
    {
        foreach (string name in new[] { "Fortune-LAN", "tun0", "VPN", "WireGuard", "Docker-Uplink" })
        {
            var route = Route(1, 5) with
            {
                InterfaceAlias = name,
                IsTunnel = Inventory.IsTunnelInterface(Links[1].Type, "合成以太网控制器")
            };
            var exit = Inventory.SelectExit([route], Links, _ => 1);
            Assert.False(exit.IsTunnel);
            Assert.Equal($"有线（{name}）", exit.DisplayLabel);
        }
    }

    [Theory]
    [InlineData(NetworkInterfaceType.Ethernet, "Fortune-LAN", false)]
    [InlineData(NetworkInterfaceType.Wireless80211, "Tuning Wireless", false)]
    [InlineData(NetworkInterfaceType.Ethernet, "AppPlus NVPNIC", false)]
    [InlineData(NetworkInterfaceType.Tunnel, "", true)]
    [InlineData(NetworkInterfaceType.Ppp, "合成接口", true)]
    [InlineData(NetworkInterfaceType.Ethernet, "Wintun Userspace Tunnel", true)]
    [InlineData(NetworkInterfaceType.Ethernet, "TAP-Windows Adapter V9", true)]
    [InlineData(NetworkInterfaceType.Ethernet, "合成-TUN0", true)]
    [InlineData(NetworkInterfaceType.Ethernet, "UTun12", true)]
    [InlineData(NetworkInterfaceType.Ethernet, "合成 VPN Adapter", true)]
    public void TunnelDetectionUsesTypeAndDeviceDescription(NetworkInterfaceType type, string description, bool expected) =>
        Assert.Equal(expected, Inventory.IsTunnelInterface(type, description));

    [Fact]
    public void ReusedTunnelIndexOrAliasCannotReviveAnOldSelection()
    {
        var first = new DiagnosticInterfaceOption(Inventory.TunnelId(AdapterId, 11), "合成", "合成（隧道）",
            "192.0.2.10", 7, 11, false, true, false);
        var replacement = first with { Id = Inventory.TunnelId(OtherId, 11), IPv4Address = "192.0.2.11" };
        Assert.Null(Inventory.ResolveSource([replacement], first.Id));
        Assert.Null(Inventory.ResolveSource([replacement with { Name = first.Id }], first.Id));
        Assert.Null(Inventory.ResolveSource([replacement with { DisplayName = "tunnel:7" }], "tunnel:7"));
        Assert.Null(Inventory.ResolveSource([first with { Id = "tunnel:7" }], "tunnel:7"));
        Assert.Null(Inventory.ResolveSource([first with { InterfaceLuid = 12 }], first.Id));
        Assert.Null(Inventory.ResolveSource([first with { IsTunnel = false }], first.Id));
        Assert.Equal(first.IPv4Address, Inventory.ResolveSource([first with { InterfaceIndex = 8 }], first.Id));
        Assert.Equal(replacement.IPv4Address, Inventory.ResolveSource([replacement], replacement.Id));
        Assert.Equal(replacement.IPv4Address, Inventory.ResolveSource([replacement], replacement.Name));
        Assert.Equal(first.IPv4Address, Inventory.ResolveSource([first with { DisplayName = "tunnel:办公" }], "tunnel:办公"));
    }

    [Fact]
    public void SourceResolutionRejectsDuplicateNamesAddressesAndUnusableSources()
    {
        var one = new DiagnosticInterfaceOption(AdapterId, "接口1", "合成", "192.0.2.10", 1, 1, false, false, false);
        var two = one with { Id = OtherId, Name = "接口2", IPv4Address = "192.0.2.11" };
        Assert.Null(Inventory.ResolveSource([one, two], "合成"));
        Assert.Equal(one.IPv4Address, Inventory.ResolveSource([one, two], AdapterId));
        Assert.Null(Inventory.ResolveSource([one, two with { IPv4Address = one.IPv4Address }], AdapterId));
        foreach (string ip in new[] { "", "0.0.0.0", "127.0.0.1", "169.254.1.2", "224.0.0.1", "255.255.255.255" })
            Assert.Null(Inventory.ResolveSource([one with { IPv4Address = ip }], AdapterId));
    }

    [Fact]
    public void UnknownConfigurationStaleLeaseAndGatewayMismatchAreNotReady()
    {
        var now = DateTimeOffset.FromUnixTimeSeconds(2_200_000_000);
        var current = new IPv4Configuration("DHCP", "192.0.2.10", "255.255.255.0", "192.0.2.1");
        var nic = new AdapterService(AdapterId, 1, 1, "接口1", "", "", true, true, IPv4Configuration.Dhcp,
            current, false, true, null, true, true, now.AddMinutes(-1), now.AddMinutes(1));
        InterfaceRuntimeKind State(AdapterService value) => Inventory.DescribeRuntime(value, true, now).Kind;

        Assert.Equal(InterfaceRuntimeKind.Ready, State(nic));
        Assert.Equal(InterfaceRuntimeKind.Unknown, State(nic with { Config = IPv4Configuration.Empty }));
        Assert.Equal(InterfaceRuntimeKind.Unknown, State(nic with { LinkActive = null }));
        Assert.Equal(InterfaceRuntimeKind.Disconnected, State(nic with { LinkActive = false }));
        Assert.Equal(InterfaceRuntimeKind.Unknown, State(nic with { DhcpLeaseExpiresUtc = null }));
        Assert.Equal(InterfaceRuntimeKind.NoLease, State(nic with { DhcpLeaseExpiresUtc = now }));
        var manual = current with { ConfigMethod = "Manual" };
        Assert.Equal(InterfaceRuntimeKind.Unknown, State(nic with
        {
            Config = manual, Current = manual with { Gateway = "192.0.2.2" }
        }));
    }
}
