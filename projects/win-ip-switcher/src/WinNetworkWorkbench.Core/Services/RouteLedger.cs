using System.Security.Cryptography;
using System.Text.Json;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Native;
using WinNetworkWorkbench.Core.Validation;

namespace WinNetworkWorkbench.Core.Services;

public sealed class RoutePolicyException(string message) : Exception(message);
public sealed class RouteReadbackException(string message) : Exception(message);

public interface IRouteKernelMutator
{
    void AddRoute(RouteIntent intent, uint metric);
    void DeleteRoute(OwnedRoute owned);
}

public sealed class WindowsRouteKernelMutator : IRouteKernelMutator
{
    public void AddRoute(RouteIntent intent, uint metric) => IpHelperNative.CreateIPv4Route(intent, metric);
    public void DeleteRoute(OwnedRoute owned) => IpHelperNative.DeleteIPv4Route(owned);
}

public static class RoutePolicy
{
    public static void Validate(
        RouteIntent intent,
        AdapterService service,
        IPv4Configuration target,
        IReadOnlyList<KernelRouteEntry> kernelRoutes,
        bool live)
    {
        if (!service.Wired)
            throw new RoutePolicyException("临时路由仅支持有线维护接口。");
        if (!service.DevicePresent || !service.CanConfigure)
            throw new RoutePolicyException("选定网卡不可用或未启用 IPv4，无法配置临时路由。");
        if (string.IsNullOrWhiteSpace(service.HardwareAddress))
            throw new RoutePolicyException("无法获取选定网卡的 MAC 地址指纹，已拒绝添加受管路由。");

        // Re-validate intent invariants
        var (checkedIntent, intentErr) = RouteIntent.Create(service, intent.Prefix.ToCidrString(), intent.Gateway);
        if (checkedIntent is null)
            throw new RoutePolicyException(intentErr ?? "临时路由意图无效。");

        if (!IPv4Math.TryParseIPv4(intent.Gateway, out var hop))
            throw new RoutePolicyException("下一跳 IPv4 地址格式无效。");

        // Local subnet check
        var effectiveLocal = target.IsManual ? target : service.Current;
        if (!effectiveLocal.HasUsableAddress ||
            !IPv4Math.TryParseIPv4(effectiveLocal.Address, out var localIp) ||
            !IPv4Math.IsValidSubnetMask(effectiveLocal.SubnetMask, out var localMask))
        {
            throw new RoutePolicyException("当前网卡缺少有效的本地 IPv4 地址与子网掩码，无法校验下一跳直连子网。");
        }

        uint localNet = localIp & localMask;
        int localBits = IPv4Math.MaskToPrefixLength(localMask);
        var localPrefix = new IPv4Prefix(localNet, localBits);

        if (!localPrefix.Contains(hop))
            throw new RoutePolicyException($"下一跳 {intent.Gateway} 不在网卡直连子网 {localPrefix} 内。");
        if (hop == localIp)
            throw new RoutePolicyException("下一跳不能是本机当前 IPv4 地址。");
        if (localBits < 31 && (hop == localPrefix.Network || hop == localPrefix.Broadcast))
            throw new RoutePolicyException($"下一跳 {intent.Gateway} 不能是直连子网的网络地址或广播地址。");
        if (intent.Prefix.Contains(localIp))
            throw new RoutePolicyException($"目的网段 {intent.Prefix} 不能包含本机网卡地址 {effectiveLocal.Address}。");

        // Kernel route conflict checks
        foreach (var row in kernelRoutes)
        {
            if (row.IsLoopback) continue;

            // Reject overlap with any tunnel/VPN route
            if (row.IsTunnel && !row.IsDefault && row.Prefix.Overlaps(intent.Prefix))
                throw new RoutePolicyException($"目的网段 {intent.Prefix} 与隧道/VPN 路由 {row.Prefix}（{row.InterfaceAlias}）冲突。");

            // Reject exact same prefix route
            if (!row.IsDefault && row.Prefix == intent.Prefix)
                throw new RoutePolicyException($"路由表中已存在相同目的路由 {row.Prefix}（经由 {row.InterfaceAlias}）。");

            // Reject overlap with any non-/0 route
            if (!row.IsDefault && row.Prefix.Overlaps(intent.Prefix))
                throw new RoutePolicyException($"目的网段 {intent.Prefix} 与既有路由 {row.Prefix}（{row.InterfaceAlias}）重叠。");

            // Reject competing gateway route on another interface (tunnel or non-/0)
            if (row.InterfaceLuid != service.InterfaceLuid && !row.IsDefault && row.Prefix.Contains(hop))
                throw new RoutePolicyException($"下一跳 {intent.Gateway} 被其他接口路由 {row.Prefix}（{row.InterfaceAlias}）覆盖。");
        }

        // Live reachability check: longest-prefix-match covering hop must be direct on service
        if (live || !target.IsManual || target.ValueEquals(service.Config))
        {
            var covering = kernelRoutes
                .Where(r => !r.IsLoopback && !r.IsDefault && r.Prefix.Contains(hop))
                .ToList();
            if (covering.Count == 0)
                throw new RoutePolicyException($"当前内核路由表中未找到覆盖下一跳 {intent.Gateway} 的直连路由。");

            int maxBits = covering.Max(r => r.Prefix.Bits);
            var longest = covering.Where(r => r.Prefix.Bits == maxBits).ToList();
            foreach (var r in longest)
            {
                if (r.InterfaceLuid != service.InterfaceLuid || !r.IsDirect)
                {
                    throw new RoutePolicyException(
                        $"下一跳 {intent.Gateway} 的最长匹配路由（{r.Prefix} -> {r.InterfaceAlias}）并非选定接口的直连子网。");
                }
            }
        }
    }
}

public sealed class RouteLedger
{
    private readonly string _ledgerPath;
    private readonly string _lockPath;

    public RouteLedger(string storageDirectory)
    {
        Directory.CreateDirectory(storageDirectory);
        _ledgerPath = Path.Combine(storageDirectory, "route-v1.json");
        _lockPath = Path.Combine(storageDirectory, "route-v1.json.lock");
    }

    public OwnedRoute? ReadRecord()
    {
        try
        {
            if (!File.Exists(_ledgerPath)) return null;
            var json = File.ReadAllText(_ledgerPath);
            return JsonSerializer.Deserialize<OwnedRoute>(json, SettingsStore.JsonOptions);
        }
        catch
        {
            return null;
        }
    }

    public OwnedRoute Add(
        string operationId,
        RouteIntent intent,
        AdapterService service,
        IPv4Configuration target,
        Func<IReadOnlyList<KernelRouteEntry>> readKernelRoutes,
        IRouteKernelMutator mutator,
        bool live = true)
    {
        using var fileLock = AcquireExclusiveLock();

        var existing = ReadRecord();
        if (existing is not null)
            throw new RoutePolicyException($"已有受管临时路由 {existing.Intent.Prefix}（{existing.Intent.InterfaceAlias}），每次仅允许管理 1 条，请先撤销后再添加。");

        var routesBefore = readKernelRoutes();
        RoutePolicy.Validate(intent, service, target, routesBefore, live);

        uint marker = (uint)RandomNumberGenerator.GetInt32(1, 0x3FFFFFFF);
        uint assignedMetric = PickNonConflictingMetric(routesBefore, marker);

        var unconfirmed = new OwnedRoute(
            OperationId: operationId,
            ServiceKey: service.RecoveryKey,
            Mac: service.HardwareAddress,
            Intent: intent,
            Marker: marker,
            AssignedMetric: assignedMetric,
            Confirmed: null);

        // Persist intent atomically BEFORE mutating kernel
        WriteRecordAtomic(unconfirmed);

        try
        {
            mutator.AddRoute(intent, assignedMetric);
        }
        catch
        {
            // Kernel add failed before taking effect: verify absent before cleaning ledger
            try
            {
                var afterFail = readKernelRoutes();
                bool stillAbsent = !afterFail.Any(r => r.Prefix == intent.Prefix && r.InterfaceLuid == intent.InterfaceLuid);
                if (stillAbsent) DeleteRecordIfExists();
            }
            catch
            {
                // Keep unconfirmed record for manual inspection
            }
            throw;
        }

        // Kernel readback verification
        var routesAfter = readKernelRoutes();
        var matching = routesAfter.Where(r => unconfirmed.Matches(r)).ToList();
        if (matching.Count != 1)
        {
            throw new RouteReadbackException(
                $"临时路由已提交，但内核回读发现 {matching.Count} 条匹配项（预期 1 条）。已保留账本记录，请人工核对后再清理。");
        }

        var confirmed = unconfirmed with { Confirmed = matching[0] };
        WriteRecordAtomic(confirmed);
        return confirmed;
    }

    public bool Undo(
        OwnedRoute owned,
        AdapterService service,
        Func<IReadOnlyList<KernelRouteEntry>> readKernelRoutes,
        IRouteKernelMutator mutator)
    {
        using var fileLock = AcquireExclusiveLock();

        var stored = ReadRecord();
        if (stored is null || !string.Equals(stored.OperationId, owned.OperationId, StringComparison.Ordinal))
            throw new RoutePolicyException("路由账本已发生变化或记录不存在，拒绝自动撤销。");

        if (!service.Wired)
            throw new RoutePolicyException("仅允许在有线网卡上撤销受管临时路由。");

        if (!string.Equals(stored.ServiceKey, service.RecoveryKey, StringComparison.OrdinalIgnoreCase) ||
            !string.Equals(stored.Mac, service.HardwareAddress, StringComparison.OrdinalIgnoreCase) ||
            stored.Intent.InterfaceLuid != service.InterfaceLuid)
        {
            throw new RoutePolicyException("当前网卡身份（接口或 MAC）与路由账本不符，拒绝自动删除。");
        }

        var routesBefore = readKernelRoutes();
        var samePrefix = routesBefore.Where(r => r.Prefix == stored.Intent.Prefix).ToList();
        if (samePrefix.Count == 0)
        {
            // Already absent in kernel; clean up ledger
            DeleteRecordIfExists();
            return false;
        }

        if (stored.Confirmed is null)
            throw new RoutePolicyException("该受管路由初次添加时缺少完整内核回读指纹，已拒绝自动删除，请人工核对路由表。");

        if (samePrefix.Count != 1 || !stored.Matches(samePrefix[0]))
            throw new RoutePolicyException("内核中的该条路由已被外部修改（网关、接口或指标不匹配），已拒绝自动删除，请人工核对。");

        mutator.DeleteRoute(stored);

        var routesAfter = readKernelRoutes();
        if (routesAfter.Any(r => r.Prefix == stored.Intent.Prefix && r.InterfaceLuid == stored.Intent.InterfaceLuid))
            throw new RouteReadbackException("执行撤销后内核路由表中仍存在目标前缀，请人工核对。");

        DeleteRecordIfExists();
        return true;
    }

    public void ForceClearLedger()
    {
        using var fileLock = AcquireExclusiveLock();
        DeleteRecordIfExists();
    }

    private static uint PickNonConflictingMetric(IReadOnlyList<KernelRouteEntry> routes, uint marker)
    {
        var used = new HashSet<uint>(routes.Select(r => r.Metric));
        uint candidate = 1000u + (marker % 8000u);
        while (used.Contains(candidate) && candidate < 9999u) candidate++;
        return candidate;
    }

    private FileStream AcquireExclusiveLock()
    {
        try
        {
            return new FileStream(_lockPath, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
        }
        catch (IOException)
        {
            throw new RoutePolicyException("另一项路由变更正在执行中，请稍后重试。");
        }
    }

    private void WriteRecordAtomic(OwnedRoute route)
    {
        var json = JsonSerializer.Serialize(route, SettingsStore.JsonOptions);
        var tmp = _ledgerPath + $".{Guid.NewGuid():N}.tmp";
        File.WriteAllText(tmp, json);
        File.Move(tmp, _ledgerPath, overwrite: true);
    }

    private void DeleteRecordIfExists()
    {
        if (File.Exists(_ledgerPath)) File.Delete(_ledgerPath);
    }
}
