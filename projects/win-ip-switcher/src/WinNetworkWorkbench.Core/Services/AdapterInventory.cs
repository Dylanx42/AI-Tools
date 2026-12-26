using System.Globalization;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text.RegularExpressions;
using Microsoft.Win32;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Native;
using WinNetworkWorkbench.Core.Validation;

namespace WinNetworkWorkbench.Core.Services;

public interface IAdapterInventory
{
    IReadOnlyList<AdapterService> EnumerateAdapters();
    IReadOnlyList<TunnelInterfaceInfo> EnumerateTunnels();
    IReadOnlyList<KernelRouteEntry> ReadKernelRoutes();
    DefaultExit ReadDefaultExit();
    InterfaceRuntime ObserveRuntime(AdapterService service, bool expiredWindow);
    LocalNetworkContext CaptureContext(string? selectedInterface = null);
    string? EstimateOutboundInterface(string targetIPv4);
}

public sealed class WindowsAdapterInventory : IAdapterInventory
{
    private readonly SettingsStore _settings;

    private static readonly string[] TunnelKeywords =
    [
        "wintun", "wireguard", "tap-windows", "openvpn", "clash", "mihomo",
        "tailscale", "zerotier", "sing-box", "nekoray", "v2ray",
        "ipsec", "l2tp", "pptp", "sstp", "anyconnect",
        "fortinet", "globalprotect", "sangfor", "easyconnect"
    ];

    private static readonly string[] VirtualNonPhysicalKeywords =
    [
        "vethernet", "hyper-v", "vmware", "virtualbox", "wsl", "docker",
        "npcap loopback", "km-test", "teredo", "isatap", "6to4", "microsoft wi-fi direct",
        "bluetooth", "蓝牙", "mobile broadband", "cellular", "wwan", "手机网络", "quectel", "fibocom"
    ];

    public WindowsAdapterInventory(SettingsStore settings)
    {
        _settings = settings;
    }

    private sealed record InterfaceSnapshot(NetworkInterface Nic, IPInterfaceProperties Properties,
        IPv4InterfaceProperties IPv4, uint Index, ulong Luid, bool Tunnel);

    private static bool IsReadFailure(Exception ex) =>
        ex is System.ComponentModel.Win32Exception or IOException or InvalidOperationException
            or NotSupportedException or UnauthorizedAccessException or System.Security.SecurityException
            or DllNotFoundException or EntryPointNotFoundException or ArgumentException or OverflowException
            or InvalidDataException;

    internal static List<TResult> CollectAvailable<T, TResult>(IEnumerable<T> items, Func<T, TResult?> read)
        where TResult : class
    {
        var result = new List<TResult>();
        Exception? failure = null;
        foreach (var item in items)
        {
            try
            {
                if (read(item) is { } value) result.Add(value);
            }
            catch (Exception ex) when (IsReadFailure(ex))
            {
                // 单个接口在枚举期间消失，不影响其余接口。
                failure = ex;
            }
        }
        if (failure != null && result.Count == 0)
            throw new InvalidOperationException("接口信息读取失败，请刷新后重试。", failure);
        return result;
    }

    private static List<InterfaceSnapshot> ReadInterfaces() =>
        CollectAvailable(NetworkInterface.GetAllNetworkInterfaces(), nic =>
        {
            if (!nic.Supports(NetworkInterfaceComponent.IPv4)) return null;
            var props = nic.GetIPProperties();
            var v4 = props.GetIPv4Properties();
            if (v4 is null || v4.Index <= 0) return null;
            uint index = (uint)v4.Index;
            ulong luid;
            try { luid = IpHelperNative.GetInterfaceLuidFromIndex(index) ?? 0; }
            catch (Exception ex) when (IsReadFailure(ex)) { luid = 0; }
            return new InterfaceSnapshot(nic, props, v4, index, luid,
                IsTunnelInterface(nic.NetworkInterfaceType, nic.Description));
        });

    private static bool IsEthernet(NetworkInterfaceType type) =>
        type is NetworkInterfaceType.Ethernet or NetworkInterfaceType.GigabitEthernet
            or NetworkInterfaceType.FastEthernetT or NetworkInterfaceType.FastEthernetFx;

    internal static bool IsUsableSource(uint address) =>
        address >= 0x01000000 && address < 0xE0000000 && (address >> 24) != 127 &&
        (address >> 16) != 0xA9FE;

    private static IEnumerable<UnicastIPAddressInformation> PreferredAddresses(IPInterfaceProperties properties) =>
        properties.UnicastAddresses.Where(a =>
            IPv4Math.TryFromIPAddress(a.Address, out uint ip) && IsUsableSource(ip) &&
            a.DuplicateAddressDetectionState == DuplicateAddressDetectionState.Preferred);

    internal static IPv4Configuration SelectDhcpAddress(
        IEnumerable<(string Address, string Mask, PrefixOrigin Prefix, SuffixOrigin Suffix)> preferred)
    {
        IPv4Configuration? selected = null;
        bool hasAddress = false;
        foreach (var candidate in preferred)
        {
            hasAddress = true;
            if (candidate.Prefix != PrefixOrigin.Dhcp || candidate.Suffix != SuffixOrigin.OriginDhcp) continue;
            if (selected is not null) return IPv4Configuration.Empty;
            selected = IPv4Configuration.Dhcp with { Address = candidate.Address, SubnetMask = candidate.Mask };
        }
        // 区分尚无地址与已有地址但无法确认来源，后者不能推断为等待租约。
        return selected ?? (hasAddress ? IPv4Configuration.Empty : IPv4Configuration.Dhcp);
    }

    private static IPv4Configuration ReadLiveAddress(IPInterfaceProperties properties, bool dhcp, bool active)
    {
        if (!dhcp)
        {
            var live = active ? PreferredAddresses(properties).FirstOrDefault() : null;
            return new("Manual", live?.Address.ToString() ?? "", live?.IPv4Mask?.ToString() ?? "", "");
        }
        if (!active) return IPv4Configuration.Dhcp;
        try
        {
            return SelectDhcpAddress(PreferredAddresses(properties).Select(a =>
                (a.Address.ToString(), a.IPv4Mask?.ToString() ?? "", a.PrefixOrigin, a.SuffixOrigin)));
        }
        catch (Exception ex) when (IsReadFailure(ex))
        {
            return IPv4Configuration.Empty;
        }
    }

    internal static (DateTimeOffset? Start, DateTimeOffset? Expire) MatchLease(
        string id, uint index, string liveIp, AdapterLeaseInfo? lease,
        Func<string, (string? Address, DateTimeOffset? Start, DateTimeOffset? Expire)> readRegistry)
    {
        if (string.IsNullOrEmpty(liveIp)) return (null, null);
        if (lease is not null)
        {
            // 身份或地址冲突时不能用旧注册表记录掩盖热插拔或换址。
            if (!lease.DhcpEnabled || lease.InterfaceIndex != index ||
                !string.Equals(lease.AdapterGuid, id, StringComparison.OrdinalIgnoreCase) ||
                (lease.SingleAddress is not null && lease.SingleAddress != liveIp))
                return (null, null);
            if (lease.SingleAddress == liveIp && lease.LeaseExpiresUtc.HasValue)
                return (lease.LeaseObtainedUtc, lease.LeaseExpiresUtc);
        }
        // 多地址时只接受与当前地址相符的 DhcpIPAddress 及其同源租期。
        var registry = readRegistry(id);
        return registry.Address == liveIp ? (registry.Start, registry.Expire) : (null, null);
    }

    public IReadOnlyList<AdapterService> EnumerateAdapters() => EnumerateAdapters(ReadInterfaces());

    private IReadOnlyList<AdapterService> EnumerateAdapters(List<InterfaceSnapshot> interfaces)
    {
        IReadOnlyDictionary<string, AdapterLeaseInfo> leases;
        try { leases = IpHelperNative.ReadDhcpLeaseInfos(); }
        catch (Exception ex) when (IsReadFailure(ex))
        {
            leases = new Dictionary<string, AdapterLeaseInfo>();
        }

        var adapters = CollectAvailable(interfaces, item =>
        {
            var (nic, ipProps, v4Props, ifIndex, luid, isTunnel) = item;
            if (isTunnel || IsVirtualNoiseAdapter(nic))
                return null;

            bool isWiFi = nic.NetworkInterfaceType == NetworkInterfaceType.Wireless80211;
            bool isEthernet = IsEthernet(nic.NetworkInterfaceType);
            var usbProduct = DetectUsbProduct(nic.Id, nic.Description);
            if (!isWiFi && !isEthernet && usbProduct is null) return null;

            var mac = FormatMac(nic.GetPhysicalAddress());
            var status = nic.OperationalStatus;
            bool? linkActive = status switch
            {
                OperationalStatus.Up => true,
                OperationalStatus.Down or OperationalStatus.LowerLayerDown or OperationalStatus.NotPresent => false,
                _ => null
            };

            var live = ReadLiveAddress(ipProps, v4Props.IsDhcpEnabled, linkActive == true);
            string liveGw = "";
            foreach (var gw in ipProps.GatewayAddresses)
            {
                if (gw.Address.AddressFamily == AddressFamily.InterNetwork)
                {
                    var gwStr = gw.Address.ToString();
                    if (gwStr != "0.0.0.0")
                    {
                        liveGw = gwStr;
                        break;
                    }
                }
            }

            var dnsList = ipProps.DnsAddresses
                .Where(a => a.AddressFamily == AddressFamily.InterNetwork)
                .Select(a => a.ToString())
                .Distinct(StringComparer.Ordinal)
                .ToList();

            var regConfig = ReadRegistryIPv4Config(nic.Id, v4Props.IsDhcpEnabled, dnsList);
            var current = live with { Gateway = liveGw, DnsServers = dnsList };

            DateTimeOffset? leaseStart = null;
            DateTimeOffset? leaseExp = null;
            if (regConfig.IsDhcp && current.IsDhcp && current.HasUsableAddress)
            {
                leases.TryGetValue(nic.Id, out var lease);
                (leaseStart, leaseExp) = MatchLease(nic.Id, ifIndex, current.Address, lease, ReadRegistryDhcpLease);
            }

            return new AdapterService(
                Id: nic.Id,
                InterfaceIndex: ifIndex,
                InterfaceLuid: luid,
                Name: nic.Name,
                Description: nic.Description,
                HardwareAddress: mac,
                Enabled: status != OperationalStatus.NotPresent,
                IPv4Enabled: true,
                Config: regConfig,
                Current: current,
                IsWiFi: isWiFi,
                IsEthernet: isEthernet,
                UsbProduct: usbProduct,
                LinkActive: linkActive,
                DevicePresent: status != OperationalStatus.NotPresent,
                DhcpLeaseStartUtc: leaseStart,
                DhcpLeaseExpiresUtc: leaseExp,
                CustomAlias: _settings.GetAlias(nic.Id));
        });

        return adapters.OrderByDescending(a => a.Wired)
            .ThenByDescending(a => a.Wired && a.UsbProduct is not null)
            .ThenByDescending(a => a.LinkActive == true)
            .ThenBy(a => a.Name, StringComparer.CurrentCultureIgnoreCase)
            .ToArray();
    }

    private sealed record ActiveTunnel(string AdapterId, TunnelInterfaceInfo Info);

    public IReadOnlyList<TunnelInterfaceInfo> EnumerateTunnels() =>
        ReadTunnels(ReadInterfaces()).Select(t => t.Info).ToArray();

    private static List<ActiveTunnel> ReadTunnels(List<InterfaceSnapshot> interfaces) =>
        CollectAvailable(interfaces, item =>
        {
            var nic = item.Nic;
            if (!item.Tunnel || nic.NetworkInterfaceType == NetworkInterfaceType.Loopback ||
                nic.OperationalStatus != OperationalStatus.Up || PreferredAddresses(item.Properties).FirstOrDefault() is not { } live)
                return null;
            return new ActiveTunnel(nic.Id, new TunnelInterfaceInfo(nic.Name, nic.Description, item.Index, item.Luid,
                live.Address.ToString(), live.IPv4Mask?.ToString() ?? ""));
        });

    public IReadOnlyList<KernelRouteEntry> ReadKernelRoutes()
    {
        List<InterfaceSnapshot> interfaces;
        try { interfaces = ReadInterfaces(); }
        catch (Exception ex) when (IsReadFailure(ex))
        {
            // 接口提示不可用时仍可读取系统路由，默认出口另行核对身份。
            interfaces = [];
        }
        return ReadRoutes(interfaces);
    }

    private static IReadOnlyList<KernelRouteEntry> ReadRoutes(List<InterfaceSnapshot> interfaces)
    {
        var hints = new Dictionary<ulong, (string, bool, bool)>();
        foreach (var item in interfaces)
        {
            if (item.Luid != 0)
                hints[item.Luid] = (item.Nic.Name, item.Tunnel,
                    item.Nic.NetworkInterfaceType == NetworkInterfaceType.Loopback);
        }
        return IpHelperNative.ReadIPv4RoutingTable(hints);
    }

    public DefaultExit ReadDefaultExit() => ReadExit();

    private static DefaultExit ReadExit(List<InterfaceSnapshot>? interfaces = null, uint? target = null)
    {
        try
        {
            interfaces ??= ReadInterfaces();
            var links = interfaces.Where(i => i.Luid != 0).ToDictionary(i => i.Luid,
                i => new RouteLink(i.Index, i.Nic.OperationalStatus, i.Nic.NetworkInterfaceType));
            return SelectExit(ReadRoutes(interfaces), links, IpHelperNative.GetIPv4InterfaceMetric, target);
        }
        catch (Exception ex) when (IsReadFailure(ex))
        {
            return DefaultExit.Unknown("无法读取本机路由或接口信息");
        }
    }

    internal sealed record RouteLink(uint Index, OperationalStatus Status, NetworkInterfaceType Type);

    internal static DefaultExit SelectExit(IEnumerable<KernelRouteEntry> routes,
        IReadOnlyDictionary<ulong, RouteLink> links, Func<ulong, uint?> readMetric, uint? target = null)
    {
        var candidates = routes.Where(r => target.HasValue ? r.Prefix.Contains(target.Value) : r.IsDefault)
            .OrderByDescending(r => r.Prefix.Bits);
        var metrics = new Dictionary<ulong, uint>();
        KernelRouteEntry? best = null;
        ulong cost = ulong.MaxValue;
        bool tied = false;
        foreach (var route in candidates)
        {
            if (best != null && route.Prefix.Bits < best.Prefix.Bits) break;
            if (route.IsLoopback)
            {
                if (target.HasValue) return DefaultExit.Unknown("目标为本机地址");
                continue;
            }
            if (route.InterfaceLuid == 0 || route.InterfaceIndex == 0 ||
                !links.TryGetValue(route.InterfaceLuid, out var link) || link.Index != route.InterfaceIndex)
                return DefaultExit.Unknown("路由对应的接口已变化或无法确认");
            if (link.Status is OperationalStatus.Down or OperationalStatus.LowerLayerDown
                or OperationalStatus.NotPresent) continue;
            if (link.Status != OperationalStatus.Up)
                return DefaultExit.Unknown("出口链路状态待确认");

            if (!metrics.TryGetValue(route.InterfaceLuid, out var metric))
            {
                if (readMetric(route.InterfaceLuid) is not uint value)
                    return DefaultExit.Unknown("无法读取接口跃点数");
                metrics[route.InterfaceLuid] = metric = value;
            }

            ulong total = (ulong)route.Metric + metric;
            if (total < cost)
            {
                best = route;
                cost = total;
                tied = false;
            }
            else if (total == cost && best != null &&
                (best.InterfaceLuid != route.InterfaceLuid || best.Gateway != route.Gateway))
                tied = true;
        }

        if (best is null) return DefaultExit.Absent();
        if (tied) return DefaultExit.Unknown("存在多个同优先级出口，无法唯一确认");
        var type = links[best.InterfaceLuid].Type;
        bool wifi = type == NetworkInterfaceType.Wireless80211;
        if (!wifi && !best.IsTunnel && !IsEthernet(type))
            return DefaultExit.Unknown("出口接口类型无法确认");
        return new DefaultExit(DefaultExitKind.Interface, best.InterfaceAlias, best.InterfaceIndex,
            best.InterfaceLuid, wifi, best.IsTunnel, best.Gateway);
    }

    public InterfaceRuntime ObserveRuntime(AdapterService service, bool expiredWindow)
    {
        try
        {
            var fresh = EnumerateAdapters().FirstOrDefault(a =>
                string.Equals(a.Id, service.Id, StringComparison.OrdinalIgnoreCase));
            if (fresh is null || !fresh.DevicePresent)
                return InterfaceRuntime.Unknown("未检测到网卡设备");
            return DescribeRuntime(fresh, expiredWindow, DateTimeOffset.UtcNow, service);
        }
        catch (Exception ex) when (IsReadFailure(ex))
        {
            return InterfaceRuntime.Unknown("无法读取网卡状态");
        }
    }

    internal static InterfaceRuntime DescribeRuntime(AdapterService fresh, bool expiredWindow, DateTimeOffset now,
        AdapterService? expected = null)
    {
        if (expected is not null && (fresh.InterfaceIndex != expected.InterfaceIndex || !fresh.MatchesIdentity(expected)))
            return InterfaceRuntime.Unknown("网卡身份已变化，请刷新后重试");
        if (!fresh.DevicePresent || !fresh.CanConfigure || !fresh.LinkActive.HasValue)
            return InterfaceRuntime.Unknown("无法确认接口状态");
        if (fresh.LinkActive == false) return InterfaceRuntime.Disconnected();

        var config = fresh.Config;
        var current = fresh.Current;
        bool usable = IPv4Math.TryParseIPv4(current.Address, out var ip) && IsUsableSource(ip);
        if (config.IsManual)
        {
            if (!usable || !current.ValueEquals(config) ||
                !IPv4Math.IsValidSubnetMask(current.SubnetMask, out _))
                return InterfaceRuntime.Unknown("运行地址、掩码或网关与静态配置不一致");
            return InterfaceRuntime.Ready(current.Address);
        }
        if (!config.IsDhcp || !current.IsDhcp)
            return InterfaceRuntime.Unknown("IPv4 配置方式待确认");
        if (usable)
        {
            if (fresh.DhcpLeaseExpiresUtc is not DateTimeOffset expiry || fresh.DhcpLeaseStartUtc > now)
                return InterfaceRuntime.Unknown("DHCP 租约时间待确认");
            if (expiry > now) return InterfaceRuntime.Ready(current.Address);
        }
        return expiredWindow ? InterfaceRuntime.NoLease() : InterfaceRuntime.WaitingDhcp();
    }

    public LocalNetworkContext CaptureContext(string? selectedInterface = null)
    {
        var interfaces = ReadInterfaces();
        var defaultExit = ReadExit(interfaces);
        var adapters = EnumerateAdapters(interfaces);
        var tunnels = ReadTunnels(interfaces);

        var options = new List<DiagnosticInterfaceOption>();
        foreach (var a in adapters)
        {
            var runIp = a.RunningIPv4?.Address ?? "";
            if (string.IsNullOrEmpty(runIp)) continue;
            bool isDef = defaultExit.Kind == DefaultExitKind.Interface && a.InterfaceLuid != 0 &&
                defaultExit.InterfaceLuid == a.InterfaceLuid && defaultExit.InterfaceIndex == a.InterfaceIndex;
            options.Add(new DiagnosticInterfaceOption(
                Id: a.Id,
                Name: a.Name,
                DisplayName: a.DisplayName,
                IPv4Address: runIp,
                InterfaceIndex: a.InterfaceIndex,
                InterfaceLuid: a.InterfaceLuid,
                IsWiFi: a.IsWiFi,
                IsTunnel: false,
                IsDefault: isDef));
        }
        foreach (var (adapterId, t) in tunnels)
        {
            bool isDef = defaultExit.Kind == DefaultExitKind.Interface && t.InterfaceLuid != 0 &&
                defaultExit.InterfaceLuid == t.InterfaceLuid && defaultExit.InterfaceIndex == t.InterfaceIndex;
            options.Add(new DiagnosticInterfaceOption(
                Id: TunnelId(adapterId, t.InterfaceLuid),
                Name: t.Name,
                DisplayName: $"{t.Name}（隧道）",
                IPv4Address: t.IPv4Address,
                InterfaceIndex: t.InterfaceIndex,
                InterfaceLuid: t.InterfaceLuid,
                IsWiFi: false,
                IsTunnel: true,
                IsDefault: isDef));
        }

        options.Sort((a, b) =>
        {
            int defCmp = b.IsDefault.CompareTo(a.IsDefault);
            if (defCmp != 0) return defCmp;
            return StringComparer.CurrentCultureIgnoreCase.Compare(a.DisplayName, b.DisplayName);
        });

        return new LocalNetworkContext(
            CapturedAt: DateTimeOffset.Now,
            DefaultExit: defaultExit,
            Tunnels: tunnels.Select(t => t.Info).ToArray(),
            Interfaces: options,
            SelectedInterface: selectedInterface);
    }

    public string? EstimateOutboundInterface(string targetIPv4)
    {
        if (!IPv4Math.TryParseIPv4(targetIPv4, out var ipVal) || ipVal == 0)
            return null;

        // 仅按本地路由的最长匹配前缀和总跃点数估算，不建立连接。
        var exit = ReadExit(target: ipVal);
        return exit.Kind == DefaultExitKind.Interface ? exit.InterfaceAlias : null;
    }

    public static string? ResolveSourceIPForInterface(IAdapterInventory inventory, string? interfaceName)
    {
        if (string.IsNullOrWhiteSpace(interfaceName)) return null;
        try
        {
            return ResolveSource(inventory.CaptureContext().Interfaces, interfaceName.Trim());
        }
        catch (Exception ex) when (IsReadFailure(ex))
        {
            return null;
        }
    }

    // 索引可被另一条隧道复用，选择时绑定设备 ID 与当前 LUID。
    private const string TunnelPrefix = "tunnel:";
    internal static string TunnelId(string adapterId, ulong luid) => $"{TunnelPrefix}{luid:X16}:{adapterId}";

    internal static string? ResolveSource(IReadOnlyList<DiagnosticInterfaceOption> options, string name)
    {
        bool Matches(string value) => string.Equals(value, name, StringComparison.OrdinalIgnoreCase);
        var matches = options.Where(i => Matches(i.Name) || Matches(i.DisplayName) || Matches(i.Id))
            .Take(2).ToArray();
        if (matches.Length != 1 || !IPv4Math.TryParseIPv4(matches[0].IPv4Address, out uint ip) ||
            !IsUsableSource(ip)) return null;
        var selected = matches[0];
        if (name.StartsWith(TunnelPrefix, StringComparison.OrdinalIgnoreCase))
        {
            // 仅保留新旧标识格式，普通别名仍可匹配。旧索引或失效标识不能回退到同名接口。
            var key = name.AsSpan(TunnelPrefix.Length);
            if (uint.TryParse(key, out _)) return null;
            int separator = key.IndexOf(':');
            if (separator == 16 && ulong.TryParse(key[..separator], NumberStyles.AllowHexSpecifier,
                    CultureInfo.InvariantCulture, out var luid) &&
                (!selected.IsTunnel || !Matches(selected.Id) || selected.InterfaceLuid != luid ||
                    key[(separator + 1)..].IsWhiteSpace())) return null;
        }
        var address = selected.IPv4Address;
        return options.Count(i => i.IPv4Address == address) == 1 ? address : null;
    }

    internal static bool IsTunnelInterface(NetworkInterfaceType type, string description)
    {
        if (type is NetworkInterfaceType.Tunnel or NetworkInterfaceType.Ppp) return true;
        // 接口名称可由用户修改。只看设备描述，短标记允许编号（如 tun0），避免命中 Fortune。
        var device = description.ToLowerInvariant();
        return TunnelKeywords.Any(kw => device.Contains(kw, StringComparison.Ordinal)) ||
            Regex.IsMatch(device, @"(?<![a-z0-9])(?:u?tun|tunnel|ppp|vpn)[0-9]*(?![a-z0-9])");
    }

    internal static bool IsVirtualNoiseAdapter(NetworkInterface nic)
    {
        if (nic.NetworkInterfaceType is NetworkInterfaceType.Loopback
            or NetworkInterfaceType.Wwanpp or NetworkInterfaceType.Wwanpp2) return true;
        // 名称可由用户修改，不能据此把物理接口排除在概览之外。
        var description = nic.Description;
        return VirtualNonPhysicalKeywords.Any(kw => description.Contains(kw, StringComparison.OrdinalIgnoreCase));
    }

    private static string FormatMac(PhysicalAddress addr)
    {
        var bytes = addr.GetAddressBytes();
        if (bytes.Length == 0) return "";
        return string.Join(":", bytes.Select(b => b.ToString("x2")));
    }

    private static IPv4Configuration ReadRegistryIPv4Config(string adapterGuid, bool fallbackIsDhcp, IReadOnlyList<string> dnsList)
    {
        try
        {
            using var key = Registry.LocalMachine.OpenSubKey(
                $@"SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\{adapterGuid}", false);
            if (key is null)
                return fallbackIsDhcp ? IPv4Configuration.Dhcp with { DnsServers = dnsList } : IPv4Configuration.Empty;

            if (key.GetValue("EnableDHCP", fallbackIsDhcp ? 1 : 0) is not int enableDhcp ||
                enableDhcp is not (0 or 1)) return IPv4Configuration.Empty;
            if (enableDhcp != 0)
                return new IPv4Configuration("DHCP", "", "", "", dnsList);

            string ip = FirstNonEmpty(key.GetValue("IPAddress"));
            string mask = FirstNonEmpty(key.GetValue("SubnetMask"));
            string gw = FirstNonEmpty(key.GetValue("DefaultGateway"));
            if (!IPv4Math.TryParseIPv4(ip, out var address) || address == 0 ||
                !IPv4Math.IsValidSubnetMask(mask, out _) ||
                (gw.Length != 0 && !IPv4Math.TryParseIPv4(gw, out _))) return IPv4Configuration.Empty;
            return new IPv4Configuration("Manual", ip, mask, gw == "0.0.0.0" ? "" : gw, dnsList);
        }
        catch (Exception ex) when (IsReadFailure(ex))
        {
            return fallbackIsDhcp ? IPv4Configuration.Dhcp with { DnsServers = dnsList } : IPv4Configuration.Empty;
        }
    }

    private static (string? Address, DateTimeOffset? Start, DateTimeOffset? Expire) ReadRegistryDhcpLease(string adapterGuid)
    {
        try
        {
            using var key = Registry.LocalMachine.OpenSubKey(
                $@"SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\{adapterGuid}", false);
            if (key is null) return default;

            var address = FirstNonEmpty(key.GetValue("DhcpIPAddress"));
            var start = RegistryTime(key.GetValue("LeaseObtainedTime"));
            var expiry = RegistryTime(key.GetValue("LeaseTerminatesTime"));
            return expiry <= start ? default : (address, start, expiry);
        }
        catch (Exception ex) when (IsReadFailure(ex))
        {
            return default;
        }
    }

    // 注册表的 REG_DWORD 由 .NET 以有符号 int 返回。
    internal static DateTimeOffset? RegistryTime(object? value) =>
        value is int seconds && seconds != -1 ? IpHelperNative.LeaseTime(unchecked((uint)seconds)) : null;

    private static string? DetectUsbProduct(string adapterGuid, string description)
    {
        try
        {
            using var connKey = Registry.LocalMachine.OpenSubKey(
                $@"SYSTEM\CurrentControlSet\Control\Network\{{4D36E972-E325-11CE-BFC1-08002BE10318}}\{adapterGuid}\Connection", false);
            var pnpId = connKey?.GetValue("PnpInstanceID") as string;
            if (!string.IsNullOrWhiteSpace(pnpId) &&
                pnpId.StartsWith("USB\\", StringComparison.OrdinalIgnoreCase))
            {
                using var enumKey = Registry.LocalMachine.OpenSubKey(
                    $@"SYSTEM\CurrentControlSet\Enum\{pnpId}", false);
                var friendly = (enumKey?.GetValue("FriendlyName") as string)
                            ?? (enumKey?.GetValue("DeviceDesc") as string);
                if (!string.IsNullOrWhiteSpace(friendly))
                {
                    int semi = friendly.LastIndexOf(';');
                    return semi >= 0 && semi + 1 < friendly.Length ? friendly[(semi + 1)..].Trim() : friendly.Trim();
                }
                return string.IsNullOrWhiteSpace(description) ? "USB 网卡" : description;
            }
        }
        catch (Exception ex) when (IsReadFailure(ex))
        {
            // 注册表不可读时仅按设备描述识别。
        }

        if (description.Contains("USB", StringComparison.OrdinalIgnoreCase))
            return description;
        return null;
    }

    private static string FirstNonEmpty(object? val)
    {
        if (val is string[] arr)
            return arr.FirstOrDefault(s => !string.IsNullOrWhiteSpace(s))?.Trim() ?? "";
        if (val is string s)
            return s.Trim();
        return "";
    }
}
