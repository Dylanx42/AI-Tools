using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Services;
using Xunit;

namespace WinNetworkWorkbench.Tests;

public sealed class RoutePolicyAndLedgerTests : IDisposable
{
    private readonly string _tempDir;

    public RoutePolicyAndLedgerTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), "WinNetWBTests-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try { if (Directory.Exists(_tempDir)) Directory.Delete(_tempDir, recursive: true); } catch { }
    }

    private static AdapterService MakeWiredAdapter(string ip = "192.168.50.10", string mask = "255.255.255.0") => new(
        Id: "{11111111-2222-3333-4444-555555555555}",
        InterfaceIndex: 12,
        InterfaceLuid: 10012UL,
        Name: "以太网 2",
        Description: "USB GbE Family Controller",
        HardwareAddress: "aa:bb:cc:dd:ee:01",
        Enabled: true,
        IPv4Enabled: true,
        Config: new IPv4Configuration("Manual", ip, mask, ""),
        Current: new IPv4Configuration("Manual", ip, mask, ""),
        IsWiFi: false,
        IsEthernet: true,
        UsbProduct: "Realtek USB GbE",
        LinkActive: true,
        DevicePresent: true);

    private static AdapterService MakeWiFiAdapter() => new(
        Id: "{99999999-2222-3333-4444-555555555555}",
        InterfaceIndex: 5,
        InterfaceLuid: 10005UL,
        Name: "WLAN",
        Description: "Intel Wi-Fi 6E",
        HardwareAddress: "aa:bb:cc:dd:ee:99",
        Enabled: true,
        IPv4Enabled: true,
        Config: IPv4Configuration.Dhcp,
        Current: new IPv4Configuration("DHCP", "192.168.1.50", "255.255.255.0", "192.168.1.1"),
        IsWiFi: true,
        IsEthernet: false,
        UsbProduct: null,
        LinkActive: true,
        DevicePresent: true);

    private static KernelRouteEntry DirectSubnetRoute(AdapterService nic, string cidr)
    {
        var p = IPv4Prefix.Parse(cidr).Value!;
        return new KernelRouteEntry(p, "0.0.0.0", nic.InterfaceIndex, nic.InterfaceLuid, nic.Name, 2, 1, 25, false, false);
    }

    [Fact]
    public void RouteIntentRejectsWiFiAndDefaultAndReservedAndNonZeroHostBits()
    {
        var wired = MakeWiredAdapter();
        var wifi = MakeWiFiAdapter();

        Assert.NotNull(RouteIntent.Create(wifi, "10.20.0.0/16", "192.168.1.1").Error);
        Assert.NotNull(RouteIntent.Create(wired, "0.0.0.0/0", "192.168.50.1").Error);
        Assert.NotNull(RouteIntent.Create(wired, "10.20.0.5/24", "192.168.50.1").Error); // non-zero host bits
        Assert.NotNull(RouteIntent.Create(wired, "127.0.0.0/8", "192.168.50.1").Error); // reserved
        Assert.NotNull(RouteIntent.Create(wired, "169.254.0.0/16", "192.168.50.1").Error); // reserved
        Assert.NotNull(RouteIntent.Create(wired, "192.168.50.0/24", "192.168.50.1").Error); // gateway inside prefix
    }

    [Fact]
    public void RoutePolicyBlocksTunnelOverlapAndOffSubnetGateway()
    {
        var wired = MakeWiredAdapter();
        var intent = RouteIntent.Create(wired, "10.99.0.0/16", "192.168.50.1").Value!;
        var direct = DirectSubnetRoute(wired, "192.168.50.0/24");
        var vpnOverlap = new KernelRouteEntry(
            IPv4Prefix.Parse("10.99.1.0/24").Value!, "10.200.0.1", 99, 99000UL, "Clash", 3, 1, 5, IsTunnel: true, IsLoopback: false);

        Assert.Throws<RoutePolicyException>(() =>
            RoutePolicy.Validate(intent, wired, wired.Config, [direct, vpnOverlap], live: true));

        var badHop = RouteIntent.Create(wired, "10.99.0.0/16", "192.168.51.1").Value!;
        Assert.Throws<RoutePolicyException>(() =>
            RoutePolicy.Validate(badHop, wired, wired.Config, [direct], live: true));
    }

    private sealed class FakeRouteKernel : IRouteKernelMutator
    {
        public List<KernelRouteEntry> Table { get; } = [];
        public bool TamperMetricOnAdd { get; set; }

        public void AddRoute(RouteIntent intent, uint metric)
        {
            Table.Add(new KernelRouteEntry(
                intent.Prefix,
                intent.Gateway,
                intent.InterfaceIndex,
                intent.InterfaceLuid,
                intent.InterfaceAlias,
                OwnedRoute.NetMgmtProtocol,
                OwnedRoute.ManualOrigin,
                TamperMetricOnAdd ? metric + 1 : metric,
                false,
                false));
        }

        public void DeleteRoute(OwnedRoute owned)
        {
            Table.RemoveAll(r => r.Prefix == owned.Intent.Prefix && r.InterfaceLuid == owned.Intent.InterfaceLuid);
        }
    }

    [Fact]
    public void RouteLedgerAddConfirmUndoAndExternalModificationProtection()
    {
        var wired = MakeWiredAdapter();
        var kernel = new FakeRouteKernel();
        kernel.Table.Add(DirectSubnetRoute(wired, "192.168.50.0/24"));

        var ledger = new RouteLedger(_tempDir);
        var intent = RouteIntent.Create(wired, "10.88.0.0/16", "192.168.50.1").Value!;

        var owned = ledger.Add("op-1", intent, wired, wired.Config, () => kernel.Table.ToList(), kernel, live: true);
        Assert.NotNull(owned.Confirmed);
        Assert.NotNull(ledger.ReadRecord());

        // Second managed route blocked while first exists
        var intent2 = RouteIntent.Create(wired, "10.89.0.0/16", "192.168.50.1").Value!;
        Assert.Throws<RoutePolicyException>(() =>
            ledger.Add("op-2", intent2, wired, wired.Config, () => kernel.Table.ToList(), kernel, live: true));

        // Simulate external tampering of route gateway -> Undo MUST refuse auto-delete
        int idx = kernel.Table.FindIndex(r => r.Prefix == intent.Prefix);
        var originalRow = kernel.Table[idx];
        kernel.Table[idx] = originalRow with { Gateway = "192.168.50.254" };
        Assert.Throws<RoutePolicyException>(() =>
            ledger.Undo(owned, wired, () => kernel.Table.ToList(), kernel));

        // Restore exact matching row -> Undo succeeds and cleans ledger
        kernel.Table[idx] = originalRow;
        bool deleted = ledger.Undo(owned, wired, () => kernel.Table.ToList(), kernel);
        Assert.True(deleted);
        Assert.Null(ledger.ReadRecord());
    }

    [Fact]
    public void RouteLedgerReadbackMismatchLeavesUnconfirmedRecordAndBlocksAutoUndo()
    {
        var wired = MakeWiredAdapter();
        var kernel = new FakeRouteKernel { TamperMetricOnAdd = true };
        kernel.Table.Add(DirectSubnetRoute(wired, "192.168.50.0/24"));

        var ledger = new RouteLedger(_tempDir);
        var intent = RouteIntent.Create(wired, "10.77.0.0/16", "192.168.50.1").Value!;

        Assert.Throws<RouteReadbackException>(() =>
            ledger.Add("op-bad", intent, wired, wired.Config, () => kernel.Table.ToList(), kernel, live: true));

        var unconfirmed = ledger.ReadRecord();
        Assert.NotNull(unconfirmed);
        Assert.Null(unconfirmed!.Confirmed);

        Assert.Throws<RoutePolicyException>(() =>
            ledger.Undo(unconfirmed, wired, () => kernel.Table.ToList(), kernel));
    }

    private sealed class FakeInventory(AdapterService nic, DefaultExit exit) : IAdapterInventory
    {
        public IReadOnlyList<AdapterService> EnumerateAdapters() => [nic];
        public IReadOnlyList<TunnelInterfaceInfo> EnumerateTunnels() => [];
        public IReadOnlyList<KernelRouteEntry> ReadKernelRoutes() => [];
        public DefaultExit ReadDefaultExit() => exit;
        public InterfaceRuntime ObserveRuntime(AdapterService service, bool expiredWindow) => InterfaceRuntime.Ready("10.1.1.2");
        public LocalNetworkContext CaptureContext(string? selectedInterface = null) => new(DateTimeOffset.Now, exit, [], [], selectedInterface);
        public string? EstimateOutboundInterface(string targetIPv4) => nic.Name;
    }

    private sealed class FakeExecutor(OperationPhase resultPhase, bool ipv4Changed) : IPrivilegedChangeExecutor
    {
        public Task<ElevatedApplyResponse> ExecuteAsync(ElevatedApplyRequest request, CancellationToken ct = default) =>
            Task.FromResult(new ElevatedApplyResponse(
                resultPhase, "模拟执行完成", ipv4Changed, false, null, DefaultExit.Absent(), DefaultExit.Absent(),
                [new OperationEvent(DateTimeOffset.Now, "模拟", "执行")]));
    }

    [Fact]
    public async Task SwitchMonitorEnforcesWiFiDoubleConfirmAndSavesCheckpoint()
    {
        var settings = new SettingsStore(_tempDir);
        var ledger = new RouteLedger(_tempDir);
        var wifi = MakeWiFiAdapter();
        var inv = new FakeInventory(wifi, DefaultExit.Absent());
        var monitor = new SwitchMonitor(inv, settings, ledger, new FakeExecutor(OperationPhase.Verified, ipv4Changed: true));

        var target = new IPv4Configuration("Manual", "192.168.1.99", "255.255.255.0", "192.168.1.1");
        monitor.Prepare(new SwitchPlan("op-wifi", "Wi-Fi 切换", wifi, target, RouteActionPlan.None));

        // Without Wi-Fi confirmation must throw
        await Assert.ThrowsAsync<InvalidOperationException>(() => monitor.SubmitAsync(confirmedWiFi: false));

        // With confirmation succeeds and persists rollback checkpoint + last operation
        var rep = await monitor.SubmitAsync(confirmedWiFi: true);
        Assert.Equal(OperationPhase.Verified, rep.Phase);
        Assert.True(settings.Read(d => d.PreviousIPv4Configurations.ContainsKey(wifi.RecoveryKey)));
        Assert.Null(settings.Read(d => d.PendingRecovery));
        monitor.CancelObservation();
    }

    [Fact]
    public void SettingsStorePresetCrudAndValidation()
    {
        var settings = new SettingsStore(_tempDir);
        var wired = MakeWiredAdapter();

        // Save valid no-gateway preset without applying to NIC
        var p1 = settings.SavePreset(wired.Id, wired.RecoveryKey, "机房维护网段", "172.30.253.200", "255.255.255.0", "");
        Assert.Equal("机房维护网段", p1.Name);
        Assert.Equal("", p1.Router);
        Assert.Contains(p1.Id, settings.Read(d => d.RecentPresets[wired.RecoveryKey]));

        // Reject duplicate name on same adapter
        Assert.Throws<InvalidOperationException>(() =>
            settings.SavePreset(wired.Id, wired.RecoveryKey, "机房维护网段", "10.0.0.2", "255.255.255.0", ""));

        // Reject invalid IP / mask
        Assert.Throws<InvalidOperationException>(() =>
            settings.SavePreset(wired.Id, wired.RecoveryKey, "坏参数", "999.0.0.1", "255.255.255.0", ""));

        // Rename preset + conflict check
        var p2 = settings.SavePreset(wired.Id, wired.RecoveryKey, "管理口", "192.168.100.10", "255.255.255.0", "192.168.100.1");
        Assert.Throws<InvalidOperationException>(() => settings.RenamePreset(p2.Id, "机房维护网段"));
        var renamed = settings.RenamePreset(p2.Id, "核心交换机管理口");
        Assert.Equal("核心交换机管理口", renamed.Name);

        // Delete cleans up both SavedIPv4Presets and RecentPresets
        settings.DeletePreset(p1.Id);
        Assert.DoesNotContain(settings.Read(d => d.SavedIPv4Presets), x => x.Id == p1.Id);
        Assert.DoesNotContain(p1.Id, settings.Read(d => d.RecentPresets[wired.RecoveryKey]));
    }
}
