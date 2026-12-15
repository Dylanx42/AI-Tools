using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Validation;

namespace WinNetworkWorkbench.Core.Services;

public static class SelfCheckRunner
{
    public static async Task<int> RunAsync(TextWriter output, string appVersion = "2.5.0-win.1")
    {
        try
        {
            // 1. Core invariant assertions (matching macOS --self-check)
            Assert(IPv4Math.TryParseIPv4("192.168.1.10", out _), "validIP failed");
            Assert(!IPv4Math.TryParseIPv4("010.0.0.1", out _), "leading-zero IP should fail");
            Assert(IPv4Math.IsValidSubnetMask("255.255.255.0", out _), "validMask failed");
            Assert(!IPv4Math.IsValidSubnetMask("255.0.255.0", out _), "non-contiguous mask should fail");

            var (manual, err) = ManualIPv4.Parse("10.10.0.2", "255.255.255.0", "");
            Assert(manual is not null && err is null && manual.Gateway == "", "no-gateway ManualIPv4 failed");
            var cfg = manual!.ToConfiguration(["114.114.114.114"]);
            Assert(cfg.IsManual && cfg.HasUsableAddress && cfg.DnsServers?.Count == 1, "IPv4Configuration mutation failed");

            output.WriteLine($"版本 {appVersion} · {Environment.ProcessPath ?? AppContext.BaseDirectory}");

            var settings = new SettingsStore();
            var inventory = new WindowsAdapterInventory(settings);

            // 2. Read kernel IPv4 routing table
            IReadOnlyList<KernelRouteEntry> routes;
            try
            {
                routes = inventory.ReadKernelRoutes();
                output.WriteLine($"已只读解析内核 IPv4 路由表，共 {routes.Count} 条。");
            }
            catch (Exception ex)
            {
                output.WriteLine($"错误：无法解析内核 IPv4 路由表：{ex.Message}");
                return 1;
            }

            // 3. Default exit & tunnels
            var defExit = inventory.ReadDefaultExit();
            output.WriteLine($"IPv4 默认出口：{defExit.DisplayLabel}");

            var tunnels = inventory.EnumerateTunnels();
            output.WriteLine(tunnels.Count > 0
                ? $"IPv4 隧道：{string.Join(", ", tunnels.Select(t => $"{t.Name}({t.IPv4Address})"))}"
                : "IPv4 隧道：暂无");

            // 4. Adapters
            var adapters = inventory.EnumerateAdapters();
            foreach (var a in adapters)
            {
                var rt = inventory.ObserveRuntime(a, expiredWindow: false);
                var kind = a.IsWiFi ? "Wi-Fi" : a.UsbProduct is not null ? $"USB有线({a.UsbProduct})" : "有线";
                output.WriteLine($"  [{kind}] {a.DisplayName} ({a.HardwareAddress}) · {rt.Text} · 配置: {a.Config.SummaryText}");
            }
            output.WriteLine($"校验通过；当前系统发现 {adapters.Count} 个可配置 IPv4 网卡。");

            // 5. Unprivileged ICMP loopback self-test
            var (ok, minRtt, icmpErr) = await IcmpProberSession.LoopbackSelfTestAsync();
            if (!ok)
            {
                output.WriteLine($"错误：无特权 ICMP 环回自检（127.0.0.1）失败：{icmpErr}");
                return 1;
            }
            output.WriteLine($"无特权 ICMP 环回自检（127.0.0.1）通过，RTT {minRtt:F3} ms。");

            // 6. External tool inventory
            var tools = ToolLocator.ProbeInventory();
            output.WriteLine("外部工具探测状态：" +
                             $"tracert={tools.TracertPath ?? "未安装"}, " +
                             $"nmap={tools.NmapPath ?? "未安装"}, " +
                             $"netsh={tools.NetshPath ?? "未安装"}, " +
                             $"route={tools.RoutePath ?? "未安装"}");

            return 0;
        }
        catch (Exception ex)
        {
            output.WriteLine($"自检失败：{ex.Message}");
            return 1;
        }
    }

    private static void Assert(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException($"自检断言失败：{message}");
    }
}
