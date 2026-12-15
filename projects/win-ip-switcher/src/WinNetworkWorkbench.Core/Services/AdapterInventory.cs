using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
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
        "tailscale", "zerotier", "sing-box", "nekoray", "v2ray", "tun",
        "utun", "ppp", "ipsec", "l2tp", "pptp", "sstp", "anyconnect",
        "fortinet", "globalprotect", "sangfor", "easyconnect", "vpn"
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

    public IReadOnlyList<AdapterService> EnumerateAdapters()
    {
        var leases = IpHelperNative.ReadDhcpLeaseInfos();
        var nics = NetworkInterface.GetAllNetworkInterfaces();
        var wired = new List<AdapterService>();
        var wifi = new List<AdapterService>();

        foreach (var nic in nics)
        {
            if (nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
            if (!nic.Supports(NetworkInterfaceComponent.IPv4)) continue;

            bool isTunnel = IsTunnelInterface(nic);
            if (isTunnel) continue;

            bool isWiFi = nic.NetworkInterfaceType == NetworkInterfaceType.Wireless80211;
            bool isEthernet = nic.NetworkInterfaceType is NetworkInterfaceType.Ethernet
                or NetworkInterfaceType.GigabitEthernet
                or NetworkInterfaceType.FastEthernetT
                or NetworkInterfaceType.FastEthernetFx;

            var usbProduct = DetectUsbProduct(nic.Id, nic.Description);
            if (!isWiFi && !isEthernet && usbProduct is null) continue;

            // Skip Hyper-V / VMware / Wi-Fi Direct / Bluetooth PAN / Cellular WWAN adapters
            if (nic.NetworkInterfaceType is NetworkInterfaceType.Wwanpp or NetworkInterfaceType.Wwanpp2) continue;
            if (IsVirtualNoiseAdapter(nic)) continue;

            var ipProps = nic.GetIPProperties();
            var v4Props = ipProps.GetIPv4Properties();
            uint ifIndex = (uint)v4Props.Index;
            ulong luid = IpHelperNative.GetInterfaceLuidFromIndex(ifIndex) ?? 0;

            var mac = FormatMac(nic.GetPhysicalAddress());
            bool linkActive = nic.OperationalStatus == OperationalStatus.Up;

            // Live running IPv4
            string liveIp = "";
            string liveMask = "";
            foreach (var uni in ipProps.UnicastAddresses)
            {
                if (uni.Address.AddressFamily == AddressFamily.InterNetwork)
                {
                    var ipStr = uni.Address.ToString();
                    if (ipStr != "0.0.0.0")
                    {
                        liveIp = ipStr;
                        liveMask = uni.IPv4Mask?.ToString() ?? "";
                        break;
                    }
                }
            }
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
            var current = new IPv4Configuration(
                ConfigMethod: v4Props.IsDhcpEnabled ? "DHCP" : "Manual",
                Address: liveIp,
                SubnetMask: liveMask,
                Gateway: liveGw,
                DnsServers: dnsList);

            DateTimeOffset? leaseStart = null;
            DateTimeOffset? leaseExp = null;
            if (leases.TryGetValue(nic.Id, out var lease))
            {
                leaseStart = lease.LeaseObtainedUtc;
                leaseExp = lease.LeaseExpiresUtc;
            }
            else
            {
                (leaseStart, leaseExp) = ReadRegistryDhcpLease(nic.Id);
            }

            var service = new AdapterService(
                Id: nic.Id,
                InterfaceIndex: ifIndex,
                InterfaceLuid: luid,
                Name: nic.Name,
                Description: nic.Description,
                HardwareAddress: mac,
                Enabled: true,
                IPv4Enabled: true,
                Config: regConfig,
                Current: current,
                IsWiFi: isWiFi,
                IsEthernet: isEthernet,
                UsbProduct: usbProduct,
                LinkActive: linkActive,
                DevicePresent: true,
                DhcpLeaseStartUtc: leaseStart,
                DhcpLeaseExpiresUtc: leaseExp,
                CustomAlias: _settings.GetAlias(nic.Id));

            if (service.Wired) wired.Add(service);
            else if (service.IsWiFi) wifi.Add(service);
        }

        wired.Sort((a, b) =>
        {
            int usbCmp = (b.UsbProduct is not null).CompareTo(a.UsbProduct is not null);
            if (usbCmp != 0) return usbCmp;
            int upCmp = (b.LinkActive == true).CompareTo(a.LinkActive == true);
            if (upCmp != 0) return upCmp;
            return StringComparer.CurrentCultureIgnoreCase.Compare(a.Name, b.Name);
        });

        wifi.Sort((a, b) =>
        {
            int upCmp = (b.LinkActive == true).CompareTo(a.LinkActive == true);
            if (upCmp != 0) return upCmp;
            return StringComparer.CurrentCultureIgnoreCase.Compare(a.Name, b.Name);
        });

        return [.. wired, .. wifi];
    }

    public IReadOnlyList<TunnelInterfaceInfo> EnumerateTunnels()
    {
        var result = new List<TunnelInterfaceInfo>();
        foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (nic.OperationalStatus != OperationalStatus.Up) continue;
            if (nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
            if (!IsTunnelInterface(nic)) continue;
            if (!nic.Supports(NetworkInterfaceComponent.IPv4)) continue;

            var ipProps = nic.GetIPProperties();
            uint ifIndex = (uint)ipProps.GetIPv4Properties().Index;
            ulong luid = IpHelperNative.GetInterfaceLuidFromIndex(ifIndex) ?? 0;

            foreach (var uni in ipProps.UnicastAddresses)
            {
                if (uni.Address.AddressFamily == AddressFamily.InterNetwork)
                {
                    var ip = uni.Address.ToString();
                    if (ip != "0.0.0.0" && !ip.StartsWith("169.254.", StringComparison.Ordinal))
                    {
                        result.Add(new TunnelInterfaceInfo(
                            Name: nic.Name,
                            Description: nic.Description,
                            InterfaceIndex: ifIndex,
                            InterfaceLuid: luid,
                            IPv4Address: ip,
                            SubnetMask: uni.IPv4Mask?.ToString() ?? "255.255.255.255"));
                        break;
                    }
                }
            }
        }
        return result;
    }

    public IReadOnlyList<KernelRouteEntry> ReadKernelRoutes()
    {
        var hints = BuildInterfaceHints();
        return IpHelperNative.ReadIPv4RoutingTable(hints);
    }

    public DefaultExit ReadDefaultExit()
    {
        try
        {
            var hints = BuildInterfaceHints();
            var wifiLuids = BuildWiFiLuidSet();
            var routes = IpHelperNative.ReadIPv4RoutingTable(hints);

            var defaults = routes
                .Where(r => r.IsDefault && !r.IsLoopback)
                .Select(r =>
                {
                    uint ifMetric = IpHelperNative.GetIPv4InterfaceMetric(r.InterfaceLuid) ?? 0;
                    ulong totalMetric = (ulong)r.Metric + ifMetric;
                    return (Route: r, TotalMetric: totalMetric);
                })
                .OrderBy(x => x.TotalMetric)
                .ToList();

            if (defaults.Count == 0)
                return DefaultExit.Absent();

            var bestMetric = defaults[0].TotalMetric;
            var tied = defaults
                .Where(x => x.TotalMetric == bestMetric)
                .Select(x => x.Route.InterfaceLuid)
                .Distinct()
                .ToList();

            if (tied.Count > 1)
                return DefaultExit.Unknown("存在多个同优先级默认出口，无法唯一确认");

            var winner = defaults[0].Route;
            if (winner.InterfaceLuid == 0 && winner.InterfaceIndex == 0)
                return DefaultExit.Unknown("默认出口接口索引无效");

            bool isWiFi = wifiLuids.Contains(winner.InterfaceLuid);
            return new DefaultExit(
                Kind: DefaultExitKind.Interface,
                InterfaceAlias: winner.InterfaceAlias,
                InterfaceIndex: winner.InterfaceIndex,
                InterfaceLuid: winner.InterfaceLuid,
                IsWiFi: isWiFi,
                IsTunnel: winner.IsTunnel,
                Gateway: winner.Gateway);
        }
        catch (Exception ex)
        {
            return DefaultExit.Unknown(ex.Message);
        }
    }

    public InterfaceRuntime ObserveRuntime(AdapterService service, bool expiredWindow)
    {
        try
        {
            var fresh = EnumerateAdapters().FirstOrDefault(a =>
                string.Equals(a.Id, service.Id, StringComparison.OrdinalIgnoreCase));
            if (fresh is null || !fresh.DevicePresent)
                return InterfaceRuntime.Unknown("未检测到网卡设备");

            if (fresh.LinkActive != true)
                return InterfaceRuntime.Disconnected();

            if (fresh.Config.IsManual)
            {
                if (fresh.Current.HasUsableAddress &&
                    string.Equals(fresh.Current.Address, fresh.Config.Address, StringComparison.Ordinal) &&
                    string.Equals(fresh.Current.SubnetMask, fresh.Config.SubnetMask, StringComparison.Ordinal))
                {
                    return InterfaceRuntime.Ready(fresh.Current.Address);
                }
                return fresh.Current.HasUsableAddress
                    ? InterfaceRuntime.Unknown($"当前运行 {fresh.Current.Address}，与目标配置不一致")
                    : InterfaceRuntime.Unknown("静态 IPv4 尚未生效");
            }

            // DHCP mode
            var ip = fresh.Current.Address;
            bool usable = fresh.Current.HasUsableAddress && !ip.StartsWith("169.254.", StringComparison.Ordinal);
            bool leaseValid = true;
            if (fresh.DhcpLeaseExpiresUtc is DateTimeOffset exp)
            {
                leaseValid = exp > DateTimeOffset.UtcNow;
            }
            if (usable && leaseValid)
                return InterfaceRuntime.Ready(ip);

            return expiredWindow ? InterfaceRuntime.NoLease() : InterfaceRuntime.WaitingDhcp();
        }
        catch (Exception ex)
        {
            return InterfaceRuntime.Unknown(ex.Message);
        }
    }

    public LocalNetworkContext CaptureContext(string? selectedInterface = null)
    {
        var defaultExit = ReadDefaultExit();
        var adapters = EnumerateAdapters();
        var tunnels = EnumerateTunnels();

        var options = new List<DiagnosticInterfaceOption>();
        foreach (var a in adapters)
        {
            var runIp = a.RunningIPv4?.Address ?? "";
            if (string.IsNullOrEmpty(runIp)) continue;
            bool isDef = defaultExit.Kind == DefaultExitKind.Interface && defaultExit.InterfaceLuid == a.InterfaceLuid;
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
        foreach (var t in tunnels)
        {
            bool isDef = defaultExit.Kind == DefaultExitKind.Interface && defaultExit.InterfaceLuid == t.InterfaceLuid;
            options.Add(new DiagnosticInterfaceOption(
                Id: $"tunnel:{t.InterfaceIndex}",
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
            Tunnels: tunnels,
            Interfaces: options,
            SelectedInterface: selectedInterface);
    }

    public string? EstimateOutboundInterface(string targetIPv4)
    {
        if (!IPv4Math.TryParseIPv4(targetIPv4, out var ipVal) || ipVal == 0)
            return null;

        try
        {
            using var sock = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
            sock.Connect(IPv4Math.ToIPAddress(ipVal), 33434);
            if (sock.LocalEndPoint is IPEndPoint localEp)
            {
                var localIp = localEp.Address.ToString();
                var ctx = CaptureContext();
                var matches = ctx.Interfaces.Where(i => string.Equals(i.IPv4Address, localIp, StringComparison.Ordinal)).ToList();
                return matches.Count == 1 ? matches[0].DisplayName : localIp;
            }
        }
        catch
        {
            // Ignore unreachable estimate
        }
        return null;
    }

    public static string? ResolveSourceIPForInterface(IAdapterInventory inventory, string? interfaceName)
    {
        if (string.IsNullOrWhiteSpace(interfaceName)) return null;
        var ctx = inventory.CaptureContext();
        var match = ctx.Interfaces.FirstOrDefault(i =>
            string.Equals(i.Name, interfaceName, StringComparison.OrdinalIgnoreCase) ||
            string.Equals(i.DisplayName, interfaceName, StringComparison.OrdinalIgnoreCase) ||
            string.Equals(i.Id, interfaceName, StringComparison.OrdinalIgnoreCase));
        return match?.IPv4Address;
    }

    // ==================== Helpers ====================

    private Dictionary<ulong, (string Alias, bool IsTunnel, bool IsLoopback)> BuildInterfaceHints()
    {
        var hints = new Dictionary<ulong, (string, bool, bool)>();
        foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
        {
            try
            {
                if (!nic.Supports(NetworkInterfaceComponent.IPv4)) continue;
                uint idx = (uint)nic.GetIPProperties().GetIPv4Properties().Index;
                var luid = IpHelperNative.GetInterfaceLuidFromIndex(idx);
                if (luid is ulong l && l != 0)
                {
                    hints[l] = (nic.Name, IsTunnelInterface(nic), nic.NetworkInterfaceType == NetworkInterfaceType.Loopback);
                }
            }
            catch
            {
                // Skip transient adapters
            }
        }
        return hints;
    }

    private HashSet<ulong> BuildWiFiLuidSet()
    {
        var set = new HashSet<ulong>();
        foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
        {
            try
            {
                if (nic.NetworkInterfaceType != NetworkInterfaceType.Wireless80211) continue;
                if (!nic.Supports(NetworkInterfaceComponent.IPv4)) continue;
                uint idx = (uint)nic.GetIPProperties().GetIPv4Properties().Index;
                if (IpHelperNative.GetInterfaceLuidFromIndex(idx) is ulong l && l != 0) set.Add(l);
            }
            catch
            {
                // Ignore
            }
        }
        return set;
    }

    private static bool IsTunnelInterface(NetworkInterface nic)
    {
        if (nic.NetworkInterfaceType is NetworkInterfaceType.Tunnel or NetworkInterfaceType.Ppp)
            return true;
        var combined = $"{nic.Name} {nic.Description}".ToLowerInvariant();
        foreach (var kw in TunnelKeywords)
        {
            if (combined.Contains(kw, StringComparison.Ordinal))
                return true;
        }
        return false;
    }

    private static bool IsVirtualNoiseAdapter(NetworkInterface nic)
    {
        var combined = $"{nic.Name} {nic.Description}".ToLowerInvariant();
        foreach (var kw in VirtualNonPhysicalKeywords)
        {
            if (combined.Contains(kw, StringComparison.Ordinal))
                return true;
        }
        return false;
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
                return fallbackIsDhcp ? IPv4Configuration.Dhcp : IPv4Configuration.Empty;

            int enableDhcp = Convert.ToInt32(key.GetValue("EnableDHCP", fallbackIsDhcp ? 1 : 0));
            if (enableDhcp != 0)
                return new IPv4Configuration("DHCP", "", "", "", dnsList);

            string ip = FirstNonEmpty(key.GetValue("IPAddress"));
            string mask = FirstNonEmpty(key.GetValue("SubnetMask"));
            string gw = FirstNonEmpty(key.GetValue("DefaultGateway"));
            return new IPv4Configuration("Manual", ip, mask, gw, dnsList);
        }
        catch
        {
            return fallbackIsDhcp ? IPv4Configuration.Dhcp : IPv4Configuration.Empty;
        }
    }

    private static (DateTimeOffset? Start, DateTimeOffset? Expire) ReadRegistryDhcpLease(string adapterGuid)
    {
        try
        {
            using var key = Registry.LocalMachine.OpenSubKey(
                $@"SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\{adapterGuid}", false);
            if (key is null) return (null, null);

            DateTimeOffset? start = null;
            DateTimeOffset? exp = null;
            if (key.GetValue("LeaseObtainedTime") is int s && s > 0)
                start = DateTimeOffset.FromUnixTimeSeconds(s);
            if (key.GetValue("LeaseTerminatesTime") is int e && e > 0)
                exp = DateTimeOffset.FromUnixTimeSeconds(e);
            return (start, exp);
        }
        catch
        {
            return (null, null);
        }
    }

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
        catch
        {
            // Ignore registry lookup failures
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
