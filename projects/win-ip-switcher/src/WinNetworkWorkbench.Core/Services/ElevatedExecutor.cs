using System.ComponentModel;
using System.Diagnostics;
using System.Security.Principal;
using System.Text.Json;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Native;
using WinNetworkWorkbench.Core.Validation;

namespace WinNetworkWorkbench.Core.Services;

public sealed record ElevatedApplyRequest(
    string OperationId,
    bool IsProbe,
    bool ConfirmedWiFi,
    string StorageDirectory,
    AdapterService ExpectedService,
    IPv4Configuration TargetConfig,
    RouteActionPlan RouteAction);

public sealed record ElevatedApplyResponse(
    OperationPhase Phase,
    string Summary,
    bool IPv4Changed,
    bool RouteChanged,
    OwnedRoute? ResultingOwnedRoute,
    DefaultExit? DefaultExitBefore,
    DefaultExit? DefaultExitAfter,
    List<OperationEvent> Events);

public interface IPrivilegedChangeExecutor
{
    Task<ElevatedApplyResponse> ExecuteAsync(ElevatedApplyRequest request, CancellationToken ct = default);
}

/// <summary>
/// Launches the current executable with UAC elevation ("runas") ONLY on commit,
/// keeping the main desktop workbench unprivileged for everyday diagnostics.
/// </summary>
public sealed class UacElevatedExecutor : IPrivilegedChangeExecutor
{
    private readonly string _executablePath;

    public UacElevatedExecutor(string? executablePath = null)
    {
        _executablePath = executablePath ?? Environment.ProcessPath
            ?? throw new InvalidOperationException("无法定位当前可执行文件路径。");
    }

    public async Task<ElevatedApplyResponse> ExecuteAsync(ElevatedApplyRequest request, CancellationToken ct = default)
    {
        if (IsRunningAsAdministrator())
        {
            return await Task.Run(() => ElevatedApplyWorker.ExecuteInProcess(request), ct);
        }

        var ipcDir = Path.Combine(request.StorageDirectory, "ipc");
        Directory.CreateDirectory(ipcDir);
        var token = Guid.NewGuid().ToString("N");
        var reqPath = Path.Combine(ipcDir, $"req-{token}.json");
        var resPath = Path.Combine(ipcDir, $"res-{token}.json");

        try
        {
            File.WriteAllText(reqPath, JsonSerializer.Serialize(request, SettingsStore.JsonOptions));

            var psi = new ProcessStartInfo
            {
                FileName = _executablePath,
                UseShellExecute = true,
                Verb = "runas",
                WindowStyle = ProcessWindowStyle.Hidden,
                Arguments = $"--elevated-apply \"{reqPath}\" \"{resPath}\""
            };

            Process? proc;
            try
            {
                proc = Process.Start(psi);
            }
            catch (Win32Exception ex) when (ex.NativeErrorCode == 1223) // ERROR_CANCELLED
            {
                return new ElevatedApplyResponse(
                    Phase: OperationPhase.Cancelled,
                    Summary: "用户取消了系统管理员授权（UAC）。",
                    IPv4Changed: false,
                    RouteChanged: false,
                    ResultingOwnedRoute: null,
                    DefaultExitBefore: null,
                    DefaultExitAfter: null,
                    Events: [new OperationEvent(DateTimeOffset.Now, "系统授权", "已在 UAC 弹窗取消授权。")]);
            }

            if (proc is null)
            {
                return new ElevatedApplyResponse(
                    Phase: OperationPhase.Failed,
                    Summary: "无法拉起系统授权进程。",
                    IPv4Changed: false,
                    RouteChanged: false,
                    ResultingOwnedRoute: null,
                    DefaultExitBefore: null,
                    DefaultExitAfter: null,
                    Events: [new OperationEvent(DateTimeOffset.Now, "系统授权", "提权进程未能启动。")]);
            }

            using (proc)
            {
                using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                timeoutCts.CancelAfter(TimeSpan.FromSeconds(45));
                await proc.WaitForExitAsync(timeoutCts.Token);
            }

            if (!File.Exists(resPath))
            {
                return new ElevatedApplyResponse(
                    Phase: OperationPhase.Uncertain,
                    Summary: "提权进程已退出，但未返回结构化回读结果，请刷新网卡状态核对。",
                    IPv4Changed: false,
                    RouteChanged: false,
                    ResultingOwnedRoute: null,
                    DefaultExitBefore: null,
                    DefaultExitAfter: null,
                    Events: [new OperationEvent(DateTimeOffset.Now, "回读缺失", "未检测到提权回执文件。")]);
            }

            var resJson = File.ReadAllText(resPath);
            var parsed = JsonSerializer.Deserialize<ElevatedApplyResponse>(resJson, SettingsStore.JsonOptions);
            return parsed ?? new ElevatedApplyResponse(
                OperationPhase.Uncertain,
                "无法解析提权回执，请刷新网卡状态核对。",
                false, false, null, null, null, []);
        }
        finally
        {
            TryDelete(reqPath);
            TryDelete(resPath);
        }
    }

    public static bool IsRunningAsAdministrator()
    {
        try
        {
            using var identity = WindowsIdentity.GetCurrent();
            var principal = new WindowsPrincipal(identity);
            return principal.IsInRole(WindowsBuiltInRole.Administrator);
        }
        catch
        {
            return false;
        }
    }

    private static void TryDelete(string path)
    {
        try { if (File.Exists(path)) File.Delete(path); } catch { }
    }
}

public static class ElevatedApplyWorker
{
    public static int RunFromCli(string reqPath, string resPath)
    {
        ElevatedApplyResponse response;
        try
        {
            var json = File.ReadAllText(reqPath);
            var req = JsonSerializer.Deserialize<ElevatedApplyRequest>(json, SettingsStore.JsonOptions)
                ?? throw new InvalidOperationException("请求文件为空。");
            response = ExecuteInProcess(req);
        }
        catch (Exception ex)
        {
            response = new ElevatedApplyResponse(
                Phase: OperationPhase.Failed,
                Summary: $"提权执行异常：{ex.Message}",
                IPv4Changed: false,
                RouteChanged: false,
                ResultingOwnedRoute: null,
                DefaultExitBefore: null,
                DefaultExitAfter: null,
                Events: [new OperationEvent(DateTimeOffset.Now, "提权异常", ex.Message)]);
        }

        try
        {
            File.WriteAllText(resPath, JsonSerializer.Serialize(response, SettingsStore.JsonOptions));
        }
        catch
        {
            return 2;
        }
        return response.Phase == OperationPhase.Verified ? 0 : 1;
    }

    public static ElevatedApplyResponse ExecuteInProcess(ElevatedApplyRequest req)
    {
        var events = new List<OperationEvent>();
        void Log(string title, string detail) => events.Add(new OperationEvent(DateTimeOffset.Now, title, detail));

        if (!UacElevatedExecutor.IsRunningAsAdministrator())
        {
            Log("权限校验", "当前进程未获得管理员令牌。");
            return new ElevatedApplyResponse(
                OperationPhase.Failed, "未获得系统管理员权限。", false, false, null, null, null, events);
        }

        if (req.IsProbe)
        {
            Log("系统授权", "已验证管理员授权可用，未修改任何网络配置。");
            return new ElevatedApplyResponse(
                OperationPhase.Verified, "系统授权已返回。", false, false, null, null, null, events);
        }

        var settings = new SettingsStore(req.StorageDirectory);
        var inventory = new WindowsAdapterInventory(settings);
        var ledger = new RouteLedger(req.StorageDirectory);
        var routeMutator = new WindowsRouteKernelMutator();

        var defaultBefore = inventory.ReadDefaultExit();
        Log("默认出口检查", $"变更前默认出口：{defaultBefore.DisplayLabel}");

        // Re-read live service identity
        var liveService = inventory.EnumerateAdapters()
            .FirstOrDefault(a => string.Equals(a.Id, req.ExpectedService.Id, StringComparison.OrdinalIgnoreCase));
        if (liveService is null || !liveService.MatchesWriteIdentity(req.ExpectedService))
        {
            Log("身份核对", "目标网卡不存在或接口指纹已变化，已中止。");
            return new ElevatedApplyResponse(
                OperationPhase.Failed, "目标网卡不可用或身份已变化，已安全中止。", false, false, ledger.ReadRecord(), defaultBefore, null, events);
        }

        if (!liveService.Config.ValueEquals(req.ExpectedService.Config))
        {
            Log("并发冲突", "检测到系统 IPv4 配置已被外部修改，已中止覆盖。");
            return new ElevatedApplyResponse(
                OperationPhase.Failed, "网卡配置在预览后已被外部修改，请刷新后重新预览。", false, false, ledger.ReadRecord(), defaultBefore, null, events);
        }

        bool needsIPv4Write = !req.TargetConfig.ValueEquals(liveService.Config);
        if (needsIPv4Write)
        {
            // Wi-Fi double confirmation enforcement
            if (liveService.IsWiFi && !req.ConfirmedWiFi)
            {
                Log("安全拦截", "缺少 Wi-Fi 变更二次确认。");
                return new ElevatedApplyResponse(
                    OperationPhase.Failed, "修改 Wi-Fi 配置需要二次确认。", false, false, ledger.ReadRecord(), defaultBefore, null, events);
            }

            // Default Exit Protection (exact macOS parity!)
            if (defaultBefore.Kind == DefaultExitKind.Unknown)
            {
                Log("默认出口保护", $"当前默认出口状态未知（{defaultBefore.Reason}），拒绝写入。");
                return new ElevatedApplyResponse(
                    OperationPhase.Failed, "当前内核 IPv4 默认出口未知，出于安全保护已阻止改写。", false, false, ledger.ReadRecord(), defaultBefore, null, events);
            }

            if (defaultBefore.Kind == DefaultExitKind.Interface &&
                defaultBefore.InterfaceLuid == liveService.InterfaceLuid &&
                !(liveService.IsWiFi && req.ConfirmedWiFi))
            {
                Log("默认出口保护", $"网卡「{liveService.DisplayName}」正在承载系统默认出口，已阻止有线改写。");
                return new ElevatedApplyResponse(
                    OperationPhase.Failed, $"网卡「{liveService.DisplayName}」正在承载系统 IPv4 默认出口，请使用独立维护接口。", false, false, ledger.ReadRecord(), defaultBefore, null, events);
            }
        }

        if (req.RouteAction.NeedsPrivilege && liveService.IsWiFi)
        {
            Log("路由校验", "拒绝在无线接口执行临时路由操作。");
            return new ElevatedApplyResponse(
                OperationPhase.Failed, "临时路由仅支持有线维护接口。", false, false, ledger.ReadRecord(), defaultBefore, null, events);
        }

        // Pre-validate route add before touching IPv4
        if (req.RouteAction.Kind == RouteActionKind.Add && req.RouteAction.AddIntent is not null)
        {
            try
            {
                if (ledger.ReadRecord() is not null)
                    throw new RoutePolicyException("当前已存在受管临时路由，请先撤销后再添加。");
                RoutePolicy.Validate(req.RouteAction.AddIntent, liveService, req.TargetConfig, inventory.ReadKernelRoutes(), live: false);
                Log("路由预检", $"临时路由 {req.RouteAction.AddIntent.Prefix} -> {req.RouteAction.AddIntent.Gateway} 预检通过。");
            }
            catch (Exception ex)
            {
                Log("路由预检失败", ex.Message);
                return new ElevatedApplyResponse(
                    OperationPhase.Failed, ex.Message, false, false, ledger.ReadRecord(), defaultBefore, null, events);
            }
        }

        bool routeRemoved = false;
        bool ipv4Changed = false;
        bool routeAdded = false;

        // Step 1: Undo managed route BEFORE changing IPv4
        if (req.RouteAction.Kind == RouteActionKind.Remove && req.RouteAction.RemoveRoute is not null)
        {
            try
            {
                bool deleted = ledger.Undo(req.RouteAction.RemoveRoute, liveService, inventory.ReadKernelRoutes, routeMutator);
                routeRemoved = true;
                Log("撤销受管路由", deleted
                    ? $"已从内核撤销 {req.RouteAction.RemoveRoute.Intent.Prefix} 并清理账本。"
                    : $"内核中已不存在 {req.RouteAction.RemoveRoute.Intent.Prefix}，已清理账本。");
            }
            catch (Exception ex)
            {
                Log("撤销路由失败", ex.Message);
                var phase = ex is RouteReadbackException ? OperationPhase.Uncertain : OperationPhase.Failed;
                return new ElevatedApplyResponse(phase, ex.Message, false, false, ledger.ReadRecord(), defaultBefore, inventory.ReadDefaultExit(), events);
            }
        }

        // Step 2: Apply IPv4 configuration via trusted netsh.exe (no shell)
        if (needsIPv4Write)
        {
            var netsh = ToolLocator.Locate("netsh.exe");
            if (netsh is null)
            {
                Log("IPv4 写入失败", "未在系统目录找到 netsh.exe。");
                var phase = routeRemoved ? OperationPhase.Partial : OperationPhase.Failed;
                return new ElevatedApplyResponse(phase, "未找到系统工具 netsh.exe。", false, routeRemoved, ledger.ReadRecord(), defaultBefore, inventory.ReadDefaultExit(), events);
            }

            try
            {
                ApplyNetshIPv4(netsh, liveService.Name, req.TargetConfig);
                // Read back registry config using fresh read
                var freshAfter = inventory.EnumerateAdapters()
                    .FirstOrDefault(a => string.Equals(a.Id, liveService.Id, StringComparison.OrdinalIgnoreCase));
                if (freshAfter is null || !freshAfter.Config.ValueEquals(req.TargetConfig))
                {
                    Log("IPv4 回读异常", "netsh 执行完成但回读配置与目标不完全一致，尝试回滚原配置。");
                    try
                    {
                        ApplyNetshIPv4(netsh, liveService.Name, liveService.Config);
                        var afterRollback = inventory.EnumerateAdapters()
                            .FirstOrDefault(a => string.Equals(a.Id, liveService.Id, StringComparison.OrdinalIgnoreCase));
                        if (afterRollback is not null && afterRollback.Config.ValueEquals(liveService.Config))
                        {
                            Log("自动回滚", "已成功回滚至原有 IPv4 配置。");
                            var p = routeRemoved ? OperationPhase.Partial : OperationPhase.Failed;
                            return new ElevatedApplyResponse(p, "IPv4 写入回读不匹配，已自动回滚原配置。", false, routeRemoved, ledger.ReadRecord(), defaultBefore, inventory.ReadDefaultExit(), events);
                        }
                    }
                    catch
                    {
                        // Rollback failed -> uncertain
                    }

                    return new ElevatedApplyResponse(
                        routeRemoved ? OperationPhase.Partial : OperationPhase.Uncertain,
                        "IPv4 写入后回读状态不明确，请手动核对网卡参数。",
                        false, routeRemoved, ledger.ReadRecord(), defaultBefore, inventory.ReadDefaultExit(), events);
                }

                ipv4Changed = true;
                liveService = freshAfter;
                Log("IPv4 写入与回读", $"已写入并回读确认：{req.TargetConfig.SummaryText}");
            }
            catch (Exception ex)
            {
                Log("IPv4 写入失败", ex.Message);
                var phase = routeRemoved ? OperationPhase.Partial : OperationPhase.Failed;
                return new ElevatedApplyResponse(phase, $"写入 IPv4 配置失败：{ex.Message}", false, routeRemoved, ledger.ReadRecord(), defaultBefore, inventory.ReadDefaultExit(), events);
            }
        }
        else
        {
            Log("IPv4 配置", "目标 IPv4 与当前配置一致，跳过重复写入。");
        }

        // Step 3: Add temporary route AFTER IPv4 change
        if (req.RouteAction.Kind == RouteActionKind.Add && req.RouteAction.AddIntent is not null)
        {
            try
            {
                // Allow brief Windows NetIO subnet route convergence after IPv4 write
                if (ipv4Changed)
                {
                    WaitForDirectSubnetConvergence(inventory, liveService, req.RouteAction.AddIntent.Gateway, TimeSpan.FromMilliseconds(1500));
                }

                var freshForRoute = inventory.EnumerateAdapters()
                    .FirstOrDefault(a => string.Equals(a.Id, liveService.Id, StringComparison.OrdinalIgnoreCase)) ?? liveService;

                var owned = ledger.Add(
                    req.OperationId,
                    req.RouteAction.AddIntent,
                    freshForRoute,
                    req.TargetConfig,
                    inventory.ReadKernelRoutes,
                    routeMutator,
                    live: true);
                routeAdded = true;
                Log("添加受管路由", $"已写入并回读确认：{owned.Intent.Prefix} -> {owned.Intent.Gateway}（Metric {owned.AssignedMetric}）。");
            }
            catch (Exception ex)
            {
                Log("添加路由失败", ex.Message);
                var phase = ipv4Changed
                    ? OperationPhase.Partial
                    : ex is RouteReadbackException ? OperationPhase.Uncertain : OperationPhase.Failed;
                return new ElevatedApplyResponse(phase, ex.Message, ipv4Changed, false, ledger.ReadRecord(), defaultBefore, inventory.ReadDefaultExit(), events);
            }
        }

        var defaultAfter = inventory.ReadDefaultExit();
        Log("默认出口回读", $"变更后默认出口：{defaultAfter.DisplayLabel}");

        string finalSummary = (ipv4Changed, routeAdded, routeRemoved) switch
        {
            (true, true, _) => $"已切换 IPv4（{req.TargetConfig.SummaryText}）并添加临时路由。",
            (true, false, true) => $"已撤销受管路由并恢复 IPv4（{req.TargetConfig.SummaryText}）。",
            (true, false, false) => $"已写入并回读 IPv4 配置：{req.TargetConfig.SummaryText}。",
            (false, true, _) => "已添加受管临时路由并回读确认。",
            (false, false, true) => "已撤销受管临时路由并清理账本。",
            _ => "配置与目标一致，已核对确认。"
        };

        return new ElevatedApplyResponse(
            OperationPhase.Verified,
            finalSummary,
            ipv4Changed,
            routeAdded || routeRemoved,
            ledger.ReadRecord(),
            defaultBefore,
            defaultAfter,
            events);
    }

    private static void ApplyNetshIPv4(string netshPath, string interfaceAlias, IPv4Configuration target)
    {
        var args = new List<string> { "interface", "ipv4", "set", "address", $"name={interfaceAlias}" };
        if (target.IsDhcp)
        {
            args.Add("source=dhcp");
        }
        else
        {
            args.Add("source=static");
            args.Add($"address={target.Address}");
            args.Add($"mask={target.SubnetMask}");
            if (string.IsNullOrWhiteSpace(target.Gateway))
            {
                args.Add("gateway=none");
            }
            else
            {
                args.Add($"gateway={target.Gateway}");
                args.Add("gwmetric=0");
            }
        }

        var res = SafeProcessRunner.RunAsync(netshPath, args, TimeSpan.FromSeconds(12)).GetAwaiter().GetResult();
        if (res.Outcome != ProcessOutcome.Completed || res.ExitCode != 0)
        {
            var msg = string.IsNullOrWhiteSpace(res.Stderr) ? res.Stdout : res.Stderr;
            throw new InvalidOperationException(string.IsNullOrWhiteSpace(msg)
                ? $"netsh 返回错误码 {res.ExitCode}"
                : msg.Trim());
        }
    }

    private static void WaitForDirectSubnetConvergence(
        IAdapterInventory inventory,
        AdapterService service,
        string gateway,
        TimeSpan maxWait)
    {
        if (!IPv4Math.TryParseIPv4(gateway, out var hop)) return;
        var sw = Stopwatch.StartNew();
        while (sw.Elapsed < maxWait)
        {
            var routes = inventory.ReadKernelRoutes();
            bool directReady = routes.Any(r =>
                !r.IsLoopback && !r.IsDefault &&
                r.InterfaceLuid == service.InterfaceLuid &&
                r.IsDirect &&
                r.Prefix.Contains(hop));
            if (directReady) return;
            Thread.Sleep(150);
        }
    }
}
